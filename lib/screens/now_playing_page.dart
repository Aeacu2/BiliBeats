import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../app/app_services.dart';
import '../models/track.dart';
import '../services/audio_player_handler.dart';
import '../services/database_service.dart';
import '../services/trim_store.dart';
import '../services/voice_recorder.dart';
import '../state/library_controller.dart';
import '../state/lyrics_controller.dart';
import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../theme/motion.dart';
import '../utils/format.dart';
import '../utils/snack.dart';
import '../widgets/artwork_backdrop.dart';
import '../widgets/cached_cover_image.dart';
import '../widgets/empty_state.dart';
import '../widgets/expand_from_card.dart';
import '../widgets/lyrics_sheet.dart';
import '../widgets/lyrics_view.dart';
import '../widgets/marquee_text.dart';
import '../widgets/playback_queue_sheet.dart';
import '../widgets/player_seek_bar.dart';
import '../widgets/shimmer.dart';
import '../widgets/sleep_timer_sheet.dart';
import '../widgets/track_cover_sheet.dart';
import '../widgets/track_sheet.dart';
import '../widgets/voice_recordings_sheet.dart';

/// The full-screen player with artwork or lyrics and the live queue controls.
class NowPlayingPage extends StatefulWidget {
  const NowPlayingPage({super.key});

  static bool _open = false;
  static const String _routeName = 'now-playing';

  /// Opens the player, growing out of the docked card when [from] is given.
  static Future<void> open(BuildContext context, {Rect? from}) async {
    if (AppServices.instance.handler.currentTrack == null) return;
    if (_open) {
      // Already open underneath (an artist page was opened from it): the
      // mini player on that page leads back to it.
      Navigator.of(context).popUntil(
          (route) => route.settings.name == _routeName || route.isFirst);
      return;
    }
    _open = true;
    final reduceMotion = AppMotion.reduceMotionOf(context);
    try {
      await Navigator.of(context).push(PageRouteBuilder<void>(
        settings: const RouteSettings(name: _routeName),
        transitionDuration: reduceMotion ? Duration.zero : AppMotion.slow,
        reverseTransitionDuration:
            reduceMotion ? Duration.zero : AppMotion.base,
        pageBuilder: (context, animation, secondary) => const NowPlayingPage(),
        transitionsBuilder: (context, animation, secondary, child) {
          if (reduceMotion) return child;
          if (from == null) {
            return SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, 1),
                end: Offset.zero,
              ).animate(CurvedAnimation(
                parent: animation,
                curve: AppMotion.standard,
                reverseCurve: AppMotion.standardReverse,
              )),
              child: child,
            );
          }
          return ExpandFromCard(animation: animation, from: from, child: child);
        },
      ));
    } finally {
      _open = false;
    }
  }

  @override
  State<NowPlayingPage> createState() => _NowPlayingPageState();
}

class _NowPlayingPageState extends State<NowPlayingPage> {
  late final BiliBeatsAudioHandler _handler;
  final _recorder = VoiceRecorder.instance;
  LyricsController get _lyrics => AppServices.instance.lyrics;

  late final ValueNotifier<Duration> _position;
  StreamSubscription<Duration>? _positionSub;

  bool _showLyrics = false;

  /// The song being calibrated. While set, the song repeats instead of
  /// moving on, so the lines being timed stay the lines being heard.
  Track? _calibrating;
  VoidCallback? _releaseHold;

  @override
  void initState() {
    super.initState();
    _handler = AppServices.instance.handler;
    _position = ValueNotifier(_handler.position);
    _positionSub = _handler.positionStream
        .listen((position) => _position.value = position);
    _handler.nowPlaying.addListener(_onTrackChanged);
    _recorder.addListener(_onRecordingChanged);
  }

  @override
  void dispose() {
    _handler.nowPlaying.removeListener(_onTrackChanged);
    _recorder.removeListener(_onRecordingChanged);
    unawaited(_recorder.stop());
    _positionSub?.cancel();
    _position.dispose();
    _releaseHold?.call();
    super.dispose();
  }

  void _onTrackChanged() {
    if (!mounted) return;
    final track = _handler.currentTrack;
    if (_recorder.trackId != null && track?.id != _recorder.trackId) {
      unawaited(_recorder.stop());
    }
    if (track == null) {
      // Not from inside the notification: the navigator may be mid-update.
      Future.microtask(() {
        if (!mounted || _handler.currentTrack != null) return;
        final route = ModalRoute.of(context);
        if (route == null || !route.isActive) return;
        // Leave this page, not whatever was opened on top of it.
        if (route.isCurrent) {
          Navigator.of(context).pop();
        } else {
          Navigator.of(context).removeRoute(route);
        }
      });
      return;
    }
    // A manual skip ends calibration: it was about the previous song.
    if (_calibrating != null && _calibrating!.id != track.id) _endCalibration();
    setState(() {});
  }

  void _onRecordingChanged() {
    final message = _recorder.notice;
    if (mounted && message != null) showAppToast(context, message: message);
  }

  Future<void> _startRecording(Track track) async {
    final confirmed = await showVoiceRecordingOptions(context);
    if (confirmed && mounted && _handler.currentTrack?.id == track.id) {
      await _recorder.start(track);
    }
  }

  // ---------------------------------------------------------------------------
  // Lyrics
  // ---------------------------------------------------------------------------

  void _selectLyrics(bool showLyrics) {
    if (_showLyrics == showLyrics) return;
    Haptics.selection();
    if (_calibrating != null) _endCalibration();
    setState(() => _showLyrics = showLyrics);
  }

  Future<void> _runPlaybackAction(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      debugPrint('Playback action failed: $error');
      if (mounted) {
        showAppSnackBar(ScaffoldMessenger.of(context), message: '操作失败，请重试');
      }
    }
  }

  void _seek(Duration position) {
    unawaited(_runPlaybackAction(() => _handler.seek(position)));
  }

  Future<void> _openCoverSheet(Track track) async {
    final cover = await TrackCoverSheet.pick(context, track);
    if (cover == null) return;
    try {
      final updated = await DatabaseService.setTrackCover(track, cover);
      _handler.updateTrackMetadata(updated);
    } catch (error) {
      debugPrint('Cover save failed: $error');
      if (mounted) showAppToast(context, message: '封面保存失败，请重试');
    }
  }

  Future<void> _openLyricsSheet() async {
    final track = _handler.currentTrack;
    if (track == null) return;
    // Held while choosing too: the song being judged should not change.
    final release = _handler.holdAutoAdvance();
    var handedOff = false;
    try {
      final action = await LyricsSheet.show(context, track);
      if (!mounted || action != LyricsSheetAction.calibrate) return;
      if (_handler.currentTrack?.id != track.id) return;
      _startCalibration(track, release);
      handedOff = true;
    } finally {
      if (!handedOff) release();
    }
  }

  void _startCalibration(Track track, VoidCallback release) {
    _releaseHold?.call();
    _releaseHold = release;
    setState(() {
      _showLyrics = true;
      _calibrating = track;
    });
  }

  void _calibrateFromLyrics() {
    final track = _handler.currentTrack;
    if (track == null) return;
    Haptics.selection();
    _startCalibration(track, _handler.holdAutoAdvance());
  }

  void _endCalibration() {
    _releaseHold?.call();
    _releaseHold = null;
    if (mounted) setState(() => _calibrating = null);
  }

  void _calibrate(double offset) {
    final track = _calibrating;
    if (track == null) return;
    unawaited(_lyrics.setOffset(track, offset).catchError((Object error) {
      debugPrint('Calibration save failed: $error');
      if (mounted) {
        showAppSnackBar(ScaffoldMessenger.of(context), message: '校准未能保存');
      }
    }));
  }

  // ---------------------------------------------------------------------------
  // Layout
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final track = _handler.currentTrack;

    return Scaffold(
      backgroundColor: AppColors.background,
      body: PopScope(
        canPop: _calibrating == null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _endCalibration();
        },
        child: Stack(
          children: [
            Positioned.fill(
              child: ArtworkBackdrop(coverUrl: track?.coverUrl ?? ''),
            ),
            SafeArea(
              minimum: const EdgeInsets.only(top: 8, bottom: 8),
              child: track == null ? const SizedBox.shrink() : _player(track),
            ),
          ],
        ),
      ),
    );
  }

  static const double _gutter = 16;

  double _controlHeight(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context);
    return 262 +
        (scale.scale(30) - 30) * 1.15 +
        (scale.scale(15) - 15) * 1.4 +
        (scale.scale(12) - 12) * 1.3;
  }

  Widget _player(Track track) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final controlsHeight = _controlHeight(context);
        // The MIX Flip's default app area is narrower than a regular phone.
        // Use the window bounds so the same route can resize when folded.
        final compact = constraints.maxWidth < 320;
        final split = constraints.maxWidth >= 690 &&
            constraints.maxHeight >= controlsHeight + 86;
        final scroll = !split &&
            (constraints.maxHeight < controlsHeight + (compact ? 110 : 300) ||
                compact && _calibrating != null);
        final header = _topBar(track, compact: compact);
        final mediaPane = _mediaPane(track, compact: compact);
        final controls = _controls(track, compact: compact);
        final mediaGap = SizedBox(height: compact ? 8 : 14);
        final bottomSpace = SizedBox(height: scroll ? 12 : 18);

        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onVerticalDragEnd: _showLyrics || scroll
              ? null
              : (details) {
                  if ((details.primaryVelocity ?? 0) > 480) {
                    Haptics.selection();
                    Navigator.of(context).maybePop();
                  }
                },
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: split ? 1040 : 500),
              child: Padding(
                padding:
                    EdgeInsets.symmetric(horizontal: compact ? 12 : _gutter),
                child: split
                    ? Column(
                        children: [
                          header,
                          Expanded(
                            child: Row(
                              children: [
                                Expanded(child: mediaPane),
                                const SizedBox(width: 24),
                                Expanded(child: Center(child: controls)),
                              ],
                            ),
                          ),
                          bottomSpace,
                        ],
                      )
                    : scroll
                        ? SingleChildScrollView(
                            child: Column(
                              children: [
                                header,
                                if (compact) ...[controls, mediaGap],
                                SizedBox(
                                  height:
                                      _showLyrics ? 328 : (compact ? 156 : 288),
                                  child: mediaPane,
                                ),
                                if (!compact) ...[mediaGap, controls],
                                bottomSpace,
                              ],
                            ),
                          )
                        : Column(
                            children: [
                              header,
                              Expanded(child: mediaPane),
                              mediaGap,
                              controls,
                              bottomSpace,
                            ],
                          ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _mediaPane(Track track, {required bool compact}) {
    return AnimatedSwitcher(
      duration: AppMotion.durationOf(context, AppMotion.base),
      switchInCurve: AppMotion.standard,
      switchOutCurve: AppMotion.standardReverse,
      layoutBuilder: (current, previous) => Stack(
        alignment: Alignment.center,
        children: [
          for (final child in previous)
            ExcludeFocus(
              child: ExcludeSemantics(child: IgnorePointer(child: child)),
            ),
          if (current != null) current,
        ],
      ),
      child: _showLyrics
          ? KeyedSubtree(
              key: const ValueKey('lyrics'),
              child: _lyricsPane(compact: compact),
            )
          : _Artwork(
              key: const ValueKey('art'),
              track: track,
              onTap: () => _selectLyrics(true),
              onPrevious: () => _runPlaybackAction(_handler.skipToPrevious),
              onNext: () => _runPlaybackAction(_handler.skipToNext),
            ),
    );
  }

  Widget _controls(Track track, {required bool compact}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 10, right: 4),
          child: _titleRow(track, compact: compact),
        ),
        const SizedBox(height: 4),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: ValueListenableBuilder<int>(
            valueListenable: TrimStore.changes,
            builder: (context, _, __) {
              final trim = TrimStore.of(track.id);
              return PlayerSeekBar(
                // A drag held across a track change is dropped with it.
                key: ValueKey(track.id),
                position: _position,
                duration: _handler.durationNotifier,
                fallback: Duration(seconds: track.duration),
                onSeek: _seek,
                start: trim?.start ?? Duration.zero,
                end: trim?.end,
              );
            },
          ),
        ),
        SizedBox(height: compact ? 6 : 10),
        _transport(compact: compact),
      ],
    );
  }

  Widget _topBar(Track track, {required bool compact}) {
    final sideWidth = (compact ? 1 : 2) * _PlayerIconButton.size;
    const height = BoxConstraints(minHeight: 54);
    if (_calibrating != null) {
      return ConstrainedBox(
        constraints: height,
        child: Row(
          children: [
            SizedBox(
              width: sideWidth,
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton(
                  onPressed: () => _calibrate(0),
                  child: const Text('重置'),
                ),
              ),
            ),
            Expanded(
              child: Semantics(
                header: true,
                child: const Text(
                  '歌词校准',
                  style: AppTypography.headline,
                  textAlign: TextAlign.center,
                ),
              ),
            ),
            SizedBox(
              width: sideWidth,
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton(
                  onPressed: _endCalibration,
                  child: const Text('完成'),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return ValueListenableBuilder<SleepTimerState>(
      valueListenable: _handler.sleepTimerNotifier,
      builder: (context, sleep, _) => LayoutBuilder(
        builder: (context, constraints) {
          final labelWidth = 2 *
              MediaQuery.textScalerOf(context)
                  .scale(AppTypography.headline.fontSize!);
          final tabWidth = math.max(_PlayerIconButton.size, labelWidth + 8);
          final stackTabs = constraints.maxWidth < 2 * (sideWidth + tabWidth);
          final leading = Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _PlayerIconButton(
                tooltip: '收起',
                icon: Icons.keyboard_arrow_down_rounded,
                onPressed: () => Navigator.of(context).maybePop(),
              ),
              if (!compact)
                _PlayerIconButton(
                  tooltip: '睡眠定时',
                  icon: sleep.isActive
                      ? Icons.bedtime_rounded
                      : Icons.bedtime_outlined,
                  active: sleep.isActive,
                  onPressed: () => SleepTimerSheet.show(context),
                ),
            ],
          );
          final trailing = SizedBox(
            width: sideWidth,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                _PlayerIconButton(
                  tooltip: _showLyrics ? '歌词选项' : '封面选项',
                  icon: Icons.tune_rounded,
                  onPressed: _showLyrics
                      ? _openLyricsSheet
                      : () => _openCoverSheet(track),
                ),
                if (!compact)
                  _PlayerIconButton(
                    tooltip: '更多',
                    icon: Icons.more_horiz_rounded,
                    onPressed: () =>
                        TrackSheet.show(context, track, forPlayer: true),
                  ),
              ],
            ),
          );
          final tabs = Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _viewTab('封面', lyrics: false),
              _viewTab('歌词', lyrics: true),
            ],
          );

          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ConstrainedBox(
                constraints: height,
                child: Row(
                  children: [
                    leading,
                    Expanded(child: stackTabs ? const SizedBox() : tabs),
                    trailing,
                  ],
                ),
              ),
              if (stackTabs) tabs,
              if (sleep.isActive)
                Text(
                  sleep.mode == SleepTimerMode.endOfTrack
                      ? '播完本首暂停'
                      : '剩余 ${formatDuration(sleep.remaining)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.caption.copyWith(
                    color: AppColors.textSecondary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _viewTab(String label, {required bool lyrics}) {
    final selected = _showLyrics == lyrics;
    return Semantics(
      selected: selected,
      child: TextButton(
        onPressed: () => _selectLyrics(lyrics),
        style: TextButton.styleFrom(
          foregroundColor:
              selected ? AppColors.textPrimary : AppColors.textSecondary,
          textStyle: Theme.of(context).textTheme.labelLarge?.merge(
                AppTypography.headline.copyWith(
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
          padding: const EdgeInsets.symmetric(horizontal: 4),
          minimumSize: const Size.square(_PlayerIconButton.size),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.sm),
          ),
        ),
        child: Text(label),
      ),
    );
  }

  Widget _lyricsPane({required bool compact}) {
    return ValueListenableBuilder<LyricsState>(
      valueListenable: _lyrics.state,
      builder: (context, state, _) {
        switch (state.status) {
          case LyricsStatus.loading:
            return _LyricsLoading(compact: compact);
          case LyricsStatus.empty:
            return _LyricsEmpty(onFind: _openLyricsSheet);
          case LyricsStatus.ready:
            final view = LyricsView(
              lyrics: state.lyrics,
              position: _position,
              playing: _handler.playingNotifier,
              onSeek: _seek,
              calibrating: _calibrating != null,
              onCalibrate: _calibrate,
              onStartCalibration: _calibrateFromLyrics,
            );
            if (_calibrating == null) return view;
            return Column(
              children: [
                _CalibrationBanner(offset: state.lyrics.offset),
                const SizedBox(height: 8),
                Expanded(child: view),
              ],
            );
        }
      },
    );
  }

  Widget _titleRow(Track track, {required bool compact}) {
    final library = AppServices.instance.library;
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MarqueeText(
                text: track.title,
                style:
                    AppTypography.display.copyWith(fontSize: compact ? 22 : 30),
              ),
              const SizedBox(height: 4),
              MarqueeText(
                text: LibraryController.artistOf(track),
                style: AppTypography.body.copyWith(
                  color: AppColors.textSecondary,
                  fontSize: 15,
                ),
              ),
            ],
          ),
        ),
        if (VoiceRecorder.supported)
          ListenableBuilder(
            listenable: _recorder,
            builder: (context, _) => IconButton(
              tooltip: switch (_recorder.phase) {
                VoiceRecordingPhase.idle => '跟唱录音',
                VoiceRecordingPhase.starting => '正在开启麦克风',
                VoiceRecordingPhase.recording => '停止录音',
                VoiceRecordingPhase.saving => '正在保存录音',
              },
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 48, height: 48),
              onPressed: switch (_recorder.phase) {
                VoiceRecordingPhase.idle => () => _startRecording(track),
                VoiceRecordingPhase.recording => _recorder.stop,
                _ => null,
              },
              icon: _recorder.phase == VoiceRecordingPhase.recording
                  ? const Icon(Icons.stop_circle_rounded,
                      color: AppColors.danger)
                  : const Icon(Icons.mic_none_rounded),
            ),
          ),
        ListenableBuilder(
          listenable: library,
          builder: (context, _) {
            final favorite = library.isFavorite(track.id);
            return IconButton(
              tooltip: favorite ? '取消收藏' : '收藏',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 52, height: 52),
              onPressed: () {
                Haptics.light();
                unawaited(_runPlaybackAction(() async {
                  // Save the song this was pressed for, even if playback moves on.
                  await DatabaseService.toggleFavorite(track);
                }));
              },
              icon: AnimatedSwitcher(
                duration: AppMotion.durationOf(context, AppMotion.fast),
                transitionBuilder: (child, animation) =>
                    ScaleTransition(scale: animation, child: child),
                child: Icon(
                  favorite
                      ? Icons.favorite_rounded
                      : Icons.favorite_border_rounded,
                  key: ValueKey(favorite),
                  color: favorite ? AppColors.accent : AppColors.textPrimary,
                  size: 26,
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  /// Play mode · previous · play · next · queue, across the full width.
  Widget _transport({required bool compact}) {
    return ValueListenableBuilder<PlaybackQueueSnapshot>(
      valueListenable: _handler.queueNotifier,
      builder: (context, queue, _) {
        final (IconData modeIcon, String modeLabel) = queue.isShuffle
            ? (Icons.shuffle_rounded, '随机播放')
            : switch (queue.loopMode) {
                LoopMode.one => (Icons.repeat_one_rounded, '单曲循环'),
                LoopMode.all => (Icons.repeat_rounded, '列表循环'),
                LoopMode.off => (Icons.east_rounded, '顺序播放'),
              };
        return Row(
          mainAxisAlignment: compact
              ? MainAxisAlignment.spaceEvenly
              : MainAxisAlignment.spaceBetween,
          children: [
            if (!compact)
              _PlayerIconButton(
                tooltip: modeLabel,
                icon: modeIcon,
                active: queue.isShuffle || queue.loopMode == LoopMode.one,
                onPressed: () {
                  Haptics.medium();
                  _runPlaybackAction(_handler.cyclePlayMode);
                },
              ),
            _PlayerIconButton(
              tooltip: '上一首',
              icon: Icons.skip_previous_rounded,
              iconSize: 35,
              onPressed: () {
                Haptics.selection();
                _runPlaybackAction(_handler.skipToPrevious);
              },
            ),
            ValueListenableBuilder<bool>(
              valueListenable: _handler.playingNotifier,
              builder: (context, playing, _) => _PlayButton(
                playing: playing,
                onPressed: () {
                  Haptics.light();
                  _runPlaybackAction(_handler.togglePlayPause);
                },
              ),
            ),
            _PlayerIconButton(
              tooltip: '下一首',
              icon: Icons.skip_next_rounded,
              iconSize: 35,
              onPressed: () {
                Haptics.selection();
                _runPlaybackAction(_handler.skipToNext);
              },
            ),
            if (!compact)
              _PlayerIconButton(
                tooltip: '播放队列',
                icon: Icons.queue_music_rounded,
                onPressed: () => PlaybackQueueSheet.show(context),
              ),
          ],
        );
      },
    );
  }
}

/// Artwork is a keyboard-accessible shortcut to lyrics and can be swiped
/// horizontally to change tracks.
class _Artwork extends StatelessWidget {
  final Track track;
  final VoidCallback onTap;
  final VoidCallback onPrevious;
  final VoidCallback onNext;

  const _Artwork({
    super.key,
    required this.track,
    required this.onTap,
    required this.onPrevious,
    required this.onNext,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest.shortestSide.clamp(0.0, 420.0);
        const shape = RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(AppRadius.xl)),
        );
        return Center(
          child: DecoratedBox(
            decoration: const ShapeDecoration(
              shape: shape,
              shadows: [
                BoxShadow(
                  color: AppColors.black55,
                  blurRadius: 32,
                  spreadRadius: -8,
                  offset: Offset(0, 14),
                ),
              ],
            ),
            child: Material(
              shape: shape,
              clipBehavior: Clip.antiAlias,
              child: Stack(
                children: [
                  AnimatedSwitcher(
                    duration: AppMotion.durationOf(context, AppMotion.base),
                    child: CachedCoverImage(
                      key: ValueKey((track.id, track.coverUrl)),
                      url: track.coverUrl,
                      width: size,
                      height: size,
                    ),
                  ),
                  Positioned.fill(
                    child: Semantics(
                      button: true,
                      label: '显示歌词',
                      onTap: onTap,
                      child: GestureDetector(
                        onHorizontalDragEnd: (details) {
                          final velocity = details.primaryVelocity ?? 0;
                          if (velocity.abs() < 300) return;
                          Haptics.selection();
                          if (velocity < 0) {
                            onNext();
                          } else {
                            onPrevious();
                          }
                        },
                        child: Material(
                          type: MaterialType.transparency,
                          child: InkWell(
                            excludeFromSemantics: true,
                            onTap: onTap,
                            customBorder: shape,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _LyricsLoading extends StatelessWidget {
  final bool compact;

  const _LyricsLoading({required this.compact});

  @override
  Widget build(BuildContext context) {
    const label = Text('正在查找歌词…', style: AppTypography.bodyMedium);
    return Semantics(
      liveRegion: true,
      child: Center(
        child: compact
            ? label
            : const Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  label,
                  SizedBox(height: 18),
                  Shimmer(width: 220, height: 20),
                  SizedBox(height: 18),
                  Shimmer(width: 160, height: 20),
                  SizedBox(height: 18),
                  Shimmer(width: 190, height: 20),
                ],
              ),
      ),
    );
  }
}

class _LyricsEmpty extends StatelessWidget {
  final VoidCallback onFind;

  const _LyricsEmpty({required this.onFind});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        child: EmptyState(
          icon: Icons.lyrics_outlined,
          title: '暂无歌词',
          action: FilledButton.tonal(
            onPressed: onFind,
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.white12,
              foregroundColor: AppColors.textPrimary,
            ),
            child: const Text('查找歌词'),
          ),
        ),
      ),
    );
  }
}

class _PlayButton extends StatelessWidget {
  final bool playing;
  final VoidCallback onPressed;

  const _PlayButton({required this.playing, required this.onPressed});

  @override
  Widget build(BuildContext context) {
    return IconButton.filled(
      tooltip: playing ? '暂停' : '播放',
      onPressed: onPressed,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 66, height: 66),
      style: IconButton.styleFrom(
        backgroundColor: AppColors.textPrimary,
        foregroundColor: AppColors.background,
      ),
      icon: AnimatedSwitcher(
        duration: AppMotion.durationOf(context, AppMotion.instant),
        transitionBuilder: (child, animation) =>
            ScaleTransition(scale: animation, child: child),
        child: Icon(
          playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
          key: ValueKey(playing),
          size: 37,
        ),
      ),
    );
  }
}

class _PlayerIconButton extends StatelessWidget {
  static const double size = 48;

  final String tooltip;
  final IconData icon;
  final double iconSize;
  final bool active;
  final VoidCallback onPressed;

  const _PlayerIconButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.iconSize = 24,
    this.active = false,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: size, height: size),
      style: IconButton.styleFrom(
        foregroundColor: active ? AppColors.accent : AppColors.textPrimary,
      ),
      icon: Icon(icon, size: iconSize),
    );
  }
}

/// What to do while calibrating, and where the timing stands: big enough to
/// read at a glance with the song playing.
class _CalibrationBanner extends StatelessWidget {
  final double offset;

  const _CalibrationBanner({required this.offset});

  @override
  Widget build(BuildContext context) {
    final shift = offset == 0
        ? '未调整'
        : '歌词${offset > 0 ? '推迟' : '提前'} '
            '${offset.abs().toStringAsFixed(2)} 秒';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: AppColors.white12,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: AppColors.hairlineStrong),
      ),
      child: Row(
        children: [
          const Icon(Icons.touch_app_rounded,
              color: AppColors.textPrimary, size: 28),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '听到哪句，就点哪句',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(shift,
                    style: AppTypography.caption
                        .copyWith(color: AppColors.textSecondary)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

import 'dart:async';

import 'package:flutter/material.dart';

import '../app/app_services.dart';
import '../models/track.dart';
import '../services/audio_player_handler.dart';
import '../services/database_service.dart';
import '../services/trim_store.dart';
import '../state/library_controller.dart';
import '../state/lyrics_controller.dart';
import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../theme/motion.dart';
import '../utils/format.dart';
import '../utils/snack.dart';
import '../widgets/artwork_backdrop.dart';
import '../widgets/cached_cover_image.dart';
import '../widgets/expand_from_card.dart';
import '../widgets/lyrics_sheet.dart';
import '../widgets/lyrics_view.dart';
import '../widgets/marquee_text.dart';
import '../widgets/playback_queue_sheet.dart';
import '../widgets/player_seek_bar.dart';
import '../widgets/shimmer.dart';
import '../widgets/sleep_timer_sheet.dart';
import '../widgets/track_sheet.dart';

/// The full-screen player.
///
/// It only ever shows the song that is playing, and it keeps one shape:
/// artwork (or lyrics) above; title, progress and one row of five controls
/// below — play mode and queue flanking previous / play / next. Everything
/// else lives one tap away in a sheet.
///
/// Whatever height the screen has beyond the artwork and the controls is
/// shared out between them ([_Spacing]), so a tall phone gets air around
/// every row instead of a gap at the top and a pile at the bottom.
///
/// Gestures: tap the artwork for lyrics, swipe it sideways to change song,
/// pull down to close.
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
  LyricsController get _lyrics => AppServices.instance.lyrics;

  late final ValueNotifier<Duration> _position;
  StreamSubscription<Duration>? _positionSub;
  final GlobalKey _lyricsViewKey = GlobalKey();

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
  }

  @override
  void dispose() {
    _handler.nowPlaying.removeListener(_onTrackChanged);
    _positionSub?.cancel();
    _position.dispose();
    _releaseHold?.call();
    super.dispose();
  }

  void _onTrackChanged() {
    if (!mounted) return;
    final track = _handler.currentTrack;
    if (track == null) {
      // Not from inside the notification: the navigator may be mid-update.
      Future.microtask(() {
        if (!mounted) return;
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

  // ---------------------------------------------------------------------------
  // Lyrics
  // ---------------------------------------------------------------------------

  void _toggleLyrics() {
    Haptics.selection();
    if (_calibrating != null) _endCalibration();
    setState(() => _showLyrics = !_showLyrics);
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
            GestureDetector(
              behavior: HitTestBehavior.translucent,
              onVerticalDragEnd: (details) {
                if ((details.primaryVelocity ?? 0) > 480) {
                  Haptics.selection();
                  Navigator.of(context).maybePop();
                }
              },
              child: SafeArea(
                minimum: const EdgeInsets.only(top: 8, bottom: 8),
                child: track == null ? const SizedBox.shrink() : _player(track),
              ),
            ),
          ],
        ),
      ),
    );
  }

  static const double _gutter = 28;

  /// How far an end button's touch area reaches past its glyph: half of
  /// what the 52 pt target adds to the 28 pt glyph.
  static const double _reach = 12;

  Widget _player(Track track) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final space = _Spacing.of(
          constraints,
          textScaler: MediaQuery.textScalerOf(context),
        );
        return Column(
          children: [
            _topBar(track),
            Expanded(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                    _gutter, space.aboveArt, _gutter, space.belowArt),
                child: AnimatedSwitcher(
                  duration: AppMotion.durationOf(context, AppMotion.base),
                  switchInCurve: AppMotion.standard,
                  switchOutCurve: AppMotion.standardReverse,
                  child: _showLyrics
                      ? KeyedSubtree(
                          key: const ValueKey('lyrics'),
                          child: _lyricsPane(),
                        )
                      : _Artwork(
                          key: const ValueKey('art'),
                          track: track,
                          handler: _handler,
                          onTap: _toggleLyrics,
                        ),
                ),
              ),
            ),
            Padding(
              // The buttons at either end reach into the gutter: their
              // glyphs line up with the title and the progress bar while
              // each one's touch area stays centred on it.
              padding: const EdgeInsets.symmetric(horizontal: _gutter - _reach),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _titleRow(track),
                  SizedBox(height: space.aboveSeek),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: _reach),
                    child: ValueListenableBuilder<int>(
                      valueListenable: TrimStore.changes,
                      builder: (context, _, __) {
                        final trim = TrimStore.of(track.id);
                        return PlayerSeekBar(
                          // A drag held across a track change is dropped
                          // with it.
                          key: ValueKey(track.id),
                          position: _position,
                          duration: _handler.durationNotifier,
                          fallback: Duration(seconds: track.duration),
                          onSeek: _handler.seek,
                          start: trim?.start ?? Duration.zero,
                          end: trim?.end,
                        );
                      },
                    ),
                  ),
                  SizedBox(height: space.aboveTransport),
                  _transport(),
                  SizedBox(height: space.belowTransport),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _topBar(Track track) {
    final calibrating = _calibrating != null;
    return SizedBox(
      height: 48,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: [
            SizedBox(
              width: 144,
              child: Align(
                alignment: Alignment.centerLeft,
                child: calibrating
                    ? TextButton(
                        onPressed: () => _calibrate(0),
                        child: const Text('重置'),
                      )
                    : IconButton(
                        tooltip: '收起',
                        onPressed: () => Navigator.of(context).maybePop(),
                        icon: const Icon(Icons.keyboard_arrow_down_rounded,
                            color: AppColors.textPrimary, size: 30),
                      ),
              ),
            ),
            Expanded(
              child: Center(
                // Calibrating, the instruction is a banner over the lyrics:
                // squeezed between the bar's buttons it shrank to nothing.
                child: calibrating
                    ? const SizedBox.shrink()
                    : FittedBox(
                        fit: BoxFit.scaleDown,
                        child: _SleepBadge(handler: _handler),
                      ),
              ),
            ),
            SizedBox(
              width: 144,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (calibrating)
                    TextButton(
                      onPressed: _endCalibration,
                      child: const Text(
                        '完成',
                        style: TextStyle(
                          color: AppColors.accent,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    )
                  else ...[
                    AnimatedSwitcher(
                      duration: AppMotion.durationOf(context, AppMotion.fast),
                      switchInCurve: AppMotion.standard,
                      switchOutCurve: AppMotion.standardReverse,
                      child: _showLyrics
                          ? IconButton(
                              key: const ValueKey('lyrics-options'),
                              tooltip: '歌词选项',
                              onPressed: _openLyricsSheet,
                              icon: const Icon(Icons.tune_rounded,
                                  color: AppColors.textPrimary, size: 22),
                            )
                          : const SizedBox.shrink(
                              key: ValueKey('no-lyrics-options')),
                    ),
                    IconButton(
                      tooltip: '歌词',
                      onPressed: _toggleLyrics,
                      icon: Icon(
                        _showLyrics
                            ? Icons.lyrics_rounded
                            : Icons.lyrics_outlined,
                        color: _showLyrics
                            ? AppColors.accent
                            : AppColors.textPrimary,
                        size: 23,
                      ),
                    ),
                    IconButton(
                      tooltip: '更多',
                      onPressed: () =>
                          TrackSheet.show(context, track, forPlayer: true),
                      icon: const Icon(Icons.more_horiz_rounded,
                          color: AppColors.textPrimary, size: 26),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _lyricsPane() {
    return ValueListenableBuilder<LyricsState>(
      valueListenable: _lyrics.state,
      builder: (context, state, _) {
        switch (state.status) {
          case LyricsStatus.loading:
            return const _LyricsLoading();
          case LyricsStatus.empty:
            return _LyricsEmpty(
                onFind: _openLyricsSheet, onBack: _toggleLyrics);
          case LyricsStatus.ready:
            final view = LyricsView(
              key: _lyricsViewKey,
              lyrics: state.lyrics,
              position: _position,
              playing: _handler.playingNotifier,
              onSeek: _handler.seek,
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

  Widget _titleRow(Track track) {
    final library = AppServices.instance.library;
    return Row(
      children: [
        const SizedBox(width: _reach),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MarqueeText(
                text: track.title,
                style: AppTypography.title.copyWith(fontSize: 22),
              ),
              const SizedBox(height: 2),
              MarqueeText(
                text: LibraryController.artistOf(track),
                style: AppTypography.body.copyWith(
                  color: AppColors.textSecondary,
                  fontSize: 16,
                ),
              ),
            ],
          ),
        ),
        ListenableBuilder(
          listenable: library,
          builder: (context, _) {
            final favorite = library.isFavorite(track.id);
            return IconButton(
              tooltip: favorite ? '取消收藏' : '收藏',
              padding: EdgeInsets.zero,
              // The glyph's right edge on the progress bar's.
              constraints: const BoxConstraints.tightFor(
                  width: 26 + 2 * _reach, height: 52),
              onPressed: () async {
                Haptics.light();
                // The song this was pressed for, whatever plays by the time
                // the write lands.
                await DatabaseService.toggleFavorite(track);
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
  Widget _transport() {
    return ValueListenableBuilder<PlaybackQueueSnapshot>(
      valueListenable: _handler.queueNotifier,
      builder: (context, queue, _) {
        final (IconData modeIcon, String modeLabel) = queue.isShuffle
            ? (Icons.shuffle_rounded, '随机播放')
            : queue.loopMode == LoopMode.one
                ? (Icons.repeat_one_rounded, '单曲循环')
                : (Icons.repeat_rounded, '列表循环');
        return Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            _SideButton(
              tooltip: modeLabel,
              icon: modeIcon,
              active: queue.isShuffle || queue.loopMode == LoopMode.one,
              onPressed: () {
                Haptics.medium();
                _handler.cyclePlayMode();
              },
            ),
            _SkipButton(
              tooltip: '上一首',
              icon: Icons.skip_previous_rounded,
              onPressed: () {
                Haptics.selection();
                _handler.skipToPrevious();
              },
            ),
            ValueListenableBuilder<bool>(
              valueListenable: _handler.playingNotifier,
              builder: (context, playing, _) => _PlayButton(
                playing: playing,
                onPressed: () {
                  Haptics.light();
                  _handler.togglePlayPause();
                },
              ),
            ),
            _SkipButton(
              tooltip: '下一首',
              icon: Icons.skip_next_rounded,
              onPressed: () {
                Haptics.selection();
                _handler.skipToNext();
              },
            ),
            _SideButton(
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

/// How the player's spare height is shared out.
///
/// The artwork is as wide as the page allows; the rows below it have fixed
/// heights. What is left over goes mostly around the controls — that is
/// where thumbs work — and the rest above and below the artwork, a little
/// more below so the cover sits high rather than floating mid-screen.
class _Spacing {
  final double aboveArt;
  final double belowArt;
  final double aboveSeek;
  final double aboveTransport;
  final double belowTransport;

  const _Spacing._(
    this.aboveArt,
    this.belowArt,
    this.aboveSeek,
    this.aboveTransport,
    this.belowTransport,
  );

  /// Top bar, title, seek bar and transport, before any spacing.
  static const double _rows = 48 + 52 + 46 + _PlayButton.size;

  static _Spacing of(BoxConstraints box, {required TextScaler textScaler}) {
    final art = box.maxWidth - 2 * _NowPlayingPageState._gutter;
    // Text rows grow with the system font size.
    final text = (textScaler.scale(22) - 22) * 1.2 +
        (textScaler.scale(16) - 16) * 1.4 +
        (textScaler.scale(11.5) - 11.5) * 1.2;
    final spare = box.maxHeight - _rows - text - art;
    // A short screen keeps comfortable gaps and lets the artwork shrink.
    final s = spare < 96 ? 96.0 : spare;
    return _Spacing._(s * 0.16, s * 0.24, s * 0.16, s * 0.20, s * 0.24);
  }
}

/// The cover. Breathes with play/pause; tap for lyrics, swipe to skip.
class _Artwork extends StatelessWidget {
  final Track track;
  final BiliBeatsAudioHandler handler;
  final VoidCallback onTap;

  const _Artwork({
    super.key,
    required this.track,
    required this.handler,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final baseDuration = AppMotion.durationOf(context, AppMotion.base);
    final slowDuration = AppMotion.durationOf(context, AppMotion.slow);

    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest.shortestSide;
        return Center(
          child: Semantics(
            button: true,
            label: '显示歌词',
            child: GestureDetector(
              onTap: onTap,
              onHorizontalDragEnd: (details) {
                final velocity = details.primaryVelocity ?? 0;
                if (velocity.abs() < 300) return;
                Haptics.selection();
                velocity < 0 ? handler.skipToNext() : handler.skipToPrevious();
              },
              child: ValueListenableBuilder<bool>(
                valueListenable: handler.playingNotifier,
                builder: (context, playing, child) => AnimatedScale(
                  scale: playing ? 1.0 : 0.88,
                  duration: slowDuration,
                  curve: AppMotion.springBouncy,
                  child: child,
                ),
                child: Container(
                  width: size,
                  height: size,
                  decoration: const BoxDecoration(
                    borderRadius:
                        BorderRadius.all(Radius.circular(AppRadius.lg)),
                    boxShadow: [
                      BoxShadow(
                        color: AppColors.black55,
                        blurRadius: 48,
                        spreadRadius: -12,
                        offset: Offset(0, 24),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(AppRadius.lg),
                    child: AnimatedSwitcher(
                      duration: baseDuration,
                      child: CachedCoverImage(
                        key: ValueKey('${track.id}${track.coverUrl}'),
                        url: track.coverUrl,
                        width: size,
                        height: size,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _LyricsLoading extends StatelessWidget {
  const _LyricsLoading();

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Shimmer(width: 220, height: 20),
          SizedBox(height: 18),
          Shimmer(width: 160, height: 20),
          SizedBox(height: 18),
          Shimmer(width: 190, height: 20),
        ],
      ),
    );
  }
}

class _LyricsEmpty extends StatelessWidget {
  final VoidCallback onFind;
  final VoidCallback onBack;

  const _LyricsEmpty({required this.onFind, required this.onBack});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onBack,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '暂无歌词',
              style: AppTypography.title.copyWith(color: AppColors.white45),
            ),
            const SizedBox(height: 16),
            OutlinedButton(
              onPressed: onFind,
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.textPrimary,
                side: const BorderSide(color: AppColors.white24),
                shape: const StadiumBorder(),
                padding:
                    const EdgeInsets.symmetric(horizontal: 22, vertical: 10),
              ),
              child: const Text('查找歌词'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Shown at the top only while a sleep timer runs.
class _SleepBadge extends StatelessWidget {
  final BiliBeatsAudioHandler handler;

  const _SleepBadge({required this.handler});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SleepTimerState>(
      valueListenable: handler.sleepTimerNotifier,
      builder: (context, sleep, _) {
        if (!sleep.isActive) return const SizedBox.shrink();
        return Semantics(
          button: true,
          label: '睡眠定时',
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              customBorder: const StadiumBorder(),
              onTap: () => SleepTimerSheet.show(context),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                child: Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: DecoratedBox(
                    decoration: const ShapeDecoration(
                      color: AppColors.white10,
                      shape: StadiumBorder(),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 6),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.bedtime_rounded,
                              size: 14, color: AppColors.textSecondary),
                          const SizedBox(width: 6),
                          Text(
                            sleep.mode == SleepTimerMode.endOfTrack
                                ? '播完本首'
                                : formatDuration(sleep.remaining),
                            style: AppTypography.caption.copyWith(
                              color: AppColors.textSecondary,
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _PlayButton extends StatelessWidget {
  final bool playing;
  final VoidCallback onPressed;

  const _PlayButton({required this.playing, required this.onPressed});

  static const double size = 76;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.textPrimary,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        highlightColor: AppColors.black08,
        splashColor: AppColors.black12,
        onTap: onPressed,
        child: SizedBox(
          width: size,
          height: size,
          child: Tooltip(
            message: playing ? '暂停' : '播放',
            child: AnimatedSwitcher(
              duration: AppMotion.durationOf(context, AppMotion.instant),
              transitionBuilder: (child, animation) =>
                  ScaleTransition(scale: animation, child: child),
              child: Icon(
                playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                key: ValueKey(playing),
                size: 42,
                color: AppColors.background,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Previous / next.
class _SkipButton extends StatelessWidget {
  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;

  const _SkipButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 54, height: 60),
      icon: Icon(icon, size: 44, color: AppColors.textPrimary),
    );
  }
}

/// Play mode and queue, at the two ends of the transport row. The glyph is
/// in the middle of its target, which reaches [_NowPlayingPageState._reach]
/// into the gutter so the glyph lines up with the progress bar's ends.
class _SideButton extends StatelessWidget {
  final String tooltip;
  final IconData icon;
  final bool active;
  final VoidCallback onPressed;

  const _SideButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.active = false,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(
          width: 28 + 2 * _NowPlayingPageState._reach, height: 60),
      icon: Icon(
        icon,
        size: 28,
        color: active ? AppColors.accent : AppColors.textSecondary,
      ),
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
        color: AppColors.accent22,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: AppColors.accent50),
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

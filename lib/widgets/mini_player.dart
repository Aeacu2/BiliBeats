import 'dart:async';

import 'package:flutter/material.dart';

import '../models/track.dart';
import '../services/audio_player_handler.dart';
import '../services/trim_store.dart';
import '../state/library_controller.dart';
import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../theme/motion.dart';
import '../utils/snack.dart';
import 'cached_cover_image.dart';
import 'player_seek_bar.dart';

/// The docked player.
///
/// Everything it shows comes straight from the handler, which reads it from
/// the native player — so the card always names the song you hear. While a
/// requested song is still downloading, the card keeps showing the current
/// song and says what is being prepared instead of jumping ahead.
///
/// With nothing playing and nothing on its way there is no card at all.
/// Tap to open the player; swipe sideways to change song.
class MiniPlayer extends StatelessWidget {
  final BiliBeatsAudioHandler handler;
  final VoidCallback onTap;

  const MiniPlayer({
    super.key,
    required this.handler,
    required this.onTap,
  });

  static const double _height = 70;
  static const double _art = 48;
  static const double _gutter = 14;

  static const BorderRadius cardRadius =
      BorderRadius.all(Radius.circular(AppRadius.lg));

  static EdgeInsets cardPadding(double bottomInset) => EdgeInsets.fromLTRB(
        _gutter,
        0,
        _gutter,
        bottomInset > 0 ? bottomInset : _gutter,
      );

  @override
  Widget build(BuildContext context) {
    final inset = MediaQuery.paddingOf(context).bottom;
    return ListenableBuilder(
      listenable: Listenable.merge([
        handler.nowPlaying,
        handler.playingNotifier,
        handler.preparing,
      ]),
      builder: (context, _) {
        final track = handler.nowPlaying.value;
        final preparing = handler.preparing.value;
        final visible = track != null || preparing != null;
        // Text can grow with the system font size; the card grows with it.
        final scaler = MediaQuery.textScalerOf(context);
        final extra = (scaler.scale(16) - 16) + (scaler.scale(13) - 13);

        return AnimatedSize(
          duration: AppMotion.durationOf(context, AppMotion.base),
          curve: AppMotion.standard,
          alignment: Alignment.bottomCenter,
          child: !visible
              ? SizedBox(width: double.infinity, height: inset)
              : Padding(
                  padding: cardPadding(inset),
                  child: DecoratedBox(
                    decoration: const BoxDecoration(
                      borderRadius: cardRadius,
                      boxShadow: [
                        BoxShadow(
                          color: AppColors.black50,
                          blurRadius: 20,
                          offset: Offset(0, 6),
                        ),
                      ],
                    ),
                    child: Material(
                      color: AppColors.surfaceRaised,
                      shape: const RoundedRectangleBorder(
                        borderRadius: cardRadius,
                        side: BorderSide(color: AppColors.hairlineStrong),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: SizedBox(
                        height: _height + (extra > 0 ? extra : 0),
                        child: track == null
                            ? _preparingOnly(preparing!)
                            : _active(context, track, preparing),
                      ),
                    ),
                  ),
                ),
        );
      },
    );
  }

  Widget _preparingOnly(Track preparing) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.sm),
            child: CachedCoverImage(
              url: preparing.coverUrl,
              width: _art,
              height: _art,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(child: _preparingLine(preparing, AppTypography.bodyMedium)),
        ],
      ),
    );
  }

  Widget _preparingLine(Track preparing, TextStyle style) {
    return Row(
      children: [
        const SizedBox(
          width: 10,
          height: 10,
          child: CircularProgressIndicator(
              strokeWidth: 1.5, color: AppColors.indigo),
        ),
        const SizedBox(width: 7),
        Expanded(
          child: Semantics(
            liveRegion: true,
            child: Text(
              '正在准备「${preparing.title}」',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
        ),
      ],
    );
  }

  Widget _active(BuildContext context, Track track, Track? preparing) {
    final playing = handler.playingNotifier.value;
    final artist = LibraryController.artistOf(track);
    return Stack(
      children: [
        Row(
          children: [
            Expanded(
              child: Semantics(
                button: true,
                label: '打开播放器：${track.title}，$artist'
                    '${preparing == null ? '' : '。正在准备${preparing.title}'}',
                liveRegion: preparing != null,
                onTap: onTap,
                child: ExcludeSemantics(
                  child: GestureDetector(
                    onHorizontalDragEnd: (details) {
                      final velocity = details.primaryVelocity ?? 0;
                      if (velocity.abs() < 300) return;
                      Haptics.selection();
                      unawaited(_runPlaybackAction(
                        context,
                        velocity < 0
                            ? handler.skipToNext
                            : handler.skipToPrevious,
                      ));
                    },
                    child: InkWell(
                      borderRadius: const BorderRadius.horizontal(
                        left: Radius.circular(AppRadius.lg),
                        right: Radius.circular(AppRadius.md),
                      ),
                      onTap: onTap,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(10, 0, 4, 0),
                        child: Row(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              child: CachedCoverImage(
                                url: track.coverUrl,
                                width: _art,
                                height: _art,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    track.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: AppTypography.body.copyWith(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w600,
                                      height: 1.25,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  preparing != null
                                      ? _preparingLine(
                                          preparing,
                                          AppTypography.caption.copyWith(
                                            fontSize: 13,
                                            color: AppColors.indigo,
                                          ),
                                        )
                                      : Text(
                                          artist,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: AppTypography.caption
                                              .copyWith(fontSize: 13),
                                        ),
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
            _button(
              tooltip: playing ? '暂停' : '播放',
              primary: true,
              icon: AnimatedSwitcher(
                duration: AppMotion.durationOf(context, AppMotion.instant),
                transitionBuilder: (child, animation) =>
                    ScaleTransition(scale: animation, child: child),
                child: Icon(
                  playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                  key: ValueKey(playing),
                  size: 28,
                  color: AppColors.background,
                ),
              ),
              onPressed: () {
                Haptics.light();
                unawaited(_runPlaybackAction(context, handler.togglePlayPause));
              },
            ),
            _button(
              tooltip: '下一首',
              icon: const Icon(Icons.skip_next_rounded,
                  size: 27, color: AppColors.textPrimary),
              onPressed: () {
                Haptics.selection();
                unawaited(_runPlaybackAction(context, handler.skipToNext));
              },
            ),
            const SizedBox(width: 6),
          ],
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: IgnorePointer(
            child: _Progress(
              key: ValueKey(track.id),
              handler: handler,
              initialPosition: handler.position,
            ),
          ),
        ),
      ],
    );
  }

  Widget _button({
    required String tooltip,
    required Widget icon,
    required VoidCallback onPressed,
    bool primary = false,
  }) {
    return SizedBox(
      width: 52,
      height: 56,
      child: IconButton(
        tooltip: tooltip,
        padding: EdgeInsets.zero,
        onPressed: onPressed,
        icon: primary
            ? DecoratedBox(
                decoration: const BoxDecoration(
                  color: AppColors.indigo,
                  shape: BoxShape.circle,
                ),
                child: SizedBox.square(
                  dimension: 40,
                  child: Center(child: icon),
                ),
              )
            : icon,
      ),
    );
  }

  Future<void> _runPlaybackAction(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (error) {
      debugPrint('Mini player action failed: $error');
      if (!context.mounted) return;
      showAppSnackBar(ScaffoldMessenger.of(context), message: '播放操作失败，请重试');
    }
  }
}

class _Progress extends StatefulWidget {
  final BiliBeatsAudioHandler handler;
  final Duration initialPosition;

  const _Progress({
    super.key,
    required this.handler,
    required this.initialPosition,
  });

  @override
  State<_Progress> createState() => _ProgressState();
}

class _ProgressState extends State<_Progress> {
  late Listenable _meta = Listenable.merge([
    widget.handler.durationNotifier,
    TrimStore.changes,
  ]);

  @override
  void didUpdateWidget(covariant _Progress oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.handler != widget.handler) {
      _meta = Listenable.merge([
        widget.handler.durationNotifier,
        TrimStore.changes,
      ]);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _meta,
      builder: (context, _) {
        final id = widget.handler.nowPlaying.value?.id;
        final trim = id == null ? null : TrimStore.of(id);
        final span = trimmedSpan(widget.handler.durationNotifier.value,
            start: trim?.start ?? Duration.zero, end: trim?.end);
        final total = (span.end - span.start).inMilliseconds;
        return StreamBuilder<Duration>(
          stream: widget.handler.positionStream,
          initialData: widget.initialPosition,
          builder: (context, snapshot) {
            final position = (snapshot.data ?? Duration.zero) - span.start;
            final fraction = total <= 0
                ? 0.0
                : (position.inMilliseconds / total).clamp(0.0, 1.0);
            return SizedBox(
              height: 2,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  const ColoredBox(color: AppColors.hairline),
                  FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: fraction,
                    child: const ColoredBox(color: AppColors.indigo),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

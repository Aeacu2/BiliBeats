import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../app/app_services.dart';
import '../models/track.dart';
import '../state/library_controller.dart';
import '../theme/app_theme.dart';
import '../utils/format.dart';
import 'cached_cover_image.dart';
import 'track_download_button.dart';
import 'track_sheet.dart';

/// The one song row.
///
/// Every list — library, playlists, search, queue — draws songs with this,
/// so a song looks and behaves the same wherever it appears. A row carries
/// two lines of text and a single control: a download button until the song
/// is on the device, then ⋯. The row that is actually playing is marked
/// (read from the player, not guessed from the last tap).
class SongTile extends StatelessWidget {
  final Track track;
  final VoidCallback? onTap;
  final bool showActions;
  final bool? checked;

  /// Video title and source credit for online results.
  final bool showSource;

  /// Leading widget override (e.g. a selection check in edit mode).
  final Widget? leading;

  /// Replaces the default trailing control.
  final Widget? trailing;

  /// The queue the song's sheet should play within.
  final List<Track>? queue;

  /// Second line override (file size in download management, an error…).
  final String? detail;

  static const double artSize = 48;
  static const double extent = 64;

  static double extentOf(BuildContext context, {bool showSource = false}) {
    final scale = MediaQuery.textScalerOf(context);
    final textHeight =
        scale.scale(15) * (showSource ? 2.5 : 1.25) + scale.scale(13) * 1.3;
    return math.max(extent, textHeight + 19).ceilToDouble();
  }

  const SongTile({
    super.key,
    required this.track,
    this.onTap,
    this.showActions = true,
    this.showSource = false,
    this.checked,
    this.leading,
    this.trailing,
    this.queue,
    this.detail,
  });

  static Track _resolve(LibraryController library, Track track) =>
      library.downloadedTrack(track.id) ?? track;

  @override
  Widget build(BuildContext context) {
    final services = AppServices.instance;
    final handler = services.handler;

    return Semantics(
      checked: checked,
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(AppRadius.md),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: showActions
              ? () => TrackSheet.show(
                    context,
                    _resolve(services.library, track),
                    queue: queue,
                  )
              : null,
          borderRadius: BorderRadius.circular(AppRadius.md),
          child: SizedBox(
            height: extentOf(context, showSource: showSource),
            child: Padding(
              padding: const EdgeInsets.only(left: 4),
              child: Row(
                children: [
                  if (leading != null) ...[leading!, const SizedBox(width: 12)],
                  _Selected(
                    listenables: [services.library],
                    select: () => _resolve(services.library, track).coverUrl,
                    builder: (context, coverUrl) => ClipRRect(
                      borderRadius: BorderRadius.circular(AppRadius.sm - 2),
                      child: CachedCoverImage(
                        url: coverUrl,
                        width: artSize,
                        height: artSize,
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: _Selected(
                      listenables: [handler.nowPlaying, services.library],
                      select: () {
                        final resolved = _resolve(services.library, track);
                        return (
                          current: handler.nowPlaying.value?.id == resolved.id,
                          downloaded:
                              services.library.isDownloaded(resolved.id),
                          title: showSource && track.rawTitle.isNotEmpty
                              ? track.rawTitle
                              : resolved.title,
                          artist: showSource
                              ? track.rawUploader ?? track.uploader
                              : LibraryController.artistOf(resolved),
                          duration: showSource && track.duration > 0
                              ? track.duration
                              : resolved.duration,
                        );
                      },
                      builder: (context, state) {
                        final (
                          :current,
                          :downloaded,
                          :title,
                          :artist,
                          :duration,
                        ) = state;
                        final second = detail ??
                            (showSource
                                ? [
                                    if (duration > 0)
                                      formatDuration(
                                          Duration(seconds: duration)),
                                    if (artist.isNotEmpty)
                                      artist == 'UP主' ? artist : 'UP 主 $artist',
                                  ].join(' · ')
                                : !downloaded && duration > 0
                                    ? '$artist · ${formatDuration(Duration(seconds: duration))}'
                                    : artist);
                        return Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Semantics(
                              label: current ? '当前曲目：$title' : null,
                              excludeSemantics: current,
                              child: Text(
                                title,
                                maxLines: showSource ? 2 : 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppTypography.body.copyWith(
                                  fontWeight: current
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  height: 1.25,
                                  color: current
                                      ? AppColors.accent
                                      : AppColors.textPrimary,
                                ),
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              second,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style:
                                  AppTypography.caption.copyWith(fontSize: 13),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                  if (trailing != null)
                    trailing!
                  else if (showActions)
                    _Selected(
                      listenables: [services.library],
                      select: () => services.library.isDownloaded(track.id),
                      builder: (context, downloaded) => downloaded
                          ? _MoreButton(track: track, queue: queue)
                          : TrackDownloadButton(track: track, size: 22),
                    )
                  else
                    const SizedBox(width: 12),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MoreButton extends StatelessWidget {
  final Track track;
  final List<Track>? queue;

  const _MoreButton({required this.track, this.queue});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 48,
      height: 48,
      child: IconButton(
        tooltip: '更多',
        padding: EdgeInsets.zero,
        onPressed: () => TrackSheet.show(
          context,
          SongTile._resolve(AppServices.instance.library, track),
          queue: queue,
        ),
        icon: const Icon(
          Icons.more_horiz_rounded,
          color: AppColors.textFaint,
          size: 22,
        ),
      ),
    );
  }
}

/// Rebuilds [builder] only when what [select] reads from [listenables]
/// changes. A row listens to the whole library and to the player, yet
/// almost every change there (another song starting, a playlist edit)
/// leaves the row as it was.
class _Selected<T> extends StatefulWidget {
  final List<Listenable> listenables;
  final T Function() select;
  final Widget Function(BuildContext context, T value) builder;

  const _Selected({
    required this.listenables,
    required this.select,
    required this.builder,
  });

  @override
  State<_Selected<T>> createState() => _SelectedState<T>();
}

class _SelectedState<T> extends State<_Selected<T>> {
  late T _value = widget.select();

  @override
  void initState() {
    super.initState();
    for (final l in widget.listenables) {
      l.addListener(_changed);
    }
  }

  @override
  void didUpdateWidget(covariant _Selected<T> old) {
    super.didUpdateWidget(old);
    if (!listEquals(old.listenables, widget.listenables)) {
      for (final l in old.listenables) {
        l.removeListener(_changed);
      }
      for (final l in widget.listenables) {
        l.addListener(_changed);
      }
    }
    // A recycled row may now show another song.
    _value = widget.select();
  }

  @override
  void dispose() {
    for (final l in widget.listenables) {
      l.removeListener(_changed);
    }
    super.dispose();
  }

  void _changed() {
    final next = widget.select();
    if (next != _value) setState(() => _value = next);
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _value);
}

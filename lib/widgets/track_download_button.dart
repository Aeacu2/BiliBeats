import 'dart:async';

import 'package:flutter/material.dart';

import '../models/track.dart';
import '../services/audio_download_service.dart';
import '../services/database_service.dart';
import '../services/download_manager.dart';
import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../theme/motion.dart';
import 'progress_ring.dart';

/// A context-aware download/play button with an Apple Music–style progress
/// ring while downloading. Morphs: download → ring → play.
class TrackDownloadButton extends StatefulWidget {
  final Track track;
  final double size;

  /// Called when the track is already downloaded and the user taps play.
  final VoidCallback? onPlay;

  const TrackDownloadButton({
    super.key,
    required this.track,
    this.size = 26,
    this.onPlay,
  });

  @override
  State<TrackDownloadButton> createState() => _TrackDownloadButtonState();
}

class _TrackDownloadButtonState extends State<TrackDownloadButton> {
  StreamSubscription<String>? _sub;
  StreamSubscription<void>? _libSub;
  bool _isDownloaded = false;
  bool _wasDownloading = false;
  double _fraction = 0.0;

  void _syncTaskState() {
    final task = DownloadManager.instance.taskFor(widget.track.id);
    _wasDownloading = task != null;
    _fraction = task?.fraction ?? 0.0;
  }

  @override
  void initState() {
    super.initState();
    _syncTaskState();
    _refresh();
    // One targeted subscription per row. Events carry the changed track id,
    // so a row wakes only for its own track, and the manager's relay of
    // playback-path completions (see DownloadManager._onProgress) covers the
    // downloads that never pass through startDownload — previously this
    // needed a second, chunk-frequency subscription to the raw progress
    // stream on every row.
    _sub = DownloadManager.instance.updates.listen((changedId) {
      if (!mounted || changedId != widget.track.id) return;
      final task = DownloadManager.instance.taskFor(widget.track.id);
      final downloading = task != null;
      final fraction = task?.fraction ?? 0.0;
      final finished = _wasDownloading && !downloading;
      if (!finished &&
          downloading == _wasDownloading &&
          fraction == _fraction) {
        // Same state — but an untracked (playback-path) download's
        // completion event is the only signal its file reached disk.
        if (!downloading && !_isDownloaded) _refresh();
        return;
      }
      if (finished) _refresh();
      _wasDownloading = downloading;
      _fraction = fraction;
      setState(() {});
    });
    // Library changes (e.g. removing a download elsewhere) bypass the
    // download manager, so a preserved row would keep showing Play after
    // its file is gone. Re-stat on library updates; the stat is cheap and
    // these events are rare.
    _libSub = DatabaseService.libraryUpdateStream.listen((_) {
      if (mounted) _refresh();
    });
  }

  @override
  void didUpdateWidget(covariant TrackDownloadButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track.id != widget.track.id) {
      // Reset synchronously: _refresh() is async and the old track's flag
      // would otherwise paint one stale frame.
      _isDownloaded = false;
      _syncTaskState();
      _refresh();
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    _libSub?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    // Rows recycle: by the time isDownloaded returns, this State may belong
    // to a different track (didUpdateWidget swapped it). Only commit the
    // result if the widget still shows the track we asked about.
    final trackId = widget.track.id;
    final downloaded = await AudioDownloadService.isDownloaded(widget.track);
    if (mounted && widget.track.id == trackId) {
      setState(() => _isDownloaded = downloaded);
    }
  }

  /// One box, one glyph, one place.
  ///
  /// The three states used to be built from different widgets — an IconButton
  /// when idle (with its own 48pt minimum and padding) and a bare SizedBox
  /// while downloading — so the control jumped sideways the moment you tapped
  /// it, and the glyph changed from a download arrow to a different download
  /// arrow on the way. Same footprint, same glyph, always: starting a download
  /// only draws a ring around it, exactly as the player page's primary control
  /// does.
  static const double _box = 48.0;

  @override
  Widget build(BuildContext context) {
    final task = DownloadManager.instance.taskFor(widget.track.id);

    final Widget glyph;
    final VoidCallback? onTap;
    final String tooltip;
    if (task != null) {
      glyph = Icon(Icons.download_rounded,
          color: AppColors.textSecondary, size: widget.size);
      onTap = null;
      tooltip = '下载中';
    } else if (_isDownloaded) {
      // A completed download without a play callback (e.g. a downloading
      // row) must not look like an enabled Play button that does nothing.
      final canPlay = widget.onPlay != null;

      glyph = Icon(
        canPlay ? Icons.play_circle_fill : Icons.download_done_rounded,
        color: canPlay ? AppColors.accent : AppColors.textMuted,
        size: canPlay ? widget.size + 4 : widget.size,
      );
      onTap = canPlay
          ? () {
              Haptics.light();
              widget.onPlay!();
            }
          : null;
      tooltip = canPlay ? '播放' : '已下载';
    } else {
      glyph = Icon(Icons.download_rounded,
          color: AppColors.textSecondary, size: widget.size);
      onTap = () {
        Haptics.light();
        DownloadManager.instance.startDownload(widget.track);
      };
      tooltip = '下载';
    }

    final Widget control = task != null
        ? ProgressRing(
            key: const ValueKey('progress'),
            fraction: task.fraction,
            size: widget.size + 12,
            child: glyph,
          )
        : KeyedSubtree(
            key: ValueKey(_isDownloaded
                ? (widget.onPlay != null ? 'play' : 'done')
                : 'idle'),
            child: glyph,
          );

    return Tooltip(
      message: tooltip,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: _box,
            height: _box,
            child: Center(
              child: AnimatedSwitcher(
                duration: AppMotion.durationOf(context, AppMotion.instant),
                switchInCurve: AppMotion.standard,
                switchOutCurve: AppMotion.standardReverse,
                transitionBuilder: (child, animation) =>
                    ScaleTransition(scale: animation, child: child),
                child: control,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

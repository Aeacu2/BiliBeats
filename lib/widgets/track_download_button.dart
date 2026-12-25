import 'dart:async';

import 'package:flutter/material.dart';

import '../models/track.dart';
import '../services/download_manager.dart';
import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../theme/motion.dart';
import 'progress_ring.dart';

/// Starts a download and draws its progress. The song row decides when to
/// replace it with the menu by reading the library's download membership.
class TrackDownloadButton extends StatefulWidget {
  final Track track;
  final double size;

  const TrackDownloadButton({
    super.key,
    required this.track,
    this.size = 26,
  });

  @override
  State<TrackDownloadButton> createState() => _TrackDownloadButtonState();
}

class _TrackDownloadButtonState extends State<TrackDownloadButton> {
  final _manager = DownloadManager.instance;
  late final StreamSubscription<String> _sub;
  double? _progress;

  @override
  void initState() {
    super.initState();
    _progress = _manager.taskFor(widget.track.id)?.fraction;
    _sub = _manager.updates.listen((changedId) {
      if (!mounted || changedId != widget.track.id) return;
      final progress = _manager.taskFor(changedId)?.fraction;
      if (progress != _progress) setState(() => _progress = progress);
    });
  }

  @override
  void didUpdateWidget(covariant TrackDownloadButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track.id != widget.track.id) {
      _progress = _manager.taskFor(widget.track.id)?.fraction;
    }
  }

  @override
  void dispose() {
    unawaited(_sub.cancel());
    super.dispose();
  }

  /// Starting a download adds a ring around the same glyph and touch target.
  static const double _box = 48.0;

  @override
  Widget build(BuildContext context) {
    final progress = _progress;
    final glyph = Icon(Icons.download_rounded,
        color: AppColors.textSecondary, size: widget.size);
    final Widget control = progress != null
        ? ProgressRing(
            fraction: progress,
            size: widget.size + 12,
            child: glyph,
          )
        : glyph;

    return Tooltip(
      message: progress == null ? '下载供离线播放' : '下载中',
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: progress == null
              ? () {
                  Haptics.light();
                  unawaited(_manager.startDownload(widget.track));
                }
              : null,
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

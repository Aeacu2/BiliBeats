import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../utils/format.dart';

/// Playback position: a thin line you can grab, with the elapsed and
/// remaining time beneath it.
///
/// While the thumb is held the bar shows the dragged value rather than the
/// live position, and seeks once on release.
///
/// A trimmed song ([start], [end]) is shown as the part that plays: the bar
/// and both times span the trim, while [position] and [onSeek] stay in the
/// file's time.
class PlayerSeekBar extends StatefulWidget {
  final ValueListenable<Duration> position;
  final ValueListenable<Duration> duration;

  /// Used until the real duration is known.
  final Duration fallback;
  final ValueChanged<Duration> onSeek;

  /// Where the song starts in the file.
  final Duration start;

  /// Where it ends; null for the end of the file.
  final Duration? end;

  const PlayerSeekBar({
    super.key,
    required this.position,
    required this.duration,
    required this.fallback,
    required this.onSeek,
    this.start = Duration.zero,
    this.end,
  });

  @override
  State<PlayerSeekBar> createState() => _PlayerSeekBarState();
}

class _PlayerSeekBarState extends State<PlayerSeekBar> {
  double? _drag;
  Duration? _pendingSeek;
  Timer? _pendingTimer;

  static const TextStyle _time = TextStyle(
    color: AppColors.textSecondary,
    fontSize: 12,
    fontWeight: FontWeight.w500,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  @override
  void initState() {
    super.initState();
    widget.position.addListener(_onPositionChanged);
  }

  @override
  void didUpdateWidget(covariant PlayerSeekBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.position != widget.position) {
      oldWidget.position.removeListener(_onPositionChanged);
      widget.position.addListener(_onPositionChanged);
    }
    if (oldWidget.position != widget.position ||
        oldWidget.duration != widget.duration ||
        oldWidget.fallback != widget.fallback ||
        oldWidget.start != widget.start ||
        oldWidget.end != widget.end) {
      _pendingTimer?.cancel();
      _pendingTimer = null;
      _drag = null;
      _pendingSeek = null;
    }
  }

  @override
  void dispose() {
    widget.position.removeListener(_onPositionChanged);
    _pendingTimer?.cancel();
    super.dispose();
  }

  void _onPositionChanged() {
    final target = _pendingSeek;
    if (target == null) return;
    if ((widget.position.value - target).abs() <= const Duration(seconds: 1)) {
      _pendingTimer?.cancel();
      _pendingTimer = null;
      setState(() => _pendingSeek = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.duration, widget.position]),
      builder: (context, _) {
        final known = widget.duration.value;
        final span = trimmedSpan(
          known > Duration.zero ? known : widget.fallback,
          start: widget.start,
          end: widget.end,
        );
        final total = (span.end - span.start).inMilliseconds / 1000.0;
        final enabled = total > 0;
        final max = enabled ? total : 1.0;
        final shownPosition = _pendingSeek ?? widget.position.value;
        final at = enabled
            ? (_drag ?? (shownPosition - span.start).inMilliseconds / 1000.0)
                .clamp(0.0, max)
            : 0.0;
        Duration seconds(double s) =>
            Duration(milliseconds: (s * 1000).round());

        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: _drag == null ? 4 : 6,
                activeTrackColor: AppColors.indigo,
                inactiveTrackColor: AppColors.white24,
                thumbColor: AppColors.indigo,
                overlayColor: AppColors.indigo.withValues(alpha: 0.15),
                trackShape: const _FullWidthTrack(),
                thumbShape: RoundSliderThumbShape(
                  enabledThumbRadius: _drag == null ? 5 : 7,
                  elevation: 0,
                  pressedElevation: 0,
                ),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
              ),
              child: SizedBox(
                height: 48,
                child: Semantics(
                  label: '播放进度',
                  child: Slider(
                    value: at,
                    max: max,
                    semanticFormatterCallback: (v) =>
                        formatDuration(seconds(v)),
                    onChangeStart: enabled
                        ? (v) {
                            _pendingTimer?.cancel();
                            _pendingTimer = null;
                            setState(() {
                              _pendingSeek = null;
                              _drag = v;
                            });
                          }
                        : null,
                    onChanged:
                        enabled ? (v) => setState(() => _drag = v) : null,
                    onChangeEnd: enabled
                        ? (v) {
                            Haptics.light();
                            final target = span.start + seconds(v);
                            _pendingTimer?.cancel();
                            _pendingTimer =
                                Timer(const Duration(milliseconds: 1200), () {
                              if (mounted) setState(() => _pendingSeek = null);
                            });
                            setState(() {
                              _drag = null;
                              _pendingSeek = target;
                            });
                            widget.onSeek(target);
                          }
                        : null,
                  ),
                ),
              ),
            ),
            OverflowBar(
              alignment: MainAxisAlignment.spaceBetween,
              spacing: 8,
              overflowSpacing: 4,
              overflowAlignment: OverflowBarAlignment.end,
              children: [
                Text(formatDuration(seconds(at)), style: _time),
                Text(
                  '-${formatDuration(enabled ? seconds(max - at) : Duration.zero)}',
                  style: _time,
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

/// The part of a [length]-long file that plays, trimmed to [start] and
/// [end]; the whole file where the trim leaves nothing (or the length is not
/// known yet and the trim would run past it).
({Duration start, Duration end}) trimmedSpan(Duration length,
    {Duration start = Duration.zero, Duration? end}) {
  if (length <= Duration.zero) {
    return (start: Duration.zero, end: Duration.zero);
  }
  var to = end ?? length;
  if (to > length) to = length;
  if (start < Duration.zero || to - start <= Duration.zero) {
    return (start: Duration.zero, end: length);
  }
  return (start: start, end: to);
}

/// A slider track that spans the whole width, so the bar lines up with the
/// title above and the times below instead of being inset by the thumb.
class _FullWidthTrack extends RoundedRectSliderTrackShape {
  const _FullWidthTrack();

  @override
  Rect getPreferredRect({
    required RenderBox parentBox,
    Offset offset = Offset.zero,
    required SliderThemeData sliderTheme,
    bool isEnabled = false,
    bool isDiscrete = false,
  }) {
    final height = sliderTheme.trackHeight ?? 3;
    final top = offset.dy + (parentBox.size.height - height) / 2;
    return Rect.fromLTWH(offset.dx, top, parentBox.size.width, height);
  }
}

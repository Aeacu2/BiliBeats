import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../app/app_services.dart';
import '../models/lyrics.dart';
import '../models/subtitles.dart';
import '../models/track.dart';
import '../services/bilibili_sdk.dart';
import '../services/lyrics_engine.dart';
import '../services/lyrics_store.dart';
import '../services/subtitle_match.dart';
import '../services/trim_store.dart';
import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../utils/format.dart';
import '../utils/snack.dart';
import 'sheet.dart';
import '../services/accompaniment.dart';

/// 裁剪: where the song starts and ends inside its video.
///
/// Two handles on one bar. While the song is playing, letting go of a handle
/// plays from there (the start, or the last seconds before the end), and
/// 从这里开始 / 到这里结束 take the moment being heard — so the cut can be
/// set by ear, without reading times.
class TrimSheet extends StatefulWidget {
  final Track track;

  const TrimSheet({super.key, required this.track});

  static Future<void> show(BuildContext context, Track track) =>
      showAppSheet<void>(context, builder: (_) => TrimSheet(track: track));

  @override
  State<TrimSheet> createState() => _TrimSheetState();
}

class _TrimSheetState extends State<TrimSheet> {
  final _handler = AppServices.instance.handler;
  late final Trim? _saved = TrimStore.of(widget.track.id);
  late Duration _length;
  late RangeValues _range;
  VoidCallback? _releaseHold;
  bool _committed = false;
  bool _suspendedEnd = false;

  /// Shortest song a trim may leave.
  static const Duration _minimum = Duration(seconds: 5);

  /// How much before the end a preview of the end starts.
  static const Duration _lead = Duration(seconds: 4);

  bool get _playingThis => _handler.currentTrack?.id == widget.track.id;

  Duration _computeLength() {
    final known =
        _playingThis ? _handler.durationNotifier.value : Duration.zero;
    final raw = known > Duration.zero
        ? known
        : Duration(seconds: widget.track.duration);
    return raw <= _minimum ? _minimum * 2 : raw;
  }

  RangeValues _clampRange(RangeValues values) {
    final maxMs = _length.inMilliseconds.toDouble();
    final minGap = math.min(_minimum.inMilliseconds.toDouble(), maxMs);
    var start = values.start.clamp(0.0, maxMs).toDouble();
    var end = values.end.clamp(0.0, maxMs).toDouble();
    if (end - start < minGap) {
      end = (start + minGap).clamp(0.0, maxMs).toDouble();
      start = (end - minGap).clamp(0.0, maxMs).toDouble();
    }
    return RangeValues(start, end);
  }

  @override
  void initState() {
    super.initState();
    _handler.nowPlaying.addListener(_onPlaybackChanged);
    _handler.durationNotifier.addListener(_onPlaybackChanged);
    if (_playingThis) _releaseHold = _handler.holdAutoAdvance();
    _length = _computeLength();
    final saved = _saved;
    _range = _clampRange(RangeValues(
      _ms(saved?.start ?? Duration.zero),
      _ms(saved?.end ?? _length),
    ));
    unawaited(_suggest());
  }

  @override
  void dispose() {
    _handler.nowPlaying.removeListener(_onPlaybackChanged);
    _handler.durationNotifier.removeListener(_onPlaybackChanged);
    _releaseHold?.call();
    _releaseHold = null;
    if (_suspendedEnd && !_committed && _saved != null) {
      unawaited(
        TrimStore.set(widget.track.id, _saved).catchError((Object _) {}),
      );
    }
    super.dispose();
  }

  void _onPlaybackChanged() {
    if (!mounted) return;
    if (_playingThis) {
      _releaseHold ??= _handler.holdAutoAdvance();
    } else {
      _releaseHold?.call();
      _releaseHold = null;
    }
    final nextLength = _computeLength();
    setState(() {
      if (nextLength != _length) {
        final atEnd = (_range.end - _length.inMilliseconds).abs() < 1;
        _length = nextLength;
        final raw = atEnd && _saved?.end == null
            ? RangeValues(_range.start, _length.inMilliseconds.toDouble())
            : _range;
        _range = _clampRange(raw);
        final suggested = _suggested;
        if (suggested != null) {
          final maxMs = _length.inMilliseconds.toDouble();
          final minMs = _minimum.inMilliseconds.toDouble();
          if (suggested.start < 0 ||
              suggested.end > maxMs ||
              suggested.end - suggested.start < minMs) {
            _suggested = null;
          }
        }
      }
    });
  }

  /// Where the song starts and ends in the video, from its subtitles and
  /// the song's timed lyrics (when logged in): offered, never applied
  /// unasked.
  RangeValues? _suggested;

  Future<void> _suggest() async {
    final track = widget.track;
    if (track.isLocal || track.bvid.isEmpty) return;
    final lyrics = LyricsStore.peek(track.id);
    if (lyrics == null || !lyrics.synced) return;
    final subtitles =
        await BilibiliSdk.fetchSubtitles(track.bvid, cid: track.cid);
    if (subtitles == null || subtitles.isEmpty || !mounted) return;
    final recording = await LyricsEngine.recordingSeconds(
      lyrics.title ?? track.title,
      artist: lyrics.artist ??
          (track.isNamed && !Accompaniment.isCredit(track.uploader)
              ? track.uploader
              : null),
      near: _length.inSeconds,
    );
    if (!mounted) return;
    final range = suggestTrim(subtitles, lyrics, _length,
        recordingSeconds: recording?.toDouble());
    if (range == null || !mounted) return;
    final startMs = range.start.inMilliseconds.toDouble();
    final endMs = (range.end ?? _length).inMilliseconds.toDouble();
    final maxMs = _length.inMilliseconds.toDouble();
    final minMs = _minimum.inMilliseconds.toDouble();
    if (startMs < 0 || endMs > maxMs || endMs - startMs < minMs) return;
    setState(() => _suggested = RangeValues(startMs, endMs));
  }

  double _ms(Duration d) =>
      d.inMilliseconds.clamp(0, _length.inMilliseconds).toDouble();

  Duration get _start => Duration(milliseconds: _range.start.round());
  Duration get _end => Duration(milliseconds: _range.end.round());

  Trim get _trim => Trim(
        start:
            _start < const Duration(milliseconds: 500) ? Duration.zero : _start,
        // Within a second of the end is the end.
        end: _length - _end < const Duration(seconds: 1) ? null : _end,
      );

  /// A handle pushed against the other stops [_minimum] short of it,
  /// rather than not moving at all.
  void _onChanged(RangeValues values) {
    final minimum = _minimum.inMilliseconds.toDouble();
    final length = _length.inMilliseconds.toDouble();
    final minGap = math.min(minimum, length);
    final next = values.start != _range.start
        ? RangeValues(
            values.start
                .clamp(0.0, math.max(0.0, _range.end - minGap))
                .toDouble(),
            _range.end)
        : RangeValues(
            _range.start,
            values.end
                .clamp(math.min(length, _range.start + minGap), length)
                .toDouble());
    setState(() => _range = next);
  }

  /// Let go of a handle: hear the cut.
  Future<void> _preview({required bool start}) async {
    if (!_playingThis) return;
    final savedEnd = _saved?.end;
    if (!_suspendedEnd && savedEnd != null) {
      try {
        await TrimStore.set(
          widget.track.id,
          _saved!.start > Duration.zero ? Trim(start: _saved!.start) : null,
        );
        _suspendedEnd = true;
      } catch (e) {
        debugPrint('Preview trim bypass skipped: $e');
      }
    }
    if (!mounted || !_playingThis) return;
    final at = start ? _start : _end - _lead;
    final target = at < _start ? _start : at;
    if (savedEnd != null && !_suspendedEnd && target >= savedEnd) {
      showAppToast(context, message: '保存后可试听新结尾');
      return;
    }
    unawaited(_handler.seek(target));
    if (!_handler.isPlaying) unawaited(_handler.play());
  }

  RangeValues? _before;

  void _setFromNow({required bool start}) {
    if (!_playingThis) return;
    Haptics.selection();
    final now = _ms(_handler.position);
    final minimum = _minimum.inMilliseconds.toDouble();
    final length = _length.inMilliseconds.toDouble();
    final minGap = math.min(minimum, length);
    setState(() {
      if (start) {
        _range = RangeValues(
            now.clamp(0.0, math.max(0.0, _range.end - minGap)).toDouble(),
            _range.end);
      } else {
        _range = RangeValues(
            _range.start,
            now
                .clamp(math.min(length, _range.start + minGap), length)
                .toDouble());
      }
    });
  }

  Future<void> _save(Trim? trim) async {
    Haptics.light();
    _committed = true;
    final messenger = ScaffoldMessenger.of(context);
    Navigator.of(context).pop();
    try {
      await TrimStore.set(widget.track.id, trim);
    } catch (e) {
      debugPrint('Trim save failed: $e');
      if (messenger.mounted) showAppSnackBar(messenger, message: '裁剪未能保存');
      return;
    }
    // Takes effect at once when the song is on and now outside the cut.
    if (trim != null && _playingThis && _handler.position < trim.start) {
      unawaited(_handler.seek(trim.start));
    }
  }

  @override
  Widget build(BuildContext context) {
    final changed = _trim != (_saved ?? const Trim());
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetTitle('裁剪', detail: '保留 ${formatDuration(_end - _start)}'),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
          child: Row(
            children: [
              _Time(label: '开始', value: _start),
              const Spacer(),
              _Time(label: '结束', value: _end, end: true),
            ],
          ),
        ),
        // Handled like the player's progress bar: a thin line the whole
        // width of the times above it, the handles small until held.
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
          child: GestureDetector(
            // A drag that strays downwards moves the handle, not the sheet.
            onVerticalDragStart: (_) {},
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: _before == null ? 3 : 5,
                activeTrackColor: AppColors.textPrimary,
                inactiveTrackColor: AppColors.white24,
                thumbColor: AppColors.textPrimary,
                overlayColor: AppColors.white12,
                rangeTrackShape: const _FullWidthRangeTrack(),
                rangeThumbShape: RoundRangeSliderThumbShape(
                  enabledThumbRadius: _before == null ? 6 : 8,
                  elevation: 0,
                  pressedElevation: 0,
                ),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
              ),
              child: SizedBox(
                height: 48,
                child: RangeSlider(
                  values: _range,
                  max: _length.inMilliseconds.toDouble(),
                  onChangeStart: (values) => setState(() => _before = values),
                  onChanged: _onChanged,
                  onChangeEnd: (values) {
                    Haptics.light();
                    final before = _before;
                    setState(() => _before = null);
                    unawaited(_preview(
                        start: before == null || values.start != before.start));
                  },
                ),
              ),
            ),
          ),
        ),
        if (_suggested case final suggested?)
          if (suggested != _range)
            SheetAction(
              icon: Icons.auto_fix_high_rounded,
              label: '只留歌曲部分',
              trailing: Text(
                '${formatDuration(Duration(milliseconds: suggested.start.round()))}'
                ' – '
                '${formatDuration(Duration(milliseconds: suggested.end.round()))}',
                style: AppTypography.caption,
              ),
              onTap: () {
                Haptics.selection();
                setState(() => _range = suggested);
              },
            ),
        if (_playingThis)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
            child: Row(
              children: [
                Expanded(
                  child: PrimaryButton(
                    icon: Icons.first_page_rounded,
                    label: '从这里开始',
                    secondary: true,
                    onPressed: () => _setFromNow(start: true),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: PrimaryButton(
                    icon: Icons.last_page_rounded,
                    label: '到这里结束',
                    secondary: true,
                    onPressed: () => _setFromNow(start: false),
                  ),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Row(
            children: [
              if (_saved != null) ...[
                Expanded(
                  child: PrimaryButton(
                    label: '还原',
                    secondary: true,
                    onPressed: () => _save(null),
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: PrimaryButton(
                  label: '保存',
                  onPressed: changed ? () => _save(_trim) : null,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Where the song itself lies in [length] of video. The subtitles say how
/// far the lyrics' clock is from the video's (the shift at which most of
/// the heard lines meet the lyrics); the recording starts at that shift —
/// its intro included, which no lyric line marks — and ends one recording
/// length ([recordingSeconds], when known) later. Null without a confirmed
/// shift, or when there is nothing worth cutting.
@visibleForTesting
({Duration start, Duration? end})? suggestTrim(
  Subtitles subtitles,
  Lyrics? lyrics,
  Duration length, {
  double? recordingSeconds,
}) {
  if (lyrics == null || !lyrics.synced) return null;
  final match = SubtitleMatcher.compare(subtitles, lyrics.lines);
  final offset = match.offset;
  if (!match.confirms || offset == null) return null;
  // Less than this is not worth a cut.
  const worth = 3.0;
  const minimum = 5.0;
  final total = length.inMilliseconds / 1000;
  if (total <= minimum) return null;
  final start = offset >= worth ? offset : 0.0;
  if (total - start < minimum) return null;
  final songEnd = recordingSeconds == null || recordingSeconds <= 0
      ? null
      : offset + recordingSeconds;
  final end =
      songEnd != null && songEnd > start + minimum && total - songEnd >= worth
          ? songEnd
          : null;
  if (start == 0 && end == null) return null;
  return (
    start: Duration(milliseconds: (start * 1000).round()),
    end: end == null ? null : Duration(milliseconds: (end * 1000).round()),
  );
}

/// A range track that spans the whole width, as the player's does.
class _FullWidthRangeTrack extends RoundedRectRangeSliderTrackShape {
  const _FullWidthRangeTrack();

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

class _Time extends StatelessWidget {
  final String label;
  final Duration value;
  final bool end;

  const _Time({required this.label, required this.value, this.end = false});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment:
          end ? CrossAxisAlignment.end : CrossAxisAlignment.start,
      children: [
        Text(label, style: AppTypography.caption),
        const SizedBox(height: 2),
        Text(
          formatDuration(value),
          style: AppTypography.headline.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}

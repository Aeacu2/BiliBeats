import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../models/lyrics.dart';
import '../models/subtitles.dart';

/// How a video's subtitles line up with a song's lyrics.
///
/// Subtitles are what is heard in the video (Bilibili's speech recognition,
/// or the uploader's own captions); lyrics are what the song says. When
/// enough of one is found in the other, the video sings that song — whoever
/// sings it: a cover has the same words. And the times the two give the same
/// line say how far the lyrics are off against this recording.
///
/// The evidence only ever points one way. Recognition mishears singing,
/// fails on other languages and on heavy mixes, and many videos have no
/// subtitles at all, so a poor match says nothing against a song.
@immutable
class SubtitleMatch {
  /// Subtitle lines found in the lyrics.
  final int matched;

  /// Subtitle lines long enough to compare.
  final int considered;

  /// Share of the song's (distinct) lines heard in the subtitles.
  final double coverage;

  /// Seconds to add to the lyrics' times to meet the video's, when enough
  /// lines agree on one shift; null otherwise (or for untimed lyrics).
  final double? offset;

  /// When, in the video, the first line of the song is heard.
  final double? firstSung;

  const SubtitleMatch({
    required this.matched,
    required this.considered,
    required this.coverage,
    this.offset,
    this.firstSung,
  });

  static const SubtitleMatch none =
      SubtitleMatch(matched: 0, considered: 0, coverage: 0);

  /// Share of what was said or sung that is the song.
  double get precision => considered == 0 ? 0 : matched / considered;

  /// Thresholds, set conservatively until measured on the hold-out
  /// (tool/song_model/subtitles.py): a few lines of a chorus that every
  /// other song shares must not be enough.
  static const int minMatched = 6;
  static const double minPrecision = 0.5;
  static const double minCoverage = 0.3;

  /// The video sings this song.
  bool get confirms =>
      matched >= minMatched &&
      precision >= minPrecision &&
      coverage >= minCoverage;
}

class SubtitleMatcher {
  SubtitleMatcher._();

  static final RegExp _notWord = RegExp(r'[^\p{L}\p{N}]', unicode: true);

  static String normalize(String text) =>
      text.toLowerCase().replaceAll(_notWord, '');

  static Set<String> _grams(String norm) => {
        for (var i = 0; i + 1 < norm.length; i++) norm.substring(i, i + 2),
      };

  /// One line heard as another: most of the shorter one's character pairs
  /// are in the longer. Recognition splits and joins lines differently from
  /// the lyrics, so containment, not equality.
  static bool _same(Set<String> a, Set<String> b) {
    final small = a.length <= b.length ? a : b;
    if (small.length < 2) return false;
    final large = identical(small, a) ? b : a;
    final needed = math.max(2, (small.length * 3 + 4) ~/ 5);
    var shared = 0;
    for (final gram in small) {
      if (!large.contains(gram)) continue;
      shared++;
      if (shared == needed) return true;
    }
    return false;
  }

  static SubtitleMatch compare(Subtitles subtitles, List<LyricLine> lyrics,
      {bool timed = true}) {
    final lyricGrams = <({double time, String text, Set<String> grams})>[];
    for (final line in lyrics) {
      final text = normalize(line.text);
      final grams = _grams(text);
      if (grams.length >= 2) {
        lyricGrams.add((time: line.time, text: text, grams: grams));
      }
    }
    if (lyricGrams.isEmpty) return SubtitleMatch.none;
    final distinctLyrics = {for (final line in lyricGrams) line.text};

    var considered = 0;
    final heard = <String>{};
    // Per subtitle line: its start, and every shift a matching lyric line
    // (a chorus matches each time it comes) would imply.
    final candidates = <({double from, List<double> shifts})>[];
    for (final line in subtitles.lines) {
      final grams = _grams(normalize(line.text));
      if (grams.length < 2) continue;
      considered++;
      final shifts = <double>[];
      for (final l in lyricGrams) {
        if (_same(grams, l.grams)) {
          heard.add(l.text);
          shifts.add(line.from - l.time);
        }
      }
      if (shifts.isNotEmpty) candidates.add((from: line.from, shifts: shifts));
    }

    final matched = candidates.length;
    final coverage = heard.length / distinctLyrics.length;
    final offset = timed ? _commonShift(candidates) : null;
    return SubtitleMatch(
      matched: matched,
      considered: considered,
      coverage: coverage,
      offset: offset,
      firstSung: candidates.isEmpty ? null : candidates.first.from,
    );
  }

  /// The shift most matched lines agree on (within a second), as their
  /// median; null when too few do for it to be more than chance.
  static double? _commonShift(
      List<({double from, List<double> shifts})> candidates) {
    if (candidates.length < SubtitleMatch.minMatched) return null;
    const window = 1.0;

    // Overlapping shifts from the same subtitle count once. Move a window
    // over the sorted shifts so each occurrence enters and leaves it once.
    final points = <({double shift, int line, int order})>[];
    for (var i = 0; i < candidates.length; i++) {
      for (final shift in candidates[i].shifts) {
        if (shift.isFinite) {
          points.add((shift: shift, line: i, order: points.length));
        }
      }
    }
    points.sort((a, b) => a.shift.compareTo(b.shift));
    final counts = List<int>.filled(candidates.length, 0);
    var left = 0;
    var right = 0;
    var supported = 0;

    double? best;
    var bestSupport = 0;
    var bestCoversEnds = false;
    var bestOrder = points.length;
    for (final point in points) {
      final shift = point.shift;
      while (right < points.length && points[right].shift - shift <= window) {
        final line = points[right].line;
        if (counts[line] == 0) supported++;
        counts[line]++;
        right++;
      }
      while (shift - points[left].shift > window) {
        final line = points[left].line;
        counts[line]--;
        if (counts[line] == 0) supported--;
        left++;
      }
      final ends = counts.first > 0 && counts.last > 0;
      // Preserve the original order of subtitle lines and lyric matches when
      // two offsets get equal support and cover the same ends.
      final winsTie = ends == bestCoversEnds ? point.order < bestOrder : ends;
      if (supported > bestSupport || (supported == bestSupport && winsTie)) {
        best = shift;
        bestSupport = supported;
        bestCoversEnds = ends;
        bestOrder = point.order;
      }
    }
    if (best == null ||
        bestSupport < SubtitleMatch.minMatched ||
        bestSupport / candidates.length < 0.75 ||
        !bestCoversEnds) {
      return null;
    }
    final agreeing = <double>[
      for (final c in candidates)
        c.shifts
            .reduce((a, b) => (a - best!).abs() <= (b - best).abs() ? a : b),
    ].where((x) => (x - best!).abs() <= window).toList()
      ..sort();
    return agreeing[agreeing.length ~/ 2];
  }

  /// The subtitle lines that are lines of [lyrics], in order.
  static List<SubtitleLine> linesOf(
      Subtitles subtitles, List<LyricLine> lyrics) {
    final lyricGrams = [
      for (final l in lyrics)
        if (_grams(normalize(l.text)) case final g when g.length >= 2) g,
    ];
    return [
      for (final line in subtitles.lines)
        if (_grams(normalize(line.text)) case final g
            when g.length >= 2 && lyricGrams.any((l) => _same(g, l)))
          line,
    ];
  }

  /// Whether subtitles read like a song rather than talk, with no lyrics to
  /// compare them to: the uploader's own captions on a music video usually
  /// are the lyrics; machine captions are believed only when lines come
  /// back (a chorus).
  static bool looksSung(Subtitles subtitles) {
    final lines = [
      for (final l in subtitles.lines)
        if (normalize(l.text) case final text when text.length >= 3) text,
    ];
    if (lines.length < 8 || lines.toSet().length < 6) return false;
    // Talk runs in long sentences; a song in short lines.
    final average = lines.fold<int>(0, (n, l) => n + l.length) / lines.length;
    if (average > 16) return false;
    // Human captions can be speech too: short lines alone do not establish
    // singing. Require the repeated phrases of a song for either source.
    final grams = [for (final l in lines) _grams(l)];
    var repeated = 0;
    for (var i = 0; i < grams.length; i++) {
      for (var j = 0; j < grams.length; j++) {
        if (i != j && _same(grams[i], grams[j])) {
          repeated++;
          if (repeated / lines.length >= 0.2) return true;
          break;
        }
      }
    }
    return false;
  }

  /// Subtitles shown as lyrics: timed against this very video, so with no
  /// shift to make.
  static List<LyricLine> asLyrics(Subtitles subtitles) {
    final indexed = [
      for (var i = 0; i < subtitles.lines.length; i++)
        if (subtitles.lines[i].text.trim().isNotEmpty)
          (
            i,
            LyricLine(
              time: math.max(0.0, subtitles.lines[i].from),
              text: subtitles.lines[i].text.trim(),
            ),
          ),
    ];
    indexed.sort((a, b) {
      final byTime = a.$2.time.compareTo(b.$2.time);
      return byTime != 0 ? byTime : a.$1.compareTo(b.$1);
    });
    return [for (final item in indexed) item.$2];
  }
}

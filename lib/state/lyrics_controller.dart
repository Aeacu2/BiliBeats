import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/lyrics.dart';
import '../models/subtitles.dart';
import '../models/track.dart';
import '../services/audio_player_handler.dart';
import '../services/bilibili_sdk.dart';
import '../services/bili_account.dart';
import '../services/lyrics_engine.dart';
import '../services/lyrics_store.dart';
import '../services/subtitle_match.dart';
import '../services/accompaniment.dart';

enum LyricsStatus { loading, ready, empty }

/// What the lyrics view should show for the playing song.
@immutable
class LyricsState {
  final LyricsStatus status;
  final Lyrics lyrics;

  const LyricsState(this.status, [this.lyrics = Lyrics.none]);

  static const loading = LyricsState(LyricsStatus.loading);
  static const empty = LyricsState(LyricsStatus.empty);
}

/// Lyrics for whatever the player is actually playing.
///
/// Follows [BiliBeatsAudioHandler.nowPlaying]; every track change invalidates
/// earlier work (including A→B→A). Everything the listener does to lyrics —
/// choosing, pasting, calibrating — goes through here with the track it is
/// meant for, so it is saved for that song even if playback has moved on,
/// and shown only when that song is the one playing.
class LyricsController {
  LyricsController(
    this._handler, {
    Future<Subtitles?> Function(String bvid, {int cid})? subtitles,
  }) : _subtitles = subtitles ?? BilibiliSdk.fetchSubtitles {
    _account = BiliAccountStore.current.value;
    BiliAccountStore.changes.addListener(_accountChanged);
    _handler.nowPlaying.addListener(_onTrackChanged);
    _onTrackChanged();
  }

  final BiliBeatsAudioHandler _handler;
  BiliAccount? _account;

  void _accountChanged() {
    if (_disposed) return;
    final account = BiliAccountStore.current.value;
    if (identical(account, _account)) return;
    _account = account;
    _misses.clear();
    final track = _handler.currentTrack;
    final generation = ++_generation;
    if (track == null || state.value.lyrics.pinned) return;
    if (account == null && state.value.status != LyricsStatus.loading) return;
    unawaited(_load(track, generation));
  }

  /// The playing video's subtitles (when logged in to Bilibili): lyrics of
  /// last resort, and the clock automatic lyrics are set against.
  final Future<Subtitles?> Function(String bvid, {int cid}) _subtitles;

  final ValueNotifier<LyricsState> state = ValueNotifier(LyricsState.empty);

  int _generation = 0;
  bool _disposed = false;
  String? _trackId;
  String? _nameKey;

  /// Songs the databases had nothing for, this session: no network request
  /// on every replay.
  final Map<String, String> _misses = {};
  final Set<String> _rematches = {};

  void refreshPinnedLyrics() {
    if (_disposed) return;
    final track = _handler.currentTrack;
    if (track == null || LyricsStore.peek(track.id)?.pinned != true) return;
    unawaited(_load(track, ++_generation));
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _rematches.clear();
    BiliAccountStore.changes.removeListener(_accountChanged);
    ++_generation;
    _handler.nowPlaying.removeListener(_onTrackChanged);
    state.dispose();
  }

  bool _isCurrent(String trackId) => _handler.currentTrack?.id == trackId;

  static String _nameKeyOf(Track track) => '${track.title}\n${track.uploader}';

  /// The song named by the listener (edited title), if they named it.
  /// A backing track (credited to 伴奏) follows its song's lyrics: the
  /// singer is then read from the video's title, as for an unnamed one.
  static ({String? song, String? artist}) _namedBy(Track track) => track.isNamed
      ? (
          song: track.title,
          artist: Accompaniment.isCredit(track.uploader)
              ? Accompaniment.singerIn(track)
              : track.uploader,
        )
      : (song: track.partTitle, artist: null);

  /// [track]'s video title as the title parser should read it: a backing
  /// track's 【伴奏】 is not its singer.
  static String _readable(Track track) => Accompaniment.isVideo(track)
      ? Accompaniment.readable(track.rawTitle)
      : track.rawTitle;

  /// The search a person would type for [track].
  static String defaultQuery(Track track) {
    if (track.isNamed && !Accompaniment.isCredit(track.uploader)) {
      return '${track.uploader} ${track.title}'.trim();
    }
    if (track.isNamed) {
      return '${Accompaniment.singerIn(track) ?? ''} ${track.title}'.trim();
    }
    final parsed = LyricsEngine.cleanTitle(_readable(track));
    // A part of a multi-part video is the song its own name says.
    final song = track.partTitle ?? parsed['songTitle'] ?? '';
    return '${parsed['artist'] ?? ''} $song'.trim();
  }

  // ---------------------------------------------------------------------------
  // Deliberate changes
  // ---------------------------------------------------------------------------

  /// Uses [lyrics] for [track] from now on. Shown at once; the returned
  /// future fails if it could not be written to disk.
  Future<void> choose(Track track, Lyrics lyrics) {
    final save = LyricsStore.pin(track.id, lyrics);
    _misses.remove(track.id);
    if (!_disposed && _isCurrent(track.id)) {
      ++_generation; // an automatic lookup in flight must not land on top
      state.value = LyricsState(
        lyrics.isEmpty ? LyricsStatus.empty : LyricsStatus.ready,
        lyrics.copyWith(pinned: true),
      );
    }
    return save;
  }

  /// Shifts [track]'s lyrics by [offset] seconds (absolute, not cumulative).
  Future<void> setOffset(Track track, double offset) {
    final current = LyricsStore.peek(track.id) ??
        (!_disposed && _isCurrent(track.id) ? state.value.lyrics : null);
    if (current == null || current.isEmpty) return Future.value();
    return choose(track, current.copyWith(offset: offset));
  }

  /// Searches again while keeping the saved lyrics until a replacement lands.
  Future<void> rematch(Track track) async {
    final id = track.id;
    if (!_rematches.add(id)) return;
    final revision = LyricsStore.revisionOf(id);
    final account = _account;
    bool isCurrent() => _rematches.contains(id) && identical(_account, account);
    try {
      final result = await _fetch(track);
      if (result.lyrics.isEmpty || !isCurrent()) return;
      final aligned = await _alignToVideo(track, result.lyrics);
      final lyrics = aligned ?? result.lyrics;
      final saved = await LyricsStore.replaceAfterRematch(
        id,
        lyrics,
        expectedRevision: revision,
        isCurrent: isCurrent,
      );
      if (saved && isCurrent()) {
        _misses.remove(id);
        if (_isCurrent(id)) {
          ++_generation;
          state.value = LyricsState(LyricsStatus.ready, lyrics);
        }
      }
    } catch (_) {
      if (_rematches.contains(id) &&
          _isCurrent(id) &&
          state.value.status == LyricsStatus.loading) {
        unawaited(_load(track, ++_generation));
      }
      rethrow;
    } finally {
      _rematches.remove(id);
    }
  }

  // ---------------------------------------------------------------------------
  // Following the player
  // ---------------------------------------------------------------------------

  void _onTrackChanged() {
    if (_disposed) return;
    final track = _handler.currentTrack;

    if (track == null) {
      ++_generation;
      _trackId = null;
      _nameKey = null;
      state.value = LyricsState.empty;
      return;
    }

    final nameKey = _nameKeyOf(track);
    if (track.id == _trackId) {
      // Same song, edited metadata. A better name deserves a fresh lookup —
      // unless the listener already settled the lyrics themselves.
      if (nameKey == _nameKey || state.value.lyrics.pinned) return;
      _misses.remove(track.id);
      _trackId = track.id;
      _nameKey = nameKey;
      final generation = ++_generation;
      state.value = LyricsState.loading;
      // Lyrics found under the old name say nothing about the new one.
      unawaited(_load(track, generation, renamed: true));
      return;
    }

    _trackId = track.id;
    _nameKey = nameKey;
    final generation = ++_generation;
    // Never leave the previous song's lyrics visible while loading.
    final known = LyricsStore.peek(track.id);
    state.value = known != null && known.pinned
        ? LyricsState(LyricsStatus.ready, known)
        : LyricsState.loading;
    unawaited(_load(track, generation));
  }

  bool _matches(Lyrics stored, Track track) {
    final storedTitle = stored.title ?? '';
    if (storedTitle.isEmpty) return false;
    // Judged the way the lookup accepted it (subtitle stripped: "问 (Live)"
    // is 问), and against the song's name once it has one.
    if (track.isNamed) {
      return LyricsEngine.matchesSongQuery(storedTitle, track.title);
    }
    final parsed = track.partTitle ??
        LyricsEngine.cleanTitle(_readable(track))['songTitle'] ??
        '';
    return LyricsEngine.matchesSongQuery(storedTitle, parsed) ||
        LyricsEngine.matchesSongQuery(storedTitle, track.title);
  }

  /// What the video's subtitles say, as lyrics, when they read like a
  /// song: timed against this very video. Null when there are none.
  Future<Lyrics?> _fromSubtitles(Track track) async {
    final subtitles = await _subtitles(track.bvid, cid: track.cid);
    if (subtitles == null || !SubtitleMatcher.looksSung(subtitles)) return null;
    return Lyrics(
      source: 'bilibili',
      title: track.isNamed
          ? track.title
          : track.partTitle ??
              LyricsEngine.cleanTitle(_readable(track))['songTitle'] ??
              track.title,
      artist: 'B站字幕',
      lines: SubtitleMatcher.asLyrics(subtitles),
    );
  }

  /// Library lyrics are timed for the record; the video may run ahead of
  /// it or behind (an intro, a live take). Where the video's subtitles
  /// hear enough of the lyrics at one steady shift, the lyrics are moved
  /// by it — as the automatic answer, which a calibration still overrides.
  /// The song is already named here, so the shift alone is asked for (six
  /// or more lines agreeing on it), not that the subtitles be mostly the
  /// song: a live take's talk and applause would otherwise rule it out.
  Future<void> _setAgainstVideo(
      Track track, Lyrics lyrics, int revision, bool Function() owns) async {
    final shifted = await _alignToVideo(track, lyrics);
    if (shifted == null || !owns()) return;
    final stands = await LyricsStore.putAutomatic(track.id, shifted,
        expectedRevision: revision);
    if (stands && owns()) {
      state.value = LyricsState(LyricsStatus.ready, shifted);
    }
  }

  Future<Lyrics?> _alignToVideo(Track track, Lyrics lyrics) async {
    if (!lyrics.synced || lyrics.source == 'bilibili') return null;
    final subtitles = await _subtitles(track.bvid, cid: track.cid);
    if (subtitles == null || subtitles.isEmpty) return null;
    final match = SubtitleMatcher.compare(subtitles, lyrics.lines);
    final offset = match.offset;
    if (offset == null) return null;
    final rounded = (offset * 100).round() / 100;
    return (rounded - lyrics.offset).abs() < 0.3
        ? null
        : lyrics.copyWith(offset: rounded);
  }

  Future<({Lyrics lyrics, bool answered})> _fetch(Track track) async {
    final named = _namedBy(track);
    final failuresBefore = LyricsEngine.httpFailures;
    var lyrics = await LyricsEngine.autoFetchLyrics(
      _readable(track),
      song: named.song,
      artist: named.artist,
      durationSeconds: track.duration,
    );
    // A lookup made offline is retried the next time the song plays.
    final answered = LyricsEngine.httpFailures == failuresBefore;
    if (lyrics.isEmpty && answered) {
      lyrics = await _fromSubtitles(track) ?? lyrics;
    }
    return (lyrics: lyrics, answered: answered);
  }

  Future<void> _load(Track track, int generation,
      {bool renamed = false}) async {
    final revision = LyricsStore.revisionOf(track.id);
    bool owns() =>
        !_disposed &&
        generation == _generation &&
        _isCurrent(track.id) &&
        LyricsStore.revisionOf(track.id) == revision;

    void publish(Lyrics lyrics) {
      if (_disposed) return;
      state.value = lyrics.isEmpty
          ? LyricsState.empty
          : LyricsState(LyricsStatus.ready, lyrics);
    }

    try {
      final stored = await LyricsStore.get(track.id);
      if (!owns()) return;
      if (stored != null &&
          stored.isNotEmpty &&
          (stored.pinned || (!renamed && _matches(stored, track)))) {
        publish(stored);
        // Lyrics found before logging in (or before the video had
        // subtitles) are set against the video on a later play too.
        if (!stored.pinned) {
          await _setAgainstVideo(track, stored, revision, owns);
        }
        return;
      }
      if (_misses[track.id] == _nameKeyOf(track)) {
        publish(Lyrics.none);
        return;
      }

      final (lyrics: fresh, answered: asked) = await _fetch(track);
      if (!owns()) return;
      if (fresh.isEmpty && asked) _misses[track.id] = _nameKeyOf(track);
      if (fresh.isEmpty && !asked) {
        // Could not ask: what is stored stays, and shows if it fits.
        publish(
            stored != null && _matches(stored, track) ? stored : Lyrics.none);
        return;
      }

      final stands = await LyricsStore.putAutomatic(
        track.id,
        fresh,
        expectedRevision: revision,
      );
      if (!stands || !owns()) return;
      publish(fresh);
      await _setAgainstVideo(track, fresh, revision, owns);
    } catch (error, stack) {
      debugPrint('Lyrics load failed for ${track.id}: $error\n$stack');
      if (owns()) publish(Lyrics.none);
    }
  }
}

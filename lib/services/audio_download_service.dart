import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/track.dart';
import 'bili_http.dart';
import 'bilibili_sdk.dart';
import 'database_service.dart';
import 'store_files.dart';

/// Immutable snapshot of a single track download's progress.
class DownloadProgress {
  final String trackId;
  final int receivedBytes;
  final int? totalBytes;
  final bool done;
  final String? error;

  /// The last attempt failed and another follows shortly.
  final bool retrying;

  const DownloadProgress(
    this.trackId,
    this.receivedBytes,
    this.totalBytes,
    this.done,
    this.error, {
    this.retrying = false,
  });

  double get fraction {
    final total = totalBytes;
    if (total == null || total <= 0) return 0.0;
    return (receivedBytes / total).clamp(0.0, 1.0);
  }
}

/// Downloads Bilibili audio to disk so playback is always served from a local
/// file. The native player (ExoPlayer / AVPlayer) reads straight from disk with
/// zero extra hops, no Dart-isolate byte forwarding, and no cleartext/ATS
/// issues on iOS.
///
/// Files are keyed by the full track id (`bvid_cid`), which uniquely identifies
/// a single playable part. Keying by `bvid` alone would collide across the
/// parts (P1/P2/…) of a multi-part video and play the wrong audio.
/// A download the listener called off.
class DownloadCancelled implements Exception {
  const DownloadCancelled();

  @override
  String toString() => '下载已取消';
}

/// Bilibili refuses this video's audio outright (deleted, hidden, members
/// only…): trying again will not help.
class VideoUnavailable implements Exception {
  final String reason;

  const VideoUnavailable(this.reason);

  @override
  String toString() => '无法下载：$reason';
}

class AudioDownloadService {
  AudioDownloadService._();

  static final HttpClient _client = biliHttpClient(
    connectionTimeout: const Duration(seconds: 15),
    idleTimeout: const Duration(seconds: 60),
  );

  static String? _dirPath;

  /// Ids whose transfer in flight is to stop at its next chunk.
  static final Set<String> _cancelled = {};

  /// Stops [track]'s download if one is running; what it had fetched is
  /// thrown away.
  static void cancel(Track track) {
    final id = track.id.isNotEmpty ? track.id : track.bvid;
    if (id.isNotEmpty && _inFlight.containsKey(id)) _cancelled.add(id);
  }

  /// Deduplicates concurrent downloads of the same track.
  static final Map<String, _InFlightDownload> _inFlight = {};
  static final Map<String, Future<void>> _deleting = {};

  static final StreamController<DownloadProgress> _progressController =
      StreamController<DownloadProgress>.broadcast();

  /// Broadcast stream of download progress events (throttled per chunk batch).
  static Stream<DownloadProgress> get progressStream =>
      _progressController.stream;

  static Future<String> _dir() async {
    final cached = _dirPath;
    if (cached != null) return cached;
    final docs = await getApplicationDocumentsDirectory();
    final path = '${docs.path}/bilibeat_audio';
    final dir = Directory(path);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _dirPath = path;
    return path;
  }

  /// Stable per-part key. Falls back to bvid only for the (rare) track built
  /// without a usable id.
  static String _key(Track track) {
    final key = track.id.isNotEmpty ? track.id : track.bvid;
    if (key.isEmpty) throw StateError('Track has empty id and bvid: $track');
    if (!isSafeKey(key)) throw StateError('Track id is not a file name: $key');
    return key;
  }

  static final RegExp _safeKey = RegExp(r'^[A-Za-z0-9_-]{1,80}$');

  /// Ids come from Bilibili's answers and end up in file names. A real one
  /// is letters, digits and `_`; anything else (a path separator, `..`)
  /// names no download and is never turned into a path.
  static bool isSafeKey(String key) => _safeKey.hasMatch(key);

  static String _requireSafeKey(String id) {
    if (!isSafeKey(id)) {
      throw ArgumentError.value(id, 'id', 'Track id is not a safe file name');
    }
    return id;
  }

  static String _audioPath(String dir, String key) => '$dir/audio_$key.m4a';

  /// Where [id]'s audio lives once downloaded. Does not check existence —
  /// callers pair it with [isDownloadedById] or the downloaded library.
  static Future<String> audioPathForId(String id) async {
    _requireSafeKey(id);
    return _audioPath(await _dir(), id);
  }

  /// Where downloaded audio lives.
  static Future<String> audioFolder() => _dir();

  /// [audioPathForId] in the [audioFolder] already looked up.
  static String audioPathIn(String dir, String id) =>
      _audioPath(dir, _requireSafeKey(id));
  static String _readyPath(String dir, String key) => '$dir/audio_$key.ready';
  static String _metaPath(String dir, String key) => '$dir/audio_$key.json';
  static String _qualityPath(String dir, String key) =>
      '$dir/audio_$key.quality.json';
  static String _pendingQualityPath(String dir, String key) =>
      '${_qualityPath(dir, key)}.pending';

  /// Saved quality information for a downloaded track, or null if unrecorded.
  static Future<Map<String, dynamic>?> qualityInfo(String id) async {
    if (!isSafeKey(id)) return null;
    try {
      final dir = await _dir();
      final pending = await _committedQuality(dir, id);
      String? text;
      if (pending != null) {
        try {
          text = await pending.readAsString();
        } on FileSystemException {
          // Finalization may have renamed the pending record already.
        }
      }
      text ??= await File(_qualityPath(dir, id)).readAsString();
      final map = jsonDecode(text);
      return map is Map<String, dynamic> && map.isNotEmpty ? map : null;
    } catch (_) {
      return null;
    }
  }

  /// The audio rename commits the new quality record. Until then the same
  /// part file is present, so the original quality record remains current.
  static Future<File?> _committedQuality(String dir, String id) async {
    final path = _audioPath(dir, id);
    final pending = File(_pendingQualityPath(dir, id));
    if (!await pending.exists() || await File('$path.part').exists()) {
      return null;
    }
    return await File(path).exists() ? pending : null;
  }

  static Future<void> _settleQuality(String dir, String id) async {
    final pending = File(_pendingQualityPath(dir, id));
    if (!await pending.exists()) return;
    if (await _committedQuality(dir, id) == null) {
      await pending.delete();
    } else {
      await pending.rename(_qualityPath(dir, id));
    }
  }

  static final Map<String, Future<void>> _metaWriteLocks = {};
  static int _tmpSeq = 0;

  static Future<void> _atomicWriteString(String path, String content) async {
    final prev = _metaWriteLocks[path];
    final completer = Completer<void>();
    _metaWriteLocks[path] = completer.future;
    try {
      if (prev != null) {
        try {
          await prev;
        } catch (_) {}
      }
      await _writeStringOnce(path, content);
    } finally {
      if (identical(_metaWriteLocks[path], completer.future)) {
        _metaWriteLocks.remove(path);
      }
      completer.complete();
    }
  }

  static Future<void> _writeStringOnce(String path, String content) async {
    final tmp =
        File('$path.${DateTime.now().microsecondsSinceEpoch}.${_tmpSeq++}.tmp');
    File? backup;
    try {
      await tmp.writeAsString(content, flush: true);
      final target = File(path);
      // Only Windows needs the target moved aside before a rename; keep a .bak
      // and restore it on failure rather than deleting first.
      if (Platform.isWindows && await target.exists()) {
        final bak = File('$path.bak');
        if (await bak.exists()) await bak.delete();
        await target.rename(bak.path);
        backup = bak;
      }
      await tmp.rename(path);
      if (backup != null) {
        try {
          if (await backup.exists()) await backup.delete();
        } catch (_) {}
        backup = null;
      }
    } catch (_) {
      if (backup != null && await backup.exists()) {
        try {
          final target = File(path);
          if (!await target.exists()) await backup.rename(path);
        } catch (_) {}
      }
      rethrow;
    } finally {
      await StoreFiles.deleteQuietly(tmp);
    }
  }

  /// Saves track metadata JSON next to the audio file (used for rediscovery).
  ///
  /// Playback calls this on every start, with whatever `Track` object the
  /// caller happens to be holding — which may predate an edit the user made in
  /// 编辑信息. Writing that unconditionally silently reverted the edit on
  /// disk, so by default this only *creates* the file. Deliberate edits pass
  /// [force] to overwrite.
  static Future<void> saveTrackMetadata(Track track,
      {bool force = false}) async {
    try {
      final dir = await _dir();
      final key = _key(track);
      final metaPath = _metaPath(dir, key);
      final metaFile = File(metaPath);
      if (!force && await metaFile.exists()) return;
      final encoded = jsonEncode(track.toMap());
      if (await metaFile.exists()) {
        try {
          if (await metaFile.readAsString() == encoded) return;
        } catch (_) {}
      }
      await _atomicWriteString(metaPath, encoded);
    } catch (e) {
      debugPrint('saveTrackMetadata error: $e');
    }
  }

  /// Keeps [copy] (a file already in the [audioFolder]) as [track]'s audio:
  /// a song imported from the phone, from then on held like a download.
  static Future<void> adopt(Track track, File copy) async {
    final dir = await _dir();
    final key = _key(track);
    final known = await DatabaseService.knownTrackCopy(key);
    final effective = known != null && known.isNamed ? known : track;
    await copy.rename(_audioPath(dir, key));
    await saveTrackMetadata(effective, force: true);
    await File(_readyPath(dir, key)).create(recursive: true);
    _downloadedMemo[key] = true;
  }

  /// Memoised answers for [isDownloadedById].
  ///
  /// Every row of every list asks this on build, and each answer costs three
  /// filesystem round-trips — a screenful of search results was ~90 stat calls
  /// for a set of files only this class ever creates or removes. It is
  /// therefore safe to remember: the map is updated wherever the on-disk state
  /// changes (a completed download, a delete), so it cannot go stale except by
  /// something outside the app deleting files under us.
  static final Map<String, bool> _downloadedMemo = {};

  /// Bounds for the memo: every search row ever queried would otherwise
  /// accumulate for the whole app lifetime.
  static const int _memoCap = 1024;

  /// True when a complete, verified audio file exists on disk for [track].
  static Future<bool> isDownloaded(Track track) =>
      isDownloadedById(_key(track));

  /// String-id variant of [isDownloaded] for callers that only hold an id.
  static Future<bool> isDownloadedById(String id) async {
    if (!isSafeKey(id)) return false;
    final memo = _downloadedMemo[id];
    if (memo != null) return memo;
    final result = await _statDownloaded(id);
    // A download or deletion may have updated the memo during the stat.
    final current = _downloadedMemo.putIfAbsent(id, () => result);
    if (_downloadedMemo.length > _memoCap) {
      _downloadedMemo.remove(_downloadedMemo.keys.first);
    }
    return current;
  }

  static Future<bool> _statDownloaded(String id) async {
    final dir = await _dir();
    final audio = File(_audioPath(dir, id));
    final ready = File(_readyPath(dir, id));
    if (!await ready.exists()) return false;
    if (!await audio.exists()) return false;
    return await audio.length() > 0;
  }

  /// Per-track on-disk audio sizes in one directory listing: track id to
  /// bytes of the verified `.m4a` file. Only files with a sibling `.ready`
  /// marker count, matching [isDownloaded] semantics; partials and orphans
  /// are excluded. Used by download management for per-track and aggregate
  /// storage display. File lengths are read in bounded batches.
  static Future<Map<String, int>> storageBreakdown() async {
    final result = <String, int>{};
    try {
      final dir = await _dir();
      // One listing answers every "is it ready"; a stat per song made the
      // management sheet slow to open on a large library.
      final names = <String>{};
      final audio = <String, File>{};
      await for (final entity in Directory(dir).list()) {
        if (entity is! File) continue;
        // URI segments always use `/`, unlike platform paths.
        final segments = entity.uri.pathSegments;
        if (segments.isEmpty) continue;
        final name = segments.last;
        names.add(name);
        if (!name.startsWith('audio_') || !name.endsWith('.m4a')) continue;
        final id = name.substring('audio_'.length, name.length - '.m4a'.length);
        if (id.isNotEmpty) audio[id] = entity;
      }
      Future<void> measure(String id, File file) async {
        try {
          final bytes = await file.length();
          if (bytes > 0) result[id] = bytes;
        } catch (_) {}
      }

      final batch = <Future<void>>[];
      for (final MapEntry(key: id, value: file) in audio.entries) {
        if (!names.contains('audio_$id.ready')) continue;
        batch.add(measure(id, file));
        if (batch.length == 16) {
          await Future.wait(batch);
          batch.clear();
        }
      }
      await Future.wait(batch);
    } catch (e) {
      debugPrint('storageBreakdown error: $e');
    }
    return result;
  }

  /// Removes a track's audio, ready-marker and metadata from disk.
  /// [afterDelete] updates the library while downloads for this id are blocked.
  /// Returns true when something was actually deleted.
  static Future<bool> delete(Track track,
      {Future<void> Function()? afterDelete}) async {
    String id;
    try {
      id = _key(track);
    } catch (_) {
      await afterDelete?.call();
      return false;
    }

    final previous = _deleting[id];
    final finished = Completer<void>();
    _deleting[id] = finished.future;
    try {
      if (previous != null) await previous;
      // The current writer may already be installing its files. Wait for
      // it to finish, then remove everything it may have written.
      while (true) {
        final pending = _inFlight[id];
        if (pending == null) break;
        cancel(track);
        try {
          await pending.future;
        } catch (_) {
          // A failed or cancelled transfer still needs its files removed.
        }
      }
      final deleted = await _deleteFiles(id);
      await afterDelete?.call();
      return deleted;
    } finally {
      if (identical(_deleting[id], finished.future)) _deleting.remove(id);
      finished.complete();
    }
  }

  static Future<bool> _deleteFiles(String id) async {
    final dir = await _dir();
    // Keep the ready marker and metadata intact if the audio itself cannot
    // be removed. The caller commits the library change only after this.
    final audio = File(_audioPath(dir, id));
    final hadAudio = await audio.exists();
    if (hadAudio) {
      try {
        await audio.delete();
      } on PathNotFoundException {
        // The file was removed outside the app after the existence check.
      }
    }
    _downloadedMemo[id] = false;

    var deleted = false;
    for (final path in [
      _readyPath(dir, id),
      _metaPath(dir, id),
      _qualityPath(dir, id),
      _pendingQualityPath(dir, id),
      '${_audioPath(dir, id)}.upgrade-backup',
      '${_audioPath(dir, id)}.part',
      _partNotePath(_audioPath(dir, id)),
    ]) {
      final file = File(path);
      try {
        if (await file.exists()) {
          await file.delete();
          deleted = true;
        }
      } catch (e) {
        debugPrint('delete download error: $e');
      }
    }
    return hadAudio || deleted;
  }

  /// Drops what a download that will not be resumed left behind.
  static Future<void> discardPartial(Track track) async {
    try {
      final dir = await _dir();
      final id = _key(track);
      if (_inFlight.containsKey(id) || _deleting.containsKey(id)) return;
      await _settleQuality(dir, id);
      final path = _audioPath(dir, id);
      await _discardPart(File('$path.part'), File(_partNotePath(path)));
    } catch (e) {
      debugPrint('discardPartial error: $e');
    }
  }

  /// Invalidate memo for an id whose file was externally removed or discovered missing.
  static void invalidateMemo(String id) {
    _downloadedMemo.remove(id);
  }

  static bool _canCoalesce(_InFlightDownload existing,
      {required bool force, required int? minimumQualityRank}) {
    final forceOk = !force || existing.force;
    final rankOk = minimumQualityRank == null ||
        (existing.minimumQualityRank != null &&
            existing.minimumQualityRank! >= minimumQualityRank);
    return forceOk && rankOk;
  }

  /// Ensures [track]'s audio is fully downloaded and returns the local path.
  ///
  /// Idempotent and concurrency-safe: a second call for the same track while a
  /// download is in flight awaits the same future unless it requests a forced
  /// redownload or higher [minimumQualityRank].
  /// If [force] is true, redownloads even if the file is already on disk.
  static Future<String> ensureDownloaded(Track track,
      {bool force = false, int? minimumQualityRank}) {
    final String id;
    try {
      id = _key(track);
    } catch (e) {
      debugPrint('ensureDownloaded invalid track: $e');
      return Future<String>.error(Exception('无效曲目id'));
    }
    if (_deleting.containsKey(id)) {
      return Future<String>.error(const DownloadCancelled());
    }
    final existing = _inFlight[id];
    if (existing != null) {
      if (_canCoalesce(existing,
          force: force, minimumQualityRank: minimumQualityRank)) {
        return existing.future;
      }
      return _waitAndEnsureDownloaded(track, id,
          force: force, minimumQualityRank: minimumQualityRank);
    }
    return _startEnsureDownloaded(track, id,
        force: force, minimumQualityRank: minimumQualityRank);
  }

  /// Installs verified backup audio through the same per-track writer used
  /// for downloads. A concurrent download can finish first and keep its copy.
  static Future<void> restoreArchivedAudio(Track track, File source) async {
    final id = _key(track);
    while (true) {
      if (_deleting.containsKey(id)) throw const DownloadCancelled();
      final existing = _inFlight[id];
      if (existing == null) {
        await _startEnsureDownloaded(track, id,
            force: false, minimumQualityRank: null, archivedAudio: source);
        return;
      }
      try {
        await existing.future;
      } catch (_) {}
    }
  }

  static Future<String> _waitAndEnsureDownloaded(Track track, String id,
      {required bool force, required int? minimumQualityRank}) async {
    while (true) {
      if (_deleting.containsKey(id)) throw const DownloadCancelled();
      final existing = _inFlight[id];
      if (existing == null) {
        return _startEnsureDownloaded(track, id,
            force: force, minimumQualityRank: minimumQualityRank);
      }
      if (_canCoalesce(existing,
          force: force, minimumQualityRank: minimumQualityRank)) {
        return existing.future;
      }
      try {
        await existing.future;
      } catch (_) {}
    }
  }

  static Future<String> _startEnsureDownloaded(Track track, String id,
      {required bool force,
      required int? minimumQualityRank,
      File? archivedAudio}) {
    // Claim synchronously before any await to prevent parallel .part writes.
    final completer = Completer<String>();
    final entry = _InFlightDownload(
      future: completer.future,
      force: force,
      minimumQualityRank: minimumQualityRank,
    );
    _inFlight[id] = entry;
    () async {
      try {
        final dir = await _dir();
        final path = _audioPath(dir, id);
        final hasDownload = archivedAudio != null
            ? await _statDownloaded(id)
            : !force && await isDownloadedById(id);
        if (archivedAudio != null) {
          if (!hasDownload) {
            final bytes = await archivedAudio.length();
            await _atomicWriteString(
                _metaPath(dir, id), jsonEncode(track.toMap()));
            if (_cancelled.contains(id)) throw const DownloadCancelled();
            await _installArchivedFile(archivedAudio, path);
            await File(_readyPath(dir, id)).create();
            _emit(DownloadProgress(id, bytes, bytes, true, null));
          }
          _downloadedMemo[id] = true;
          completer.complete(path);
          return;
        }
        await saveTrackMetadata(track);
        if (hasDownload && !_cancelled.contains(id)) {
          completer.complete(path);
          return;
        }
        await _settleQuality(dir, id);
        if (force) {
          await _discardPart(File('$path.part'), File(_partNotePath(path)));
        }
        final String result;
        try {
          result = await _downloadPatiently(track, id, dir, path,
              force: force, minimumQualityRank: minimumQualityRank);
        } on DownloadCancelled {
          await _discardPart(File('$path.part'), File(_partNotePath(path)));
          rethrow;
        }
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
        // The dedup future may have no listener yet (or anymore): without
        // this, a failed download reports an unhandled async error even
        // though every path through here rethrows into a guarded caller.
        // Existing listeners still receive the error normally.
        completer.future.ignore();
      } finally {
        if (identical(_inFlight[id], entry)) {
          _inFlight.remove(id);
        }
        _cancelled.remove(id);
      }
    }();
    return completer.future;
  }

  static Future<void> _installArchivedFile(File source, String path) async {
    try {
      await source.rename(path);
    } on FileSystemException {
      // The app's cache and library can be on different volumes.
      final staged = File('$path.restore.part');
      try {
        await source.copy(staged.path);
        await staged.rename(path);
      } finally {
        await StoreFiles.deleteQuietly(staged);
      }
    }
  }

  /// How long to wait before each further attempt at a download that
  /// failed — about three minutes in all. Connections from a phone drop,
  /// Bilibili's CDN refuses now and then and its links expire: most
  /// failures are gone a few seconds later. Each attempt asks for a fresh
  /// link and resumes what is already on disk ([_transfer]).
  @visibleForTesting
  static List<Duration> retryDelays = const [
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 30),
    Duration(seconds: 30),
    Duration(seconds: 30),
    Duration(seconds: 30),
  ];

  /// [_download], tried again after [retryDelays] until it works or the
  /// failure is one that waiting does not cure.
  static Future<String> _downloadPatiently(
      Track track, String id, String dir, String path,
      {bool force = false, int? minimumQualityRank}) async {
    for (var attempt = 0;; attempt++) {
      if (_cancelled.contains(id)) throw const DownloadCancelled();
      try {
        return await _download(track, id, dir, path,
            force: force, minimumQualityRank: minimumQualityRank);
      } catch (e) {
        if (e is DownloadCancelled || _cancelled.contains(id)) {
          await _discardPart(File('$path.part'), File(_partNotePath(path)));
          throw const DownloadCancelled();
        }
        if (attempt >= retryDelays.length || !_worthRetrying(e)) rethrow;
        debugPrint('Download of $id failed ($e); '
            'retrying in ${retryDelays[attempt].inSeconds}s');
        _emit(DownloadProgress(id, 0, null, false, null, retrying: true));
        try {
          await _pause(retryDelays[attempt], id);
        } on DownloadCancelled {
          await _discardPart(File('$path.part'), File(_partNotePath(path)));
          _emit(DownloadProgress(
              id, 0, null, false, '${const DownloadCancelled()}'));
          rethrow;
        }
      }
    }
  }

  /// Called off, a video Bilibili will not serve, or a disk that refused
  /// the write: none gets better by waiting.
  static bool _worthRetrying(Object e) =>
      e is! DownloadCancelled &&
      e is! VideoUnavailable &&
      e is! FileSystemException &&
      e is! Error;

  /// Waits [delay], cut short (with [DownloadCancelled]) if the listener
  /// calls the download off meanwhile.
  static Future<void> _pause(Duration delay, String id) async {
    final until = DateTime.now().add(delay);
    while (DateTime.now().isBefore(until)) {
      if (_cancelled.contains(id)) throw const DownloadCancelled();
      final left = until.difference(DateTime.now());
      await Future<void>.delayed(left < const Duration(milliseconds: 250)
          ? left
          : const Duration(milliseconds: 250));
    }
    if (_cancelled.contains(id)) throw const DownloadCancelled();
  }

  static Future<String> _download(
      Track track, String id, String dir, String path,
      {bool force = false, int? minimumQualityRank}) async {
    if (track.isLocal) {
      const reason = '本地文件已删除';
      _emit(DownloadProgress(id, 0, null, false, reason));
      throw const VideoUnavailable(reason);
    }
    var url = track.audioUrl;
    var isPart = false;
    Map<String, String>? streamInfo;
    if (url == null || url.isEmpty || force || minimumQualityRank != null) {
      final info = await BilibiliSdk.fetchAudioStream(track.bvid, track.cid);
      final refusal = info?['unavailable'];
      if (refusal != null) {
        _emit(DownloadProgress(id, 0, null, false, refusal));
        throw VideoUnavailable(refusal);
      }
      url = info?['url'];
      streamInfo = info;
      if (info != null &&
          minimumQualityRank != null &&
          BilibiliSdk.audioQualityRank(
                  int.tryParse(info['qualityId'] ?? '') ?? 0) <
              minimumQualityRank) {
        throw const VideoUnavailable('所选音质目前不可用，已保留原下载');
      }
      final loudness = double.tryParse(info?['loudness'] ?? '');
      if (loudness != null) track = track.copyWith(loudness: loudness);
      // The first part of a multi-part video found by search: stored as
      // that part, not under the whole video's name and length.
      final partTitle = info?['partTitle'];
      if (partTitle != null &&
          !track.isNamed &&
          track.title == track.rawTitle) {
        track = track.copyWith(
          title: partTitle,
          duration: int.tryParse(info?['partDuration'] ?? ''),
        );
        isPart = true;
      }
    }
    if (url == null || url.isEmpty) {
      _emit(DownloadProgress(id, 0, null, false, '无法获取音源下载链接'));
      throw Exception('无法获取音源下载链接');
    }

    final part = File('$path.part');
    final note = File(_partNotePath(path));
    try {
      if (_cancelled.contains(id)) throw const DownloadCancelled();
      // A partial file that turns out not to be the start of what the
      // server has now is thrown away, and the transfer made once more
      // from the first byte.
      final candidates = <Map<String, String>>[
        streamInfo ?? {'url': url},
      ];
      final alternatives = streamInfo?['alternateStreams'];
      if (alternatives != null) {
        final decoded = jsonDecode(alternatives);
        if (decoded is List) {
          candidates.addAll(decoded.whereType<Map>().map(
              (item) => item.map((key, value) => MapEntry('$key', '$value'))));
        }
      }
      if (minimumQualityRank != null) {
        candidates.removeWhere((candidate) =>
            BilibiliSdk.audioQualityRank(
                int.tryParse(candidate['qualityId'] ?? '') ?? 0) <
            minimumQualityRank);
      }
      ({int received, int? total})? done;
      for (var candidateIndex = 0;
          candidateIndex < candidates.length;
          candidateIndex++) {
        final candidate = candidates[candidateIndex];
        // Different encodes must never share a partial file, even when their
        // length happens to match. Backups within one candidate are mirrors.
        if (candidateIndex > 0) await _discardPart(part, note);
        final urls = <String>[candidate['url']!];
        final backups = candidate['backupUrls'];
        if (backups != null) {
          final decoded = jsonDecode(backups);
          if (decoded is List) urls.addAll(decoded.whereType<String>());
        }
        for (var i = 0; i < urls.length; i++) {
          try {
            done = await _transfer(urls[i], part, note, id);
            done ??= await _transfer(urls[i], part, note, id);
            if (done == null) throw Exception('下载无法续传');
            streamInfo = streamInfo == null ? null : candidate;
            break;
          } catch (e) {
            if (!_worthRetrying(e) ||
                (i == urls.length - 1 &&
                    candidateIndex == candidates.length - 1)) {
              rethrow;
            }
            if (_cancelled.contains(id)) throw const DownloadCancelled();
          }
        }
        if (done != null) break;
      }
      if (done == null) throw Exception('下载无法续传');
      if (_cancelled.contains(id)) throw const DownloadCancelled();

      // Stage metadata before replacing any playable audio. A full disk here
      // must leave the existing download intact.
      final qualityData = <String, Object>{
        if (streamInfo != null) ...{
          'quality': streamInfo['quality'] ?? '高品质',
          'qualityId': int.tryParse(streamInfo['qualityId'] ?? '') ?? 30232,
          'bandwidth': int.tryParse(streamInfo['bandwidth'] ?? '') ?? 0,
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
        },
      };
      final pending = File(_pendingQualityPath(dir, id));
      await _atomicWriteString(pending.path, jsonEncode(qualityData));
      final destination = File(path);
      try {
        // On POSIX this atomically replaces an existing download, preserving
        // it if the rename fails.
        await part.rename(path);
      } on FileSystemException {
        if (!Platform.isWindows) {
          await pending.delete();
          rethrow;
        }
        // Windows may refuse to replace an existing file. Keep a backup and
        // restore it if installing the new file fails.
        final backup = File('$path.upgrade-backup');
        final hadDestination = await destination.exists();
        if (hadDestination) await destination.rename(backup.path);
        try {
          await part.rename(path);
        } catch (_) {
          if (hadDestination) await backup.rename(path);
          await pending.delete();
          rethrow;
        }
        if (hadDestination) {
          try {
            await backup.delete();
          } catch (_) {}
        }
      }
      try {
        if (await note.exists()) await note.delete();
      } catch (_) {}
      // Without the marker the song is not downloaded as far as the next
      // launch is concerned: failing here keeps this session honest too.
      final readyFile = File(_readyPath(dir, id));
      if (!await readyFile.exists()) {
        await readyFile.create(recursive: true);
      }
      await saveTrackMetadata(track, force: isPart || track.loudness != null);
      try {
        await _settleQuality(dir, id);
      } catch (e) {
        // The staged record remains readable with the committed audio. The
        // next upgrade settles it before starting a new transfer.
        debugPrint('settling quality info failed: $e');
      }
      _downloadedMemo[id] = true;

      await DatabaseService.saveDownloadedTrack(track);
      final stored = await DatabaseService.downloadedTrack(id);
      if (stored != null &&
          (stored.title != track.title ||
              stored.uploader != track.uploader ||
              stored.named != track.named ||
              stored.coverUrl != track.coverUrl ||
              stored.coverEdited != track.coverEdited ||
              stored.matcher != track.matcher ||
              stored.rawUploader != track.rawUploader)) {
        await saveTrackMetadata(stored, force: true);
      }
      _emit(DownloadProgress(id, done.received, done.total, true, null));
      return path;
    } catch (e) {
      // Deliberately keep the .part file: the next attempt resumes it via
      // Range instead of re-downloading from byte 0 (see [_transfer] for
      // how a partial file that no longer fits is recognised). Not when the
      // disk refused the write, though: a full disk stays full, and nothing
      // else the app saves would fit either.
      if (e is FileSystemException &&
          !await File(_pendingQualityPath(dir, id)).exists()) {
        await _discardPart(part, note);
      }
      _emit(DownloadProgress(id, 0, null, false, '$e'));
      rethrow;
    }
  }

  static String _partNotePath(String audioPath) => '$audioPath.part.json';

  /// What a `.part` file is the beginning of: the full length of the file
  /// it was cut from, and the server's strong ETag for it. Null when there is
  /// no usable note. Older notes without a strong tag start a fresh download.
  static Future<({int? total, String validator})?> _readPartNote(
      File note) async {
    try {
      if (!await note.exists()) return null;
      final map = jsonDecode(await note.readAsString());
      if (map is! Map) return null;
      final total = map['total'];
      final validator = map['validator'];
      if (validator is! String || !_isStrongEtag(validator)) return null;
      return (
        total: total is int && total > 0 ? total : null,
        validator: validator,
      );
    } catch (_) {
      return null;
    }
  }

  static bool _isStrongEtag(String tag) =>
      tag.length >= 2 && tag.startsWith('"') && tag.endsWith('"');

  static String? _validatorOf(HttpClientResponse res) {
    final etag = res.headers.value(HttpHeaders.etagHeader);
    return etag != null && _isStrongEtag(etag) ? etag : null;
  }

  /// Anything shorter is an error page, not audio.
  static const int _minAudioBytes = 1024;

  static final RegExp _contentRange = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');
  static final RegExp _unsatisfiedRange = RegExp(r'^bytes \*/(\d+)$');

  static Future<void> _discardPart(File part, File note) async {
    for (final file in [part, note]) {
      try {
        if (await file.exists()) await file.delete();
      } catch (e) {
        debugPrint('discard partial download failed: $e');
      }
    }
  }

  /// Brings [part] up to the whole of [url], resuming what is already there.
  ///
  /// Every attempt asks Bilibili for a fresh link, which may be a different
  /// file — another bitrate, another encode. Bytes appended to the start of
  /// a different file make audio that is marked downloaded and cannot play,
  /// so a partial file is only continued when it is known to belong to this
  /// one: the note written beside it ([_readPartNote]) must agree with the
  /// server on the validator (sent as `If-Range`, so a changed file comes
  /// back whole) and on the total length.
  ///
  /// Returns the byte counts once [part] is complete, or null when the
  /// partial file had to be thrown away — call again to start from zero.
  static Future<({int received, int? total})?> _transfer(
    String url,
    File part,
    File note,
    String trackId,
  ) async {
    if (_cancelled.contains(trackId)) throw const DownloadCancelled();
    var existing = await part.exists() ? await part.length() : 0;
    final known = existing > 0 ? await _readPartNote(note) : null;
    if (existing > 0 && known == null) {
      // Nothing says what these bytes are the start of.
      await _discardPart(part, note);
      existing = 0;
    }

    final req = await _client.getUrl(Uri.parse(url)).timeout(
          const Duration(seconds: 15),
          onTimeout: () => throw TimeoutException('CDN connect timeout'),
        );
    req.headers.set('Referer', 'https://www.bilibili.com/');
    req.headers.set('User-Agent', kBiliUserAgent);
    req.headers.set('Accept', '*/*');
    req.headers.set('Accept-Encoding', 'identity');
    if (known != null) {
      req.headers.set('Range', 'bytes=$existing-');
      req.headers.set('If-Range', known.validator);
    }

    // An abandoned request would keep its connection: the pool holds four
    // per host, and a fifth request then waits for ever.
    final res = await req.close().timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        req.abort();
        throw TimeoutException('CDN close timeout');
      },
    );

    // 416: nothing lies beyond what is on disk. That is a finished file
    // (e.g. a crash between the last byte and the rename) only when the
    // origin confirms both the representation and its full length.
    if (res.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
        known != null) {
      await res.listen((_) {}).cancel();
      final range = _unsatisfiedRange
          .firstMatch(res.headers.value(HttpHeaders.contentRangeHeader) ?? '');
      if (known.total == existing &&
          int.tryParse(range?.group(1) ?? '') == existing &&
          _validatorOf(res) == known.validator &&
          existing >= _minAudioBytes) {
        return (received: existing, total: existing);
      }
      await _discardPart(part, note);
      return null;
    }
    if (res.statusCode != HttpStatus.ok &&
        res.statusCode != HttpStatus.partialContent) {
      await res.listen((_) {}).cancel();
      throw Exception('CDN HTTP ${res.statusCode}');
    }
    // A signed CDN link that has expired answers 200 with an HTML/JSON error
    // body; writing that to disk would leave a permanently "downloaded"
    // track that cannot play.
    final contentType = res.headers.contentType?.mimeType ?? '';
    if (contentType.startsWith('text/') || contentType.contains('json')) {
      await res.listen((_) {}).cancel();
      throw Exception('CDN 返回了非音频内容 ($contentType)');
    }

    final int? total;
    var received = 0;
    final FileMode mode;
    if (res.statusCode == HttpStatus.partialContent && known != null) {
      // 206: the rest of a file — the same one only if it starts where the
      // partial file ends, is as long as recorded, and carries the same
      // validator.
      final range = _contentRange
          .firstMatch(res.headers.value(HttpHeaders.contentRangeHeader) ?? '');
      final start = int.tryParse(range?.group(1) ?? '');
      final end = int.tryParse(range?.group(2) ?? '');
      final full = int.tryParse(range?.group(3) ?? '');
      final validator = _validatorOf(res);
      final same = start == existing &&
          full != null &&
          full > existing &&
          end == full - 1 &&
          (known.total == null || full == known.total) &&
          (res.contentLength < 0 || res.contentLength == full - existing) &&
          validator == known.validator;
      if (!same) {
        // Not read: the body is the tail of some other file.
        await res.listen((_) {}).cancel();
        await _discardPart(part, note);
        return null;
      }
      received = existing;
      total = full;
      mode = FileMode.append;
    } else if (res.statusCode == HttpStatus.partialContent) {
      // A range nobody asked for.
      await res.listen((_) {}).cancel();
      throw Exception('CDN 返回了未请求的分段内容');
    } else {
      // 200: the whole file, from the first byte — a fresh download, or a
      // server saying (through If-Range) that the file has changed, or one
      // that ignores Range. Whatever the .part holds is replaced.
      total = res.contentLength > 0 ? res.contentLength : null;
      await _discardPart(part, note);
      try {
        await note.writeAsString(
          jsonEncode({'total': total, 'validator': _validatorOf(res)}),
          flush: true,
        );
      } catch (e) {
        // Without the note this download simply cannot be resumed.
        debugPrint('part note write failed: $e');
      }
      mode = FileMode.write;
    }

    // Written chunk by chunk rather than through an IOSink: a sink swallows
    // a failed write (a full disk) and its flush() then never completes.
    final RandomAccessFile file;
    try {
      file = await part.open(mode: mode);
    } catch (_) {
      await res.listen((_) {}).cancel();
      rethrow;
    }
    var lastEmitted = received;
    // TLS hands over a record (~16 KiB) at a time: gathered here, the file
    // sees a few hundred writes for a song instead of a few thousand.
    final pending = BytesBuilder(copy: false);
    try {
      // Apply read timeout per chunk: stall >30s is failure. res itself has
      // no idle timeout once headers arrived; chunk stream can hang forever.
      final timeoutRes = res.timeout(
        const Duration(seconds: 30),
        onTimeout: (sink) =>
            sink.addError(TimeoutException('CDN chunk timeout')),
      );
      await for (final chunk in timeoutRes) {
        if (_cancelled.contains(trackId)) throw const DownloadCancelled();
        pending.add(chunk);
        if (pending.length >= _writeBatchBytes) {
          await file.writeFrom(pending.takeBytes());
        }
        received += chunk.length;
        // Throttle progress events to ~every 64 KiB to avoid stream spam.
        if (received - lastEmitted >= 65536) {
          lastEmitted = received;
          _emit(DownloadProgress(trackId, received, total, false, null));
        }
      }
      if (pending.isNotEmpty) await file.writeFrom(pending.takeBytes());
      // On disk before it is called downloaded.
      await file.flush();
    } finally {
      // What arrived before a dropped connection is kept for the resume.
      try {
        if (pending.isNotEmpty) await file.writeFrom(pending.takeBytes());
      } catch (_) {}
      try {
        await file.close();
      } catch (_) {}
    }

    // Truncated transfer (dropped connection mid-stream): fail loudly rather
    // than marking a half file as ready.
    if (total != null && received != total) {
      if (received > total) await _discardPart(part, note);
      throw Exception('下载长度异常 ($received/$total 字节)');
    }
    if (received < _minAudioBytes) {
      // Not the start of anything worth resuming.
      await _discardPart(part, note);
      throw Exception('音频文件异常 ($received 字节)');
    }
    return (received: received, total: total);
  }

  static const int _writeBatchBytes = 256 * 1024;

  static void _emit(DownloadProgress p) {
    if (!_progressController.isClosed) _progressController.add(p);
  }
}

class _InFlightDownload {
  final Future<String> future;
  final bool force;
  final int? minimumQualityRank;

  const _InFlightDownload({
    required this.future,
    required this.force,
    required this.minimumQualityRank,
  });
}

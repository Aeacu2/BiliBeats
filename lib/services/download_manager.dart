import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/track.dart';
import 'audio_download_service.dart';
import 'track_naming.dart';

/// A user-initiated download that did not finish.
typedef DownloadFailure = ({Track track, String error});

/// A live snapshot of an in-flight download.
class DownloadTask {
  final Track track;

  /// 0..1, or 0 when the server sent no content length.
  final double fraction;

  /// Between attempts: the last one failed and another follows shortly.
  final bool retrying;

  const DownloadTask({
    required this.track,
    this.fraction = 0.0,
    this.retrying = false,
  });

  DownloadTask copyWith({double? fraction, bool? retrying}) => DownloadTask(
        track: track,
        fraction: fraction ?? this.fraction,
        retrying: retrying ?? this.retrying,
      );
}

/// A user-initiated download that failed, kept for the session so the
/// management view can offer Retry. Playback-path failures never land here:
/// only explicit user downloads are surfaced.
class FailedDownload {
  final Track track;
  final String error;
  final DateTime failedAt;
  final bool force;
  final int? minimumQualityRank;

  const FailedDownload({
    required this.track,
    required this.error,
    required this.failedAt,
    this.force = false,
    this.minimumQualityRank,
  });
}

/// Tracks user-initiated downloads with live progress so any screen can render
/// Apple Music–style rings and "X 下载中 / Y 已下载" counts.
///
/// Playback-path downloads (started inside the audio handler) are intentionally
/// NOT tracked here — only explicit user downloads are surfaced.
class DownloadManager {
  DownloadManager._() {
    AudioDownloadService.progressStream.listen(_onProgress);
  }
  static final DownloadManager instance = DownloadManager._();

  final Map<String, DownloadTask> _tasks = {};
  final StreamController<String> _controller =
      StreamController<String>.broadcast();
  final StreamController<void> _taskChanges =
      StreamController<void>.broadcast();
  final StreamController<DownloadFailure> _errorController =
      StreamController<DownloadFailure>.broadcast();

  /// Session failed downloads, newest first. Cleared per item on success,
  /// retry, or explicit dismiss. Never persisted: a restart re-discovers
  /// actual files instead of trusting stale failure records.
  final Map<String, FailedDownload> _failed = {};

  /// Emits the changed track id, including progress, for individual rows.
  Stream<String> get updates => _controller.stream;

  /// Changes in active tasks, retry state, and recorded failures.
  Stream<void> get taskChanges => _taskChanges.stream;

  int get activeCount => _tasks.length;
  int get failedCount => _failed.length;

  /// Emits when a user-initiated download fails — without this a failure
  /// was indistinguishable from a success (the ring simply disappeared).
  Stream<DownloadFailure> get errors => _errorController.stream;

  /// Currently in-flight tasks, newest first.
  List<DownloadTask> get activeTasks =>
      _tasks.values.toList().reversed.toList();

  /// Failed downloads awaiting retry or dismissal, newest first.
  List<FailedDownload> get failedTasks {
    final list = _failed.values.toList()
      ..sort((a, b) => b.failedAt.compareTo(a.failedAt));
    return list;
  }

  DownloadTask? taskFor(String trackId) => _tasks[trackId];

  bool isDownloading(String trackId) => _tasks.containsKey(trackId);

  bool isFailed(String trackId) => _failed.containsKey(trackId);

  /// Moves a failed item back to active and retries. Returns false when
  /// there is nothing to retry.
  bool retryDownload(String trackId) {
    final failed = _failed.remove(trackId);
    if (failed == null) return false;
    if (_tasks.containsKey(trackId)) {
      _notify(trackId);
      return true;
    }
    _notify(trackId);
    unawaited(startDownload(failed.track,
        force: failed.force, minimumQualityRank: failed.minimumQualityRank));
    return true;
  }

  /// Calls off a download in progress.
  void cancelDownload(String trackId) {
    _cancelSeq[trackId] = (_cancelSeq[trackId] ?? 0) + 1;
    _downloads[trackId]?.cancelled = true;
    final task = _tasks[trackId];
    if (task != null) AudioDownloadService.cancel(task.track);
  }

  /// Drops a failed item without retrying.
  void dismissFailed(String trackId) {
    final failed = _failed.remove(trackId);
    if (failed == null) return;
    // 忽略 means it will not be resumed.
    unawaited(AudioDownloadService.discardPartial(failed.track));
    _notify(trackId);
  }

  final Map<String, int> _cancelSeq = {};
  final Map<String, _ActiveDownload> _downloads = {};

  static bool _canCoalesce(_ActiveDownload existing,
      {required bool force, required int? minimumQualityRank}) {
    if (existing.cancelled) return false;
    final forceOk = !force || existing.force;
    final rankOk = minimumQualityRank == null ||
        (existing.minimumQualityRank != null &&
            existing.minimumQualityRank! >= minimumQualityRank);
    return forceOk && rankOk;
  }

  /// Starts downloading [track] (idempotent). Observe progress via [updates].
  /// If [force] is true, redownloads even if the file is already on disk.
  /// Never coalesces a forced or higher-[minimumQualityRank] request onto a
  /// weaker or cancelled in-flight download.
  Future<void> startDownload(Track track,
      {bool force = false, int? minimumQualityRank}) {
    final existing = _downloads[track.id];
    if (existing != null &&
        _canCoalesce(existing,
            force: force, minimumQualityRank: minimumQualityRank)) {
      return existing.future;
    }
    if (existing == null) {
      final request = _ActiveDownload(
        force: force,
        minimumQualityRank: minimumQualityRank,
      );
      late final Future<void> future;
      future = _startDownload(track, request).whenComplete(() {
        if (identical(_downloads[track.id], request)) {
          _downloads.remove(track.id);
        }
      });
      request.future = future;
      _downloads[track.id] = request;
      return future;
    }
    return _waitAndStart(track,
        force: force, minimumQualityRank: minimumQualityRank);
  }

  Future<void> _waitAndStart(Track track,
      {required bool force, required int? minimumQualityRank}) async {
    final myCancelSeq = _cancelSeq[track.id] ?? 0;
    while (true) {
      final existing = _downloads[track.id];
      if ((_cancelSeq[track.id] ?? 0) != myCancelSeq) return;
      if (existing == null) {
        return startDownload(track,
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

  Future<void> _startDownload(Track track, _ActiveDownload request) async {
    if (_tasks.containsKey(track.id)) return;
    if (!request.force) {
      bool alreadyDownloaded = false;
      try {
        alreadyDownloaded = await AudioDownloadService.isDownloaded(track);
      } catch (_) {
        alreadyDownloaded = false;
      }
      if (request.cancelled) return;
      // If another call claimed the slot while we checked, bail.
      if (_tasks.containsKey(track.id)) return;
      if (alreadyDownloaded) return;
    } else {
      if (request.cancelled) return;
      if (_tasks.containsKey(track.id)) return;
    }
    // Claim the slot synchronously after the check, before any further await.
    _tasks[track.id] = DownloadTask(track: track);
    _failed.remove(track.id);
    _notify(track.id);
    // Which song it is is looked up alongside the audio, not after it.
    TrackNaming.prepare(track);
    try {
      await AudioDownloadService.ensureDownloaded(track,
          force: request.force, minimumQualityRank: request.minimumQualityRank);
    } on DownloadCancelled {
      // Called off: not a failure to offer a retry for.
    } catch (e) {
      debugPrint('Download failed: $e');
      _failed[track.id] = FailedDownload(
        track: track,
        error: '$e',
        failedAt: DateTime.now(),
        force: request.force,
        minimumQualityRank: request.minimumQualityRank,
      );
      if (!_errorController.isClosed) {
        _errorController.add((track: track, error: '$e'));
      }
    } finally {
      _tasks.remove(track.id);
      _notify(track.id);
    }
  }

  void _onProgress(DownloadProgress p) {
    final task = _tasks[p.trackId];
    if (task == null) {
      // Playback-path downloads are deliberately untracked, but their
      // completion still matters to the row showing that track. Relaying the
      // id here is what lets buttons drop their own subscription to the raw
      // chunk-frequency progress stream.
      if (p.done) {
        // Fetched by playback after all: no longer a failure to retry.
        final clearedFailure = _failed.remove(p.trackId) != null;
        _notify(p.trackId, taskChanged: clearedFailure);
      }
      return;
    }
    if (p.retrying) {
      if (task.retrying) return;
      _tasks[p.trackId] = task.copyWith(retrying: true);
      _notify(p.trackId);
      return;
    }
    // Error events are preludes to startDownload's catch (or to a retry),
    // which reports them.
    if (p.done || p.error != null) return;
    if (!task.retrying && task.fraction == p.fraction) return;
    _tasks[p.trackId] = task.copyWith(fraction: p.fraction, retrying: false);
    _notify(p.trackId, taskChanged: task.retrying);
  }

  void _notify(String trackId, {bool taskChanged = true}) {
    _controller.add(trackId);
    if (taskChanged) _taskChanges.add(null);
  }
}

class _ActiveDownload {
  final bool force;
  final int? minimumQualityRank;
  bool cancelled = false;
  late final Future<void> future;

  _ActiveDownload({
    required this.force,
    required this.minimumQualityRank,
  });
}

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/track.dart';
import 'audio_download_service.dart';
import 'bili_account.dart';
import 'bilibili_sdk.dart';
import 'database_service.dart';
import 'download_manager.dart';

/// One track eligible for upgrading to a higher audio quality.
@immutable
class QualityUpgradeCandidate {
  final Track track;
  final String currentQuality;
  final int currentQualityId;
  final String targetQuality;
  final int targetQualityId;
  final int? targetBandwidth;

  const QualityUpgradeCandidate({
    required this.track,
    required this.currentQuality,
    required this.currentQualityId,
    required this.targetQuality,
    required this.targetQualityId,
    this.targetBandwidth,
  });
}

enum QualityScanState { idle, scanning, finished, stopped }

/// Owns a scan independently of the sheet displaying it.
class QualityScanController extends ChangeNotifier {
  QualityScanController({
    this.scan = QualityUpgradeService.scanAll,
    this.upgrade = QualityUpgradeService.upgrade,
  });

  static final instance = QualityScanController();

  final Future<List<QualityUpgradeCandidate>> Function({
    void Function(int, int)? onProgress,
    bool Function()? isCancelled,
  }) scan;
  final Future<void> Function(QualityUpgradeCandidate candidate) upgrade;

  QualityScanState state = QualityScanState.idle;
  int scanned = 0;
  int total = 0;
  List<QualityUpgradeCandidate> candidates = [];
  int _generation = 0;
  bool _disposed = false;
  final Set<String> _upgradingIds = {};
  bool _upgradingAll = false;
  ({int upgraded, int failed})? _lastUpgradeSummary;
  Future<({int upgraded, int failed})>? _batchUpgrade;

  Set<String> get upgradingIds => Set.unmodifiable(_upgradingIds);
  bool isUpgrading(String id) => _upgradingIds.contains(id);
  bool get upgradingAll => _upgradingAll;
  ({int upgraded, int failed})? get lastUpgradeSummary => _lastUpgradeSummary;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> start() async {
    if (_disposed || state == QualityScanState.scanning) return;
    final generation = ++_generation;
    state = QualityScanState.scanning;
    scanned = total = 0;
    candidates = [];
    _lastUpgradeSummary = null;
    _notify();
    try {
      await BiliAccountStore.ensureLoaded();
      if (_disposed || generation != _generation) return;
      final results = await scan(
        onProgress: (current, count) {
          if (_disposed || generation != _generation) return;
          scanned = current;
          total = count;
          _notify();
        },
        isCancelled: () => _disposed || generation != _generation,
      );
      if (_disposed || generation != _generation) return;
      candidates = results;
      state = QualityScanState.finished;
    } catch (e) {
      if (_disposed || generation != _generation) return;
      debugPrint('Quality scan failed: $e');
      state = QualityScanState.stopped;
    }
    _notify();
  }

  void stop() {
    if (_disposed || state != QualityScanState.scanning) return;
    _generation++;
    state = QualityScanState.stopped;
    _notify();
  }

  void remove(String id) {
    if (_disposed) return;
    candidates = candidates.where((c) => c.track.id != id).toList();
    _notify();
  }

  /// Upgrades one [candidate], removing it from [candidates] only when the
  /// upgraded file is verified on disk. Skips concurrent duplicates and
  /// rethrows failures so the caller can surface them.
  Future<void> upgradeTrack(QualityUpgradeCandidate candidate) async {
    final id = candidate.track.id;
    if (_disposed || _upgradingIds.contains(id)) return;
    _upgradingIds.add(id);
    _notify();
    try {
      await upgrade(candidate);
      if (_disposed) return;
      candidates = candidates.where((c) => c.track.id != id).toList();
    } finally {
      _upgradingIds.remove(id);
      _notify();
    }
  }

  /// Upgrades all current [candidates] sequentially, skipping any track
  /// already upgrading, removing each candidate as it succeeds and keeping
  /// failed ones.
  Future<({int upgraded, int failed})> upgradeAllCandidates() {
    if (_disposed) return Future.value((upgraded: 0, failed: 0));
    final running = _batchUpgrade;
    if (running != null) return running;
    final fut = _runUpgradeAll().whenComplete(() {
      _batchUpgrade = null;
    });
    return _batchUpgrade = fut;
  }

  Future<({int upgraded, int failed})> _runUpgradeAll() async {
    if (_disposed) return (upgraded: 0, failed: 0);
    final toUpgrade = List<QualityUpgradeCandidate>.from(candidates);
    if (toUpgrade.isEmpty) {
      const summary = (upgraded: 0, failed: 0);
      _lastUpgradeSummary = summary;
      _notify();
      return summary;
    }
    _upgradingAll = true;
    _lastUpgradeSummary = null;
    _notify();
    var upgraded = 0;
    var failed = 0;
    try {
      for (final candidate in toUpgrade) {
        if (_disposed) break;
        final id = candidate.track.id;
        if (!candidates.any((c) => c.track.id == id)) continue;
        if (_upgradingIds.contains(id)) continue;
        _upgradingIds.add(id);
        _notify();
        try {
          await upgrade(candidate);
          if (_disposed) break;
          candidates = candidates.where((c) => c.track.id != id).toList();
          upgraded++;
        } catch (e) {
          debugPrint('Quality upgrade failed for $id: $e');
          failed++;
        } finally {
          _upgradingIds.remove(id);
          _notify();
        }
      }
    } finally {
      _upgradingAll = false;
      final summary = (upgraded: upgraded, failed: failed);
      _lastUpgradeSummary = summary;
      _notify();
    }
    return (upgraded: upgraded, failed: failed);
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    super.dispose();
  }
}

class QualityUpgradeService {
  QualityUpgradeService._();

  /// Assigns higher numbers to higher quality audio tiers.
  static int qualityRank(int qualityId) =>
      BilibiliSdk.audioQualityRank(qualityId);

  /// Checks if [track] can be upgraded to a higher quality on Bilibili.
  static Future<QualityUpgradeCandidate?> checkTrack(Track track) async {
    if (track.isLocal) return null;
    final quality = await _readQuality(track.id);
    if (quality != null && qualityRank(quality.id) >= 500) return null;
    return _checkRemote(track, quality);
  }

  static Future<({int id, String label})?> _readQuality(String trackId) async {
    final info = await AudioDownloadService.qualityInfo(trackId);
    final rawId = info?['qualityId'];
    final id = rawId is num ? rawId.toInt() : null;
    if (id == null || qualityRank(id) == 0) return null;
    final rawLabel = info?['quality'];
    final label = rawLabel?.toString().trim();
    return (
      id: id,
      label: label == null || label.isEmpty ? '未知' : label,
    );
  }

  static Future<QualityUpgradeCandidate?> _checkRemote(
      Track track, ({int id, String label})? quality) async {
    final stream = await BilibiliSdk.fetchAudioStream(track.bvid, track.cid);
    if (stream == null || stream.containsKey('unavailable')) return null;

    final targetQualityId = int.tryParse(stream['qualityId'] ?? '') ?? 30232;
    final targetQuality = stream['quality'] ?? '标准品质';
    final targetBandwidth = int.tryParse(stream['bandwidth'] ?? '');
    final targetRank = qualityRank(targetQualityId);

    if (quality != null) {
      final currentRank = qualityRank(quality.id);

      if (targetRank > currentRank) {
        return QualityUpgradeCandidate(
          track: track,
          currentQuality: quality.label,
          currentQualityId: quality.id,
          targetQuality: targetQuality,
          targetQualityId: targetQualityId,
          targetBandwidth: targetBandwidth,
        );
      }
      return null;
    }

    // Older downloads have no quality record; offer a replacement without
    // claiming to know whether it is better than the file already present.
    if (targetRank >= 300) {
      return QualityUpgradeCandidate(
        track: track,
        currentQuality: '未知',
        currentQualityId: 0,
        targetQuality: targetQuality,
        targetQualityId: targetQualityId,
        targetBandwidth: targetBandwidth,
      );
    }

    return null;
  }

  /// Scans all offline tracks and returns candidates that can be upgraded.
  static Future<List<QualityUpgradeCandidate>> scanAll({
    void Function(int current, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final downloaded = await DatabaseService.getDownloadedTracks();
    final onlineTracks = downloaded.where((t) => !t.isLocal).toList();
    final candidates = <QualityUpgradeCandidate>[];

    for (var i = 0; i < onlineTracks.length; i++) {
      if (isCancelled?.call() == true) break;
      onProgress?.call(i + 1, onlineTracks.length);
      final track = onlineTracks[i];
      try {
        final quality = await _readQuality(track.id);
        if (isCancelled?.call() == true) break;
        if (quality != null && qualityRank(quality.id) >= 500) {
          // Already at Hi-Res; skip network check and rate-limit delay.
          continue;
        }
        final candidate = await _checkRemote(track, quality);
        if (candidate != null) {
          candidates.add(candidate);
        }
      } catch (e) {
        debugPrint('checkTrack error for ${track.id}: $e');
      }
      if (i == onlineTracks.length - 1 || isCancelled?.call() == true) break;
      // Polite interval to avoid triggering rate-limits
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }

    return candidates;
  }

  /// Triggers an in-place upgrade download for [candidate].
  static Future<void> upgrade(QualityUpgradeCandidate candidate) async {
    final before = await AudioDownloadService.qualityInfo(candidate.track.id);
    await DownloadManager.instance.startDownload(candidate.track,
        force: true,
        minimumQualityRank: qualityRank(candidate.targetQualityId));
    if (DownloadManager.instance.isFailed(candidate.track.id)) {
      throw StateError('下载失败，请在下载管理中重试');
    }
    final after = await AudioDownloadService.qualityInfo(candidate.track.id);
    final afterQualityId = (after?['qualityId'] as num?)?.toInt() ?? 0;
    final beforeQualityId = (before?['qualityId'] as num?)?.toInt() ?? 0;
    if (after == null ||
        qualityRank(afterQualityId) < qualityRank(candidate.targetQualityId) ||
        (before != null &&
            after['updatedAt'] == before['updatedAt'] &&
            afterQualityId == beforeQualityId)) {
      throw StateError('下载未完成');
    }
  }

  /// Triggers upgrades for all [candidates].
  static Future<void> upgradeAll(
      List<QualityUpgradeCandidate> candidates) async {
    for (final candidate in candidates) {
      try {
        await upgrade(candidate);
      } catch (e) {
        debugPrint('Quality upgrade failed for ${candidate.track.id}: $e');
      }
    }
  }
}

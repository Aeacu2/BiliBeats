import 'package:flutter/foundation.dart';

import 'bili_account.dart';
import 'bili_favorites.dart';
import 'bilibili_sdk.dart';
import 'database_service.dart';
import 'prefs.dart';

/// Adds downloaded Bilibili videos to an account's private backup folder.
/// A folder stores videos, not individual parts or device-local files.
class DownloadFavorites {
  DownloadFavorites._();

  static const folderName = 'BiliBeats 下载';
  static Future<void>? _running;

  static String _key(int mid) => 'downloadFavoriteFolder:$mid';

  static Future<bool> enabled(BiliAccount account) async =>
      await Prefs.get(_key(account.mid)) is int;

  static Future<void> disable(BiliAccount account) =>
      _serialize(account, () => Prefs.set(_key(account.mid), null));

  /// Remove only from the dedicated backup folder, after the local deletion.
  static Future<void> removeVideo(BiliAccount account, String bvid) =>
      _serialize(account, () => _removeVideo(account, bvid));

  static Future<void> _removeVideo(BiliAccount account, String bvid) async {
    if (!identical(BiliAccountStore.current.value, account)) {
      throw const BiliApiException('账号已更改');
    }
    final folder = await Prefs.get(_key(account.mid));
    if (folder is! int) throw const BiliApiException('下载备份未开启');
    final tracks = await DatabaseService.getDownloadedTracks();
    if (tracks.any((t) => !t.isLocal && t.bvid == bvid)) {
      throw const BiliApiException('该视频仍有其他分 P 已下载');
    }
    await BilibiliSdk.removeVideoFromFavorite(account, folder, bvid);
  }

  /// Reuses a unique existing folder on a new device, and recovers if a
  /// previously stored folder was deleted remotely. An ambiguous name is
  /// rejected rather than silently writing into somebody's other folder.
  static Future<int> enable(BiliAccount account) async {
    if (!identical(BiliAccountStore.current.value, account)) {
      throw const BiliApiException('账号已更改');
    }
    return _serialize(account, () async {
      final folder = await _resolveFolder(account, createIfMissing: true);
      return folder!.id;
    });
  }

  static Future<({int id, int count})?> _resolveFolder(
    BiliAccount account, {
    required bool createIfMissing,
  }) async {
    final existing = await Prefs.get(_key(account.mid));
    if (!createIfMissing && existing is! int) return null;
    final folders = await BilibiliSdk.favoriteFolders(account.mid);
    if (folders == null) throw const BiliApiException('无法读取收藏夹');
    if (existing is int) {
      for (final f in folders) {
        if (f.id == existing) return (id: f.id, count: f.count);
      }
      // Stored folder was deleted remotely; clear stale pref and recover.
      await Prefs.set(_key(account.mid), null);
    }
    final matches = folders.where((f) => f.title == folderName).toList();
    if (matches.length > 1) {
      throw const BiliApiException('存在多个同名收藏夹，请先重命名多余的收藏夹');
    }
    final int id;
    final int count;
    if (matches.isEmpty) {
      id = await BilibiliSdk.createFavoriteFolder(account, folderName);
      count = 0;
    } else {
      id = matches.single.id;
      count = matches.single.count;
    }
    if (!identical(BiliAccountStore.current.value, account)) {
      throw const BiliApiException('账号已更改');
    }
    await Prefs.set(_key(account.mid), id);
    return (id: id, count: count);
  }

  static Future<void> sync(BiliAccount account) =>
      _serialize(account, () => _sync(account));

  static Future<T> _serialize<T>(
      BiliAccount account, Future<T> Function() operation) async {
    if (!identical(BiliAccountStore.current.value, account)) {
      throw const BiliApiException('账号已更改');
    }
    while (_running != null) {
      final previous = _running!;
      try {
        await previous;
      } catch (_) {
        // A later request gets its own chance to retry.
      }
      if (!identical(BiliAccountStore.current.value, account)) {
        throw const BiliApiException('账号已更改');
      }
    }
    final future = operation();
    _running = future;
    try {
      return await future;
    } finally {
      if (identical(_running, future)) _running = null;
    }
  }

  static const Set<int> _nonSkippableCodes = {
    -352,
    -412,
    412,
    -500,
    -503,
    -509,
    -799,
    -101,
  };

  static const Set<int> _unavailableCodes = {
    -404,
    62002,
    62004,
    62012,
    10003,
  };

  static bool _isUnavailableVideo(BiliApiException e) {
    final code = e.code;
    if (code != null && _nonSkippableCodes.contains(code)) return false;
    return (code != null && _unavailableCodes.contains(code)) ||
        e.message == '无法读取视频信息' ||
        e.message.contains('-404');
  }

  static Future<void> _sync(BiliAccount account) async {
    final folder = await _resolveFolder(account, createIfMissing: false);
    if (folder == null) return;
    final present = <String>{};
    if (folder.count > 0) {
      final scan = FavoriteScan(folder.id, account);
      await scan.read();
      present.addAll(scan.tracks.map((t) => t.bvid));
    }
    final downloaded = await DatabaseService.getDownloadedTracks();
    final videos = {
      for (final track in downloaded)
        if (!track.isLocal && track.bvid.isNotEmpty) track.bvid,
    };
    var added = 0;
    var skipped = 0;
    for (final bvid in videos.difference(present)) {
      if (!identical(BiliAccountStore.current.value, account)) {
        throw const BiliApiException('账号已更改');
      }
      if (!await enabled(account)) return;
      try {
        await BilibiliSdk.addVideoToFavorite(account, folder.id, bvid);
        added++;
      } on BiliApiException catch (e) {
        if (!identical(BiliAccountStore.current.value, account)) {
          throw const BiliApiException('账号已更改');
        }
        if (!_isUnavailableVideo(e)) rethrow;
        skipped++;
        debugPrint('DownloadFavorites: skipped unavailable $bvid ($e)');
        continue;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    if (skipped > 0) {
      debugPrint(
          'DownloadFavorites: backed up $added videos, skipped $skipped unavailable');
    }
  }
}

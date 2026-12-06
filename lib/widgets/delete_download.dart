import 'package:flutter/material.dart';

import '../models/track.dart';
import '../services/bili_account.dart';
import '../services/bilibili_sdk.dart';
import '../services/database_service.dart';
import '../services/download_favorites.dart';
import '../theme/app_theme.dart';
import '../utils/snack.dart';

bool _deletingDownload = false;

/// Confirms local removal and, optionally, removal from the backup folder.
Future<bool> deleteDownload(
  BuildContext context,
  Track track, {
  VoidCallback? onConfirmedLocalDelete,
}) async {
  if (_deletingDownload) return false;
  _deletingDownload = true;
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    await BiliAccountStore.ensureLoaded();
    final account = BiliAccountStore.current.value;
    final canRemove = !track.isLocal &&
        track.bvid.isNotEmpty &&
        account != null &&
        await DownloadFavorites.enabled(account);
    final tracks =
        canRemove ? await DatabaseService.getDownloadedTracks() : <Track>[];
    final hasOtherPart = tracks
        .any((t) => t.id != track.id && !t.isLocal && t.bvid == track.bvid);
    if (!context.mounted) return false;
    var removeFavorite = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setState) {
        return AlertDialog(
          title: Text(track.isLocal
              ? '删除「${track.title}」的本地文件？'
              : '删除「${track.title}」的下载？'),
          content: !canRemove
              ? null
              : CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: removeFavorite,
                  onChanged: hasOtherPart
                      ? null
                      : (value) =>
                          setState(() => removeFavorite = value == true),
                  title: const Text('同时从 B 站「BiliBeats 下载」收藏夹移除'),
                  subtitle: hasOtherPart ? const Text('该视频还有其他分 P 已下载') : null,
                ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child:
                  const Text('删除', style: TextStyle(color: AppColors.danger)),
            ),
          ],
        );
      }),
    );
    if (confirmed != true) return false;
    try {
      await DatabaseService.removeDownloadedTrack(track);
    } catch (e) {
      debugPrint('Remove downloaded audio failed: $e');
      const message = '无法删除音频文件，请检查存储权限后重试';
      if (context.mounted) {
        showAppToast(context, message: message);
      } else if (messenger != null && messenger.mounted) {
        showAppSnackBar(messenger, message: message);
      }
      return false;
    }
    if (context.mounted && ModalRoute.of(context)?.isCurrent != false) {
      onConfirmedLocalDelete?.call();
    }
    var message = track.isLocal ? '已删除本地文件' : '已删除下载';
    if (removeFavorite && account != null) {
      try {
        await DownloadFavorites.removeVideo(account, track.bvid);
        message = '已删除下载并从 B 站收藏夹移除';
      } catch (e) {
        debugPrint('Remove from download backup failed: $e');
        message = e is BiliApiException
            ? '已删除下载，但${e.message}'
            : '已删除下载，但从 B 站收藏夹移除失败';
      }
    }
    if (context.mounted) {
      showAppToast(context, message: message);
    } else if (messenger != null && messenger.mounted) {
      showAppSnackBar(messenger, message: message);
    }
    return true;
  } finally {
    _deletingDownload = false;
  }
}

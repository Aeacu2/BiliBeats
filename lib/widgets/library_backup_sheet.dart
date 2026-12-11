import 'package:flutter/material.dart';

import '../app/app_services.dart';
import '../services/error_log.dart';
import '../services/library_backup.dart';
import '../theme/app_theme.dart';
import '../utils/snack.dart';
import 'sheet.dart';

class LibraryBackupSheet extends StatefulWidget {
  const LibraryBackupSheet({super.key});

  static Future<void> show(BuildContext context) =>
      showAppSheet<void>(context, builder: (_) => const LibraryBackupSheet());

  @override
  State<LibraryBackupSheet> createState() => _LibraryBackupSheetState();
}

class _LibraryBackupSheetState extends State<LibraryBackupSheet> {
  String? _working;

  bool get _canPresent => mounted && ModalRoute.of(context)?.isCurrent == true;

  Future<void> _save() => _run('正在准备备份…', '无法保存备份，请检查可用存储空间', () async {
        if (await LibraryBackup.saveFile(canPresent: () => _canPresent) &&
            mounted) {
          showAppToast(context, message: '已保存资料库备份');
        }
      });

  Future<void> _restore() => _run('正在读取备份…', '恢复未完成，请检查文件或可用存储空间后重试', () async {
        final restored = await LibraryBackup.openFile(_confirmRestore);
        if (restored) {
          AppServices.instance.lyrics.refreshPinnedLyrics();
          if (mounted) showAppToast(context, message: '已合并资料库备份');
        }
      });

  Future<bool> _confirmRestore(BackupContents contents) async {
    if (!_canPresent) return false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('恢复资料库备份？'),
        content: Text(
          '${contents.songs} 首歌曲 · ${contents.playlists} 个歌单\n'
          '${contents.audio} 个音频文件 · ${contents.lyrics} 首已保存歌词\n\n'
          '将保留设备上已有的内容，并合并备份中的歌曲和歌单。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('恢复'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return false;
    setState(() => _working = '正在恢复资料库…');
    return true;
  }

  Future<void> _run(
      String status, String failure, Future<void> Function() action) async {
    if (_working != null) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    setState(() => _working = status);
    try {
      await action();
    } on FormatException {
      if (mounted) showAppToast(context, message: '无法读取这个 BiliBeats 备份文件');
    } on TypeError {
      if (mounted) showAppToast(context, message: '无法读取这个 BiliBeats 备份文件');
    } catch (error, stack) {
      ErrorLog.record(error, stack, context: 'Library backup');
      if (mounted) {
        showAppToast(context, message: failure);
      } else if (messenger != null && messenger.mounted) {
        showAppSnackBar(messenger, message: failure);
      }
    } finally {
      if (mounted) setState(() => _working = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _working;
    return PopScope(
      canPop: busy == null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SheetTitle('资料库备份'),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Text('包含离线音频、歌单、自选封面和已保存的歌词。', style: AppTypography.caption),
          ),
          SheetAction(
            icon: Icons.save_alt_rounded,
            label: '保存备份文件',
            onTap: busy == null ? _save : null,
          ),
          SheetAction(
            icon: Icons.folder_open_rounded,
            label: '从文件恢复',
            onTap: busy == null ? _restore : null,
          ),
          if (busy != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
              child: Row(
                children: [
                  const ExcludeSemantics(
                    child: CircularProgressIndicator(
                      constraints:
                          BoxConstraints.tightFor(width: 18, height: 18),
                      strokeWidth: 2,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                      child: Semantics(liveRegion: true, child: Text(busy))),
                ],
              ),
            ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}

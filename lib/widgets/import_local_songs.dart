import 'package:flutter/material.dart';

import '../services/local_songs.dart';
import '../utils/snack.dart';

Future<void> importLocalSongs(BuildContext context) async {
  final result = await LocalSongs.pick();
  if (!context.mounted || ModalRoute.of(context)?.isCurrent != true) return;
  if (result == null) {
    showAppToast(context, message: '没有可以选择文件的应用');
    return;
  }
  final message = [
    if (result.added.isNotEmpty) '已导入 ${result.added.length} 首',
    if (result.existing.isNotEmpty) '${result.existing.length} 首已在资料库中',
    if (result.failed > 0) '${result.failed} 个文件无法导入',
  ].join('，');
  if (message.isNotEmpty) showAppToast(context, message: message);
}

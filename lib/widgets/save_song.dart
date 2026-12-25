import 'package:flutter/material.dart';

import '../models/track.dart';
import '../services/audio_folder.dart';
import '../services/error_log.dart';
import '../theme/haptics.dart';
import '../utils/snack.dart';

Future<void> saveSong(BuildContext context, Track track) async {
  Haptics.light();
  try {
    final saved = await AudioFolder.saveSong(
      track,
      canPresent: () =>
          context.mounted && ModalRoute.of(context)?.isCurrent == true,
    );
    if (saved && context.mounted) {
      showAppToast(context, message: '已保存音频副本');
    }
  } catch (error, stack) {
    ErrorLog.record(error, stack, context: 'Save song');
    if (context.mounted) {
      showAppToast(context, message: '无法保存歌曲，请检查文件和可用存储空间');
    }
  }
}

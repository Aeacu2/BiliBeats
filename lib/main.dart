import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'app/app_services.dart';
import 'app/app_shell.dart';
import 'services/audio_folder.dart';
import 'services/audio_player_handler.dart';
import 'services/background_protection.dart';
import 'services/error_log.dart';
import 'services/import_download_queue.dart';
import 'services/local_songs.dart';
import 'services/track_naming.dart';
import 'theme/app_theme.dart';
import 'utils/snack.dart';

const _appName = appFlavor == 'beta' ? 'BiliBeta' : 'BiliBeats';

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  // debugPrint is not compiled out of release builds: titles and file paths
  // would go to the system log, readable by anything with log access.
  if (kReleaseMode) debugPrint = (String? message, {int? wrapWidth}) {};
  // What nothing caught is kept on the device instead (设置 → 复制错误日志).
  ErrorLog.install();

  // Covers are decoded at display size, so many small entries fit in a
  // modest budget. A large cache is what gets a backgrounded app killed
  // first under memory pressure.
  PaintingBinding.instance.imageCache
    ..maximumSizeBytes = 40 << 20
    ..maximumSize = 150;

  // Laid out for a phone held upright.
  unawaited(SystemChrome.setPreferredOrientations(
      const [DeviceOrientation.portraitUp]));
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
    systemNavigationBarColor: Colors.transparent,
    systemNavigationBarDividerColor: Colors.transparent,
    systemNavigationBarIconBrightness: Brightness.light,
    systemNavigationBarContrastEnforced: false,
  ));

  runApp(BiliBeatsApp(startup: _startAudio()));
}

Future<bool> _startAudio() async {
  try {
    final handler = await AudioService.init(
      builder: BiliBeatsAudioHandler.new,
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'com.bilibeats.channel.audio',
        androidNotificationChannelName: _appName,
        // Resuming after an interruption must not need to start a new
        // foreground service from the background on Android 12+.
        androidStopForegroundOnPause: false,
        // Lock-screen covers do not need to decode at full size.
        artDownscaleWidth: 512,
        artDownscaleHeight: 512,
      ),
    );

    AppServices.init(handler);
    unawaited(TrackNaming.init(handler));
    // Restore the paused queue before playing a file opened with BiliBeats.
    final restored = handler.restoreSession();
    unawaited(restored);
    LocalSongs.followOpened(handler, after: restored);
    unawaited(ImportDownloadQueue.resume());
    AudioFolder.followLibrary();

    // Android 13+ gates notifications behind a runtime grant.
    unawaited(BackgroundProtection.requestNotifications());
    return true;
  } catch (error, stack) {
    ErrorLog.record(error, stack, context: 'Audio startup');
    return false;
  }
}

class BiliBeatsApp extends StatelessWidget {
  const BiliBeatsApp({super.key, this.startup});

  final Future<bool>? startup;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: _appName,
      debugShowCheckedModeBanner: false,
      theme: AppTheme.darkTheme,
      // The system's own words (粘贴, 全选, 返回) in the app's language.
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: startup == null
          ? const AppShell()
          : FutureBuilder<bool>(
              future: startup,
              builder: (context, snapshot) {
                if (snapshot.data == true) return const AppShell();
                return _StartupPage(
                  failed: snapshot.connectionState == ConnectionState.done,
                );
              },
            ),
    );
  }
}

class _StartupPage extends StatelessWidget {
  final bool failed;

  const _StartupPage({required this.failed});

  Future<void> _copyLog(BuildContext context) async {
    var message = '暂无可复制的错误日志';
    try {
      final log = await ErrorLog.read();
      if (log.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: log));
        message = '已复制错误日志';
      }
    } catch (_) {
      message = '无法复制错误日志，请重试';
    }
    if (!context.mounted) return;
    showAppSnackBar(ScaffoldMessenger.of(context), message: message);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (failed)
                  const Icon(Icons.error_outline_rounded,
                      color: AppColors.accent, size: 42)
                else
                  const CircularProgressIndicator(
                      color: AppColors.textSecondary),
                const SizedBox(height: 24),
                Semantics(
                  header: true,
                  liveRegion: true,
                  child: Text(failed ? '无法启动播放器' : '正在启动播放器…',
                      textAlign: TextAlign.center, style: AppTypography.title),
                ),
                if (failed) ...[
                  const SizedBox(height: 8),
                  const Text('请关闭应用后重新打开 BiliBeats。',
                      textAlign: TextAlign.center,
                      style: AppTypography.bodyMedium),
                  const SizedBox(height: 12),
                  TextButton.icon(
                    onPressed: () => _copyLog(context),
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    label: const Text('复制错误日志'),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

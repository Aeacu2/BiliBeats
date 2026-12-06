import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/app_services.dart';
import '../services/audio_folder.dart';
import '../services/audio_player_handler.dart';
import '../services/bili_account.dart';
import '../services/background_protection.dart';
import '../services/error_log.dart';
import '../services/import_download_queue.dart';
import '../services/library_transfer.dart';
import '../services/local_songs.dart';
import '../services/track_naming.dart';
import '../theme/app_theme.dart';
import '../utils/snack.dart';
import '../widgets/bili_account_sheet.dart';
import '../widgets/download_management_sheet.dart';
import '../widgets/quality_upgrade_sheet.dart';
import '../widgets/sheet.dart';

class SettingsSheet extends StatefulWidget {
  const SettingsSheet({super.key});

  static Future<void> show(BuildContext context) {
    return showAppSheet<void>(
      context,
      expand: true,
      builder: (_) => const SettingsSheet(),
    );
  }

  @override
  State<SettingsSheet> createState() => _SettingsSheetState();
}

enum _SettingsOperation { export, import, local }

class _SettingsSheetState extends State<SettingsSheet>
    with WidgetsBindingObserver {
  bool? _protected;
  _SettingsOperation? _operation;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
    unawaited(BiliAccountStore.ensureLoaded());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// The exemption is granted in a system dialog; re-read on return.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (!BackgroundProtection.supported) return;
    final enabled = await BackgroundProtection.isEnabled();
    if (mounted) setState(() => _protected = enabled);
  }

  Future<void> _runOperation(
    _SettingsOperation operation,
    Future<void> Function() action,
    String failure,
  ) async {
    if (_operation != null) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    setState(() => _operation = operation);
    try {
      await action();
    } catch (error, stack) {
      ErrorLog.record(error, stack, context: 'Settings.${operation.name}');
      if (mounted) {
        showAppToast(context, message: failure);
      } else if (messenger != null && messenger.mounted) {
        showAppSnackBar(messenger, message: failure);
      }
    } finally {
      if (mounted) setState(() => _operation = null);
    }
  }

  bool get _isCurrent => ModalRoute.of(context)?.isCurrent == true;

  Future<void> _export() => _runOperation(
        _SettingsOperation.export,
        () async {
          final snapshot = await LibraryTransfer.snapshot();
          if (!mounted || !_isCurrent) return;
          if (snapshot.tracks.isEmpty) {
            showAppToast(context, message: '没有可导出的在线歌曲');
            return;
          }
          final text = await compute(LibraryTransfer.encode, snapshot);
          if (!mounted || !_isCurrent) return;
          await Clipboard.setData(ClipboardData(text: text));
          if (mounted && _isCurrent) {
            showAppToast(context,
                message: '已复制 ${snapshot.tracks.length} 首，在另一台设备上导入');
          }
        },
        '无法复制资料库，请重试',
      );

  Future<void> _import() => _runOperation(
        _SettingsOperation.import,
        () async {
          final pasted = await Clipboard.getData(Clipboard.kTextPlain);
          if (!mounted || !_isCurrent) return;
          final snapshot =
              await compute(LibraryTransfer.decode, pasted?.text ?? '');
          if (!mounted || !_isCurrent) return;
          if (snapshot == null || snapshot.tracks.isEmpty) {
            showAppToast(context, message: '剪贴板里没有可导入的 BiliBeats 资料库');
            return;
          }
          final confirmed = await showAppSheet<bool>(
            context,
            builder: (_) => _ImportConfirm(snapshot: snapshot),
          );
          if (confirmed != true || !mounted) return;
          final messenger = ScaffoldMessenger.of(context);
          final result = await LibraryTransfer.import(snapshot);
          final message = [
            if (result.playlists > 0) '已合并 ${result.playlists} 个歌单',
            if (result.queued > 0) '${result.queued} 首已加入下载队列',
            if (result.queued == 0)
              result.present == snapshot.tracks.length
                  ? '歌曲已在资料库中'
                  : '歌曲已在下载队列中',
          ].join('，');
          if (mounted) {
            showAppToast(context, message: message);
            if (_isCurrent && ImportDownloadQueue.status.value.pending > 0) {
              unawaited(DownloadManagementSheet.show(context));
            }
          } else if (messenger.mounted) {
            showAppSnackBar(messenger, message: message);
          }
        },
        '无法导入资料库，请检查可用存储空间后重试',
      );

  Future<void> _importLocal() => _runOperation(
        _SettingsOperation.local,
        () async {
          final result = await LocalSongs.pick();
          if (!mounted || !_isCurrent) return;
          if (result == null) {
            showAppToast(context, message: '没有可以选择文件的应用');
            return;
          }
          final added = result.added.length;
          final message = [
            if (added > 0) '已导入 $added 首',
            if (result.existing.isNotEmpty) '${result.existing.length} 首已在资料库中',
            if (result.failed > 0) '${result.failed} 个文件无法导入',
          ].join('，');
          if (message.isNotEmpty) showAppToast(context, message: message);
        },
        '无法导入音频文件，请重试',
      );

  Future<void> _clearHistory() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清除搜索记录？'),
        content: const Text('此设备上的近期搜索词将被删除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清除', style: TextStyle(color: AppColors.danger)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await AppServices.instance.onlineSearch.clearHistory();
      if (mounted) showAppToast(context, message: '已清除搜索记录');
    } catch (error, stack) {
      ErrorLog.record(error, stack, context: 'Settings.clearHistory');
      if (mounted) showAppToast(context, message: '无法清除搜索记录，请重试');
    }
  }

  Future<void> _copyErrors() async {
    try {
      await ErrorLog.copyAndClear(
        (text) => Clipboard.setData(ClipboardData(text: text)),
      );
      if (mounted) showAppToast(context, message: '已复制，可粘贴到反馈中');
    } catch (error, stack) {
      ErrorLog.record(error, stack, context: 'Settings.copyErrors');
      if (mounted) showAppToast(context, message: '无法复制错误日志，请重试');
    }
  }

  Future<void> _openAudioFolder() async {
    if (await AudioFolder.open() || !mounted) return;
    if (Platform.isAndroid) {
      showAppToast(context, message: '在系统「文件」App 的侧栏中打开 BiliBeats');
      return;
    }
    try {
      final folder = await AudioFolder.path;
      if (mounted) showAppToast(context, message: '音频目录：$folder');
    } catch (error, stack) {
      ErrorLog.record(error, stack, context: 'Settings.openAudioFolder');
      if (mounted) showAppToast(context, message: '无法打开音频文件夹，请重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    final handler = AppServices.instance.handler;
    final available = _operation == null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetTitle(
          '设置',
          trailing: IconButton(
            tooltip: '关闭设置',
            icon: const Icon(Icons.close_rounded),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ),
        Expanded(
          child: ListView(
            primary: false,
            padding: EdgeInsets.zero,
            children: [
              _SettingsGroup(
                children: [
                  ValueListenableBuilder<int>(
                    valueListenable: BiliAccountStore.changes,
                    builder: (context, revision, child) {
                      final account = BiliAccountStore.current.value;
                      return _SettingAction(
                        icon: Icons.account_circle_outlined,
                        label: '哔哩哔哩账号',
                        detail: account == null
                            ? (BiliAccountStore.expired
                                ? '登录已失效 · 重新登录'
                                : '未登录 · 登录后可同步收藏夹')
                            : (account.name.isEmpty ? '已登录' : account.name),
                        onTap: () => unawaited(BiliAccountSheet.show(context)),
                      );
                    },
                  ),
                ],
              ),
              _SettingsGroup(
                title: '播放',
                children: [
                  _AppVolume(handler: handler),
                  ValueListenableBuilder<bool>(
                    valueListenable: handler.normalizeVolume,
                    builder: (context, on, _) => _Toggle(
                      icon: Icons.graphic_eq_rounded,
                      label: '音量均衡',
                      detail: '缩小歌曲之间的响度差异',
                      value: on,
                      onChanged: handler.setNormalizeVolume,
                    ),
                  ),
                  _Toggle(
                    icon: Icons.auto_awesome_outlined,
                    label: '自动匹配歌曲信息',
                    detail: '为在线歌曲补充歌名和歌手',
                    value: TrackNaming.enabled,
                    onChanged: (on) async {
                      await TrackNaming.setEnabled(on);
                      if (mounted) setState(() {});
                    },
                  ),
                  if (BackgroundProtection.supported)
                    _SettingAction(
                      icon: Icons.shield_moon_outlined,
                      label: '后台播放保护',
                      detail: switch (_protected) {
                        true => '已开启',
                        false => '允许系统在后台保留播放',
                        null => '正在检查权限',
                      },
                      trailing: _protected == true
                          ? const Icon(Icons.check_rounded,
                              color: AppColors.success)
                          : null,
                      onTap: _protected == false
                          ? () => unawaited(BackgroundProtection.request())
                          : null,
                    ),
                ],
              ),
              _SettingsGroup(
                title: '下载与存储',
                children: [
                  _SettingAction(
                    icon: Icons.download_rounded,
                    label: '下载管理',
                    detail: '查看下载进度、重试与释放空间',
                    onTap: () =>
                        unawaited(DownloadManagementSheet.show(context)),
                  ),
                  _SettingAction(
                    icon: Icons.high_quality_rounded,
                    label: '检查更新音质',
                    onTap: () => unawaited(QualityUpgradeSheet.show(context)),
                  ),
                  if (AudioFolder.supported)
                    _SettingAction(
                      icon: Icons.folder_open_rounded,
                      label: Platform.isAndroid ? '音频文件' : '音频存储文件夹',
                      onTap: _openAudioFolder,
                    ),
                ],
              ),
              _SettingsGroup(
                title: '资料库迁移',
                children: [
                  _SettingAction(
                    icon: Icons.ios_share_rounded,
                    label: '导出资料库',
                    detail: '复制在线歌曲和歌单到剪贴板',
                    busy: _operation == _SettingsOperation.export,
                    onTap: available ? _export : null,
                  ),
                  _SettingAction(
                    icon: Icons.content_paste_go_rounded,
                    label: '导入资料库',
                    detail: '从剪贴板导入并下载歌曲',
                    busy: _operation == _SettingsOperation.import,
                    onTap: available ? _import : null,
                  ),
                  if (LocalSongs.supported)
                    _SettingAction(
                      icon: Icons.audio_file_outlined,
                      label: '导入本地歌曲',
                      busy: _operation == _SettingsOperation.local,
                      onTap: available ? _importLocal : null,
                    ),
                ],
              ),
              _SettingsGroup(
                title: '隐私与反馈',
                children: [
                  _SettingAction(
                    icon: Icons.history_rounded,
                    label: '清除搜索记录',
                    onTap: _clearHistory,
                  ),
                  ValueListenableBuilder<bool>(
                    valueListenable: ErrorLog.hasEntries,
                    builder: (context, any, _) => !any
                        ? const SizedBox.shrink()
                        : _SettingAction(
                            icon: Icons.bug_report_outlined,
                            label: '复制错误日志',
                            onTap: _copyErrors,
                          ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ],
    );
  }
}

class _SettingsGroup extends StatelessWidget {
  const _SettingsGroup({required this.children, this.title});

  final String? title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title case final title?)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
              child: Semantics(
                header: true,
                child: Text(title,
                    style: AppTypography.bodyMedium.copyWith(
                      color: AppColors.textSecondary,
                      fontWeight: FontWeight.w700,
                    )),
              ),
            ),
          Material(
            color: AppColors.surfaceRaised,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.lg),
              side: const BorderSide(color: AppColors.hairline),
            ),
            child: Column(children: children),
          ),
        ],
      ),
    );
  }
}

class _SettingsIcon extends StatelessWidget {
  const _SettingsIcon(this.icon);

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Icon(icon, color: AppColors.indigo, size: 22);
  }
}

class _SettingAction extends StatelessWidget {
  const _SettingAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.detail,
    this.trailing,
    this.busy = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final String? detail;
  final Widget? trailing;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      minTileHeight: 48,
      minVerticalPadding: 7,
      minLeadingWidth: 24,
      horizontalTitleGap: 12,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14),
      leading: _SettingsIcon(icon),
      title: Text(label, style: AppTypography.body),
      subtitle:
          detail == null ? null : Text(detail!, style: AppTypography.caption),
      trailing: busy
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(
                  strokeWidth: 2, semanticsLabel: '正在处理'),
            )
          : trailing ??
              (onTap == null
                  ? null
                  : const Icon(Icons.chevron_right_rounded,
                      color: AppColors.textFaint)),
      onTap: onTap,
    );
  }
}

class _ImportConfirm extends StatelessWidget {
  final LibrarySnapshot snapshot;

  const _ImportConfirm({required this.snapshot});

  @override
  Widget build(BuildContext context) {
    final lists = snapshot.playlists.where((p) => !p.favorites).length;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SheetTitle('导入资料库'),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '${snapshot.tracks.length} 首歌曲${lists == 0 ? '' : ' · $lists 个歌单'}',
                style: AppTypography.headline,
              ),
              const SizedBox(height: 5),
              const Text('歌单会合并到资料库，缺少的歌曲会加入下载队列。',
                  style: AppTypography.bodyMedium),
              const SizedBox(height: 16),
              PrimaryButton(
                label: '导入',
                icon: Icons.download_rounded,
                onPressed: () => Navigator.of(context).pop(true),
              ),
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('取消'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The app's own volume, over the level 音量均衡 brings songs to: set once,
/// it holds while other apps move the phone's media volume. Above 0 dB
/// where the platform can boost (Android).
class _AppVolume extends StatelessWidget {
  final BiliBeatsAudioHandler handler;

  const _AppVolume({required this.handler});

  static String _label(double db) {
    if (db == 0) return '标准';
    final size = db.abs().round();
    return db > 0 ? '+$size dB' : '−$size dB';
  }

  @override
  Widget build(BuildContext context) {
    const min = BiliBeatsAudioHandler.minAppGainDb;
    final max = handler.maxAppGainDb;
    return ValueListenableBuilder<double>(
      valueListenable: handler.appGain,
      builder: (context, db, _) => Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
        child: Column(
          children: [
            Row(
              children: [
                const _SettingsIcon(Icons.volume_up_rounded),
                const SizedBox(width: 14),
                const Expanded(child: Text('应用音量', style: AppTypography.body)),
                const SizedBox(width: 8),
                Text(
                  _label(db),
                  style: AppTypography.bodyMedium.copyWith(
                    color: AppColors.indigo,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                activeTrackColor: AppColors.indigo,
                inactiveTrackColor: AppColors.white24,
                thumbColor: AppColors.indigo,
                overlayColor: AppColors.white12,
                tickMarkShape: SliderTickMarkShape.noTickMark,
                showValueIndicator: ShowValueIndicator.never,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              ),
              child: Semantics(
                label: '应用音量',
                child: Slider(
                  value: db,
                  min: min,
                  max: max,
                  // Whole decibels: 标准 is easy to land on again.
                  divisions: (max - min).round(),
                  semanticFormatterCallback: _label,
                  onChanged: (v) =>
                      unawaited(handler.setAppGain(v, save: false)),
                  onChangeEnd: (v) => unawaited(handler.setAppGain(v)),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Toggle extends StatelessWidget {
  final IconData icon;
  final String label;
  final String detail;
  final bool value;
  final ValueChanged<bool> onChanged;

  const _Toggle({
    required this.icon,
    required this.label,
    required this.detail,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return SwitchListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 14),
      minTileHeight: 58,
      secondary: _SettingsIcon(icon),
      title: Text(label, style: AppTypography.body),
      subtitle: Text(detail, style: AppTypography.caption),
      value: value,
      onChanged: onChanged,
    );
  }
}

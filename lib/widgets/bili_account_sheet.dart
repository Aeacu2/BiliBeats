import 'dart:async';

import 'package:flutter/material.dart';

import '../models/track.dart';
import '../screens/bili_login.dart';
import '../services/bili_account.dart';
import '../services/bili_favorites.dart';
import '../services/bilibili_sdk.dart';
import '../services/download_favorites.dart';
import '../theme/app_theme.dart';
import '../utils/snack.dart';
import 'empty_state.dart';
import 'sheet.dart';
import 'song_tile.dart';

class BiliAccountSheet {
  BiliAccountSheet._();

  static Future<void> show(BuildContext context) async {
    await BiliAccountStore.ensureLoaded();
    if (!context.mounted) return;
    final account = BiliAccountStore.current.value;
    if (account == null) return BiliLogin.start(context);
    await showAppSheet<void>(context,
        builder: (_) => _AccountOptions(account: account));
  }

  static Future<void> importFavorites(BuildContext context) async {
    try {
      await BiliAccountStore.ensureLoaded();
      if (!context.mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (BiliAccountStore.current.value == null) {
        await BiliLogin.start(context);
      }
      if (!context.mounted || ModalRoute.of(context)?.isCurrent != true) return;
      final account = BiliAccountStore.current.value;
      if (account != null) {
        await showAppSheet<void>(context,
            expand: true,
            builder: (_) => FavoriteFoldersSheet(account: account));
      }
    } catch (error) {
      debugPrint('Opening Bilibili favorites failed: $error');
      if (context.mounted) showAppToast(context, message: '无法打开 B 站收藏夹，请重试');
    }
  }
}

class _AccountOptions extends StatefulWidget {
  const _AccountOptions({required this.account});
  final BiliAccount account;
  @override
  State<_AccountOptions> createState() => _AccountOptionsState();
}

class _AccountOptionsState extends State<_AccountOptions> {
  late BiliAccount _account = widget.account;
  bool? _history;
  bool _backupBusy = false;
  bool _loggingOut = false;

  @override
  void initState() {
    super.initState();
    BiliAccountStore.current.addListener(_onAccountChanged);
    unawaited(_load());
    // A refused session is expired by the SDK; network trouble keeps it.
    unawaited(BilibiliSdk.accountFor(_account.cookies));
  }

  @override
  void dispose() {
    BiliAccountStore.current.removeListener(_onAccountChanged);
    super.dispose();
  }

  void _onAccountChanged() {
    if (!mounted || _loggingOut) return;
    final current = BiliAccountStore.current.value;
    if (current == null || current.mid != _account.mid) {
      final route = ModalRoute.of(context);
      if (route != null && route.isCurrent) {
        Navigator.of(context).pop();
      } else if (route != null && route.isActive) {
        Navigator.of(context).removeRoute(route);
      }
      return;
    }
    if (!identical(current, _account)) {
      setState(() => _account = current);
    }
  }

  Future<void> _load() async {
    final enabled = await BiliAccountStore.historyEnabled();
    if (mounted) {
      setState(() {
        _history = enabled;
      });
    }
  }

  Future<void> _syncDownloads() async {
    if (_backupBusy) return;
    setState(() => _backupBusy = true);
    try {
      await DownloadFavorites.enable(_account);
      await DownloadFavorites.sync(_account);
      if (mounted) {
        showAppToast(context, message: '下载视频已同步到 B 站收藏夹');
      }
    } catch (e) {
      debugPrint('Download backup sync failed: $e');
      if (mounted) {
        showAppToast(
          context,
          message: e is BiliApiException ? e.message : '同步未完成，请重试',
        );
      }
    } finally {
      if (mounted) setState(() => _backupBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SheetTitle(_account.name.isEmpty ? '哔哩哔哩' : _account.name),
          SheetAction(
              icon: Icons.star_outline_rounded,
              label: '导入 B 站收藏夹',
              onTap: () => BiliAccountSheet.importFavorites(context)),
          SheetAction(
            icon: Icons.cloud_upload_outlined,
            label: _backupBusy ? '正在同步…' : '同步下载记录到 B 站',
            onTap: _backupBusy ? null : _syncDownloads,
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Text('把视频链接收藏到 B 站的「BiliBeats 下载」收藏夹。',
                style: AppTypography.caption),
          ),
          SwitchListTile(
            title: const Text('根据观看历史推荐', style: AppTypography.body),
            value: _history ?? false,
            onChanged: _history == null
                ? null
                : (value) async {
                    setState(() => _history = value);
                    await BiliAccountStore.setHistoryEnabled(_account, value);
                  },
          ),
          SheetAction(
              icon: Icons.logout_rounded,
              label: '退出登录',
              color: AppColors.danger,
              onTap: () async {
                if (!await confirmAction(context,
                    title: '退出哔哩哔哩账号？', confirm: '退出')) {
                  return;
                }
                _loggingOut = true;
                try {
                  await BiliLogin.logOut();
                } finally {
                  _loggingOut = false;
                }
                if (context.mounted) {
                  final route = ModalRoute.of(context);
                  if (route != null && route.isActive) {
                    Navigator.of(context).pop();
                  }
                }
              }),
          const SizedBox(height: 8),
        ],
      );
}

class FavoriteFoldersSheet extends StatefulWidget {
  const FavoriteFoldersSheet({super.key, required this.account});
  final BiliAccount account;
  @override
  State<FavoriteFoldersSheet> createState() => _FavoriteFoldersSheetState();
}

class _FavoriteFoldersSheetState extends State<FavoriteFoldersSheet> {
  late Future<List<({int id, String title, int count})>?> _folders;
  final Set<int> _linked = {};

  @override
  void initState() {
    super.initState();
    _folders = _fetchFolders();
  }

  Future<List<({int id, String title, int count})>?> _fetchFolders() async {
    final folders = await BilibiliSdk.favoriteFolders(widget.account.mid);
    if (folders != null) {
      await _loadLinked(folders);
    }
    return folders;
  }

  Future<void> _loadLinked(
      List<({int id, String title, int count})> folders) async {
    final results = await Future.wait([
      for (final folder in folders)
        BiliFavorites.isLinked(widget.account.mid, folder.id),
    ]);
    if (!mounted) return;
    _linked
      ..clear()
      ..addAll([
        for (var i = 0; i < folders.length; i++)
          if (results[i]) folders[i].id,
      ]);
  }

  @override
  Widget build(BuildContext context) => Column(children: [
        const SheetTitle('导入收藏夹'),
        Expanded(
            child: FutureBuilder<List<({int id, String title, int count})>?>(
          future: _folders,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            final folders = snapshot.data;
            if (folders == null) {
              return EmptyState(
                icon: Icons.cloud_off_outlined,
                title: '收藏夹加载失败',
                action: TextButton(
                  onPressed: () => setState(() {
                    _folders = _fetchFolders();
                  }),
                  child: const Text('重试'),
                ),
              );
            }
            if (folders.isEmpty) {
              return const EmptyState(
                icon: Icons.folder_outlined,
                title: '暂无收藏夹',
              );
            }
            return ListView.builder(
                itemCount: folders.length,
                itemBuilder: (context, i) {
                  final folder = folders[i];
                  final linked = _linked.contains(folder.id);
                  return SheetAction(
                    icon: Icons.folder_outlined,
                    label: folder.title,
                    trailing: Text('${folder.count}${linked ? ' · 已导入' : ''}',
                        style: AppTypography.caption),
                    onTap: folder.count == 0
                        ? null
                        : () async {
                            await showAppSheet<void>(context,
                                expand: true,
                                builder: (_) => FavoriteImportSheet(
                                    account: widget.account,
                                    folderId: folder.id,
                                    folderName: folder.title));
                            if (!mounted) return;
                            await _loadLinked(folders);
                            if (mounted) setState(() {});
                          },
                  );
                });
          },
        )),
      ]);
}

/// No downloads start until the listener accepts the selection. All videos
/// stay visible, including ones the title heuristic did not preselect.
class FavoriteImportSheet extends StatefulWidget {
  const FavoriteImportSheet(
      {super.key,
      required this.account,
      required this.folderId,
      required this.folderName});
  final BiliAccount account;
  final int folderId;
  final String folderName;
  @override
  State<FavoriteImportSheet> createState() => _FavoriteImportSheetState();
}

class _FavoriteImportSheetState extends State<FavoriteImportSheet> {
  late final FavoriteScan _scan = FavoriteScan(widget.folderId, widget.account);
  final Set<String> _selected = {};
  final Map<String, List<Track>> _parts = {};
  final Set<String> _expanding = {};
  bool _loading = true;
  bool _failed = false;
  bool _busy = false;
  bool _download = true;
  bool _recommend = false;

  List<Track> get _choices => [
        for (final t in _scan.tracks) ...(_parts[t.bvid] ?? [t])
      ];

  @override
  void initState() {
    super.initState();
    unawaited(_read());
    unawaited(
        BiliFavorites.usesRecommendations(widget.account.mid, widget.folderId)
            .then((value) {
      if (mounted) setState(() => _recommend = value);
    }));
  }

  @override
  void dispose() {
    _scan.cancelled = true;
    super.dispose();
  }

  Future<void> _read() async {
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      await _scan.read(onProgress: () {
        if (mounted) setState(() {});
      });
      if (!mounted) return;
      _selected
          .addAll(_scan.tracks.where(BiliFavorites.suggest).map((t) => t.id));
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _expand(Track track) async {
    setState(() => _expanding.add(track.bvid));
    try {
      final parts = await BilibiliSdk.fetchVideoInfo(track.bvid);
      if (!mounted) return;
      if (parts.isEmpty) {
        throw const BiliApiException('视频已失效');
      }
      setState(() => _parts[track.bvid] = parts);
    } catch (e) {
      debugPrint('Expand video parts failed: $e');
      if (mounted) {
        showAppToast(
          context,
          message: e is BiliApiException ? e.message : '分P读取失败，请重试',
        );
      }
    } finally {
      if (mounted) setState(() => _expanding.remove(track.bvid));
    }
  }

  Future<void> _accept() async {
    setState(() => _busy = true);
    try {
      final selected = _choices.where((t) => _selected.contains(t.id)).toList();
      final result = await BiliFavorites.importSelection(
          account: widget.account,
          folderId: widget.folderId,
          folderName: widget.folderName,
          tracks: selected,
          recommend: _recommend,
          download: _download);
      if (!mounted) return;
      showAppToast(
        context,
        message: result.queued > 0
            ? '已加入歌单，${result.queued} 首加入下载队列'
            : '已更新歌单「${widget.folderName}」',
      );
      Navigator.pop(context);
    } catch (e) {
      debugPrint('Favorite import failed: $e');
      if (mounted) {
        showAppToast(
          context,
          message: e is BiliApiException ? e.message : '导入失败，请重试或重新登录',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final choices = _choices;
    final count = choices.where((t) => _selected.contains(t.id)).length;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SheetTitle('选择收藏', detail: widget.folderName),
      if (_loading || _failed)
        Expanded(
            child: Center(
                child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_loading) const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text(
                _failed
                    ? '读取中断，已读取 ${_scan.tracks.length} 条'
                    : '已读取 ${_scan.tracks.length} 条',
                style: AppTypography.bodyMedium),
            if (_failed)
              TextButton(onPressed: _read, child: const Text('继续读取')),
          ],
        )))
      else ...[
        Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TextButton(
                      onPressed: _busy
                          ? null
                          : () => setState(() {
                                _selected.addAll(choices.map((t) => t.id));
                              }),
                      child: const Text('全选')),
                  TextButton(
                      onPressed: _busy ? null : () => setState(_selected.clear),
                      child: const Text('清空')),
                ])),
        Expanded(
            child: choices.isEmpty
                ? const EmptyState(
                    icon: Icons.video_library_outlined,
                    title: '没有可导入的视频',
                  )
                : ListView.builder(
                    itemCount: choices.length,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemBuilder: (context, i) {
                      final t = choices[i];
                      void toggle() => setState(() {
                            if (!_selected.add(t.id)) _selected.remove(t.id);
                          });
                      return SongTile(
                        track: t,
                        showActions: false,
                        onTap: _busy ? null : toggle,
                        leading: Checkbox(
                            value: _selected.contains(t.id),
                            onChanged: _busy ? null : (_) => toggle()),
                        trailing: _expanding.contains(t.bvid)
                            ? const SizedBox(
                                width: 48,
                                height: 48,
                                child: Center(
                                    child: SizedBox(
                                        width: 20,
                                        height: 20,
                                        child: CircularProgressIndicator())))
                            : _parts.containsKey(t.bvid)
                                ? const SizedBox(width: 48)
                                : IconButton(
                                    tooltip: '选择分P',
                                    icon: const Icon(Icons.list_rounded),
                                    onPressed: _busy ? null : () => _expand(t)),
                      );
                    })),
        SwitchListTile(
            title: const Text('下载到本机', style: AppTypography.bodyMedium),
            value: _download,
            onChanged:
                _busy ? null : (value) => setState(() => _download = value)),
        SwitchListTile(
            title: const Text('用这个歌单推荐', style: AppTypography.bodyMedium),
            value: _recommend,
            onChanged:
                _busy ? null : (value) => setState(() => _recommend = value)),
        Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
            child: PrimaryButton(
                label:
                    _busy ? '正在加入…' : '${_download ? '下载所选' : '加入歌单'} $count 首',
                onPressed: _busy || count == 0 || _expanding.isNotEmpty
                    ? null
                    : _accept)),
      ],
    ]);
  }
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../models/track.dart';
import '../services/audio_download_service.dart';
import '../services/audio_folder.dart';
import '../services/database_service.dart';
import '../services/download_manager.dart';
import '../services/error_log.dart';
import '../services/import_download_queue.dart';
import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../utils/format.dart';
import '../utils/snack.dart';
import 'delete_download.dart';
import 'empty_state.dart';
import 'sheet.dart';
import 'song_tile.dart';
import 'track_download_button.dart';

/// The active and persistent import queues, and their offline files.
class DownloadManagementSheet extends StatefulWidget {
  const DownloadManagementSheet({super.key});

  static Future<void> show(BuildContext context) {
    return showAppSheet<void>(
      context,
      expand: true,
      builder: (_) => const DownloadManagementSheet(),
    );
  }

  @override
  State<DownloadManagementSheet> createState() =>
      _DownloadManagementSheetState();
}

enum _DownloadOrder { recent, size }

class _DownloadManagementSheetState extends State<DownloadManagementSheet> {
  List<Track> _downloaded = [];
  Map<String, int> _sizes = {};
  List<DownloadTask> _active = [];
  List<FailedDownload> _failed = [];
  StreamSubscription<String>? _dlSub;
  StreamSubscription<void>? _libSub;
  int _refreshSeq = 0;
  bool _loading = true;
  bool _libraryFailed = false;
  _DownloadOrder _order = _DownloadOrder.recent;

  @override
  void initState() {
    super.initState();
    ImportDownloadQueue.status.addListener(_queueChanged);
    _refreshTasks();
    unawaited(_refreshLibrary());
    _dlSub = DownloadManager.instance.updates.listen((_) => _refreshTasks());
    _libSub =
        DatabaseService.libraryUpdateStream.listen((_) => _refreshLibrary());
  }

  void _queueChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    ++_refreshSeq;
    ImportDownloadQueue.status.removeListener(_queueChanged);
    _dlSub?.cancel();
    _libSub?.cancel();
    super.dispose();
  }

  void _refreshTasks() {
    if (!mounted) return;
    final active = DownloadManager.instance.activeTasks;
    final failed = DownloadManager.instance.failedTasks;
    // Each ring subscribes to its own track's progress. The list only needs
    // to rebuild when tracks move between sections or change retry state.
    bool same<T>(List<T> a, List<T> b, Object Function(T) identity) =>
        a.length == b.length &&
        Iterable<int>.generate(a.length)
            .every((index) => identity(a[index]) == identity(b[index]));
    if (same(active, _active, (task) => (task.track.id, task.retrying)) &&
        same(failed, _failed, (failure) => (failure.track.id, failure.error))) {
      return;
    }
    setState(() {
      _active = active;
      _failed = failed;
    });
  }

  Future<void> _refreshLibrary() async {
    final seq = ++_refreshSeq;
    try {
      final downloaded = await DatabaseService.getDownloadedTracks();
      final sizes = await AudioDownloadService.storageBreakdown();
      if (!mounted || seq != _refreshSeq) return;
      setState(() {
        _downloaded = downloaded;
        _sizes = sizes;
        _loading = false;
        _libraryFailed = false;
      });
    } catch (error, stack) {
      ErrorLog.record(error, stack, context: 'DownloadManagement.refresh');
      if (!mounted || seq != _refreshSeq) return;
      setState(() {
        _loading = false;
        _libraryFailed = true;
      });
    }
  }

  Future<void> _cancelImport() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('取消剩余导入？'),
        content: const Text('已经下载的歌曲会留在设备上。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('保留队列'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child:
                const Text('取消导入', style: TextStyle(color: AppColors.danger)),
          ),
        ],
      ),
    );
    if (confirmed == true) await ImportDownloadQueue.cancelAll();
  }

  Future<void> _openFolder() async {
    if (await AudioFolder.open() || !mounted) return;
    showAppToast(
      context,
      message:
          Platform.isAndroid ? '在系统「文件」App 的侧栏中打开 BiliBeats' : '无法打开音频文件夹，请重试',
    );
  }

  Future<void> _openSong(Track track) async {
    if (!await AudioFolder.openSong(track.id) && mounted) {
      showAppToast(context, message: '无法打开音频文件，请检查文件是否仍在设备上');
    }
  }

  @override
  Widget build(BuildContext context) {
    final queue = ImportDownloadQueue.status.value;
    final activeIds = {for (final task in _active) task.track.id};
    final queued = ImportDownloadQueue.queuedTracks
        .where((track) => !activeIds.contains(track.id))
        .toList();
    final queuedIds = {for (final track in queued) track.id};
    final importFailures = {
      for (final track in ImportDownloadQueue.failedTracks) track.id: track
    };
    final failures = [
      for (final failure in _failed)
        if (!queuedIds.contains(failure.track.id) &&
            (importFailures.containsKey(failure.track.id) ||
                !ImportDownloadQueue.contains(failure.track.id)))
          (track: failure.track, error: failure.error),
    ];
    final reportedFailures = {for (final failure in failures) failure.track.id};
    for (final track in importFailures.values) {
      if (!reportedFailures.contains(track.id)) {
        failures.add((track: track, error: '下载失败'));
      }
    }
    final offline =
        _order == _DownloadOrder.recent ? _downloaded : _sortedBySize();
    final totalBytes = _sizes.values.fold<int>(0, (sum, bytes) => sum + bytes);
    final empty = _active.isEmpty &&
        failures.isEmpty &&
        offline.isEmpty &&
        queue.pending == 0;

    return Column(
      children: [
        SheetTitle(
          '下载管理',
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (AudioFolder.supported)
                _icon(
                  tooltip: Platform.isMacOS ? '在 Finder 中打开文件夹' : '音频文件',
                  icon: Icons.folder_open_rounded,
                  onPressed: _openFolder,
                ),
              IconButton(
                tooltip: '关闭下载管理',
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
        ),
        Expanded(
          child: CustomScrollView(
            slivers: [
              if (offline.isNotEmpty)
                SliverToBoxAdapter(
                  child: _StorageSummary(
                    count: offline.length,
                    size: _sizes.isNotEmpty ? formatBytes(totalBytes) : '—',
                  ),
                ),
              if (queue.pending > 0)
                SliverToBoxAdapter(
                    child: _ImportQueueCard(
                        queue: queue, onCancel: _cancelImport)),
              if (_active.isNotEmpty)
                _section(
                  '下载中',
                  _active.length,
                  (context, index) => _activeRow(_active[index]),
                ),
              if (queued.isNotEmpty)
                _section(
                  queue.paused ? '已暂停' : '等待下载',
                  queued.length,
                  (context, index) => _queuedRow(queued[index]),
                ),
              if (failures.isNotEmpty)
                _section(
                  '下载失败',
                  failures.length,
                  (context, index) =>
                      _failedRow(failures[index].track, failures[index].error),
                ),
              if (_libraryFailed)
                SliverToBoxAdapter(
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                    child: OutlinedButton.icon(
                      onPressed: _refreshLibrary,
                      icon: const Icon(Icons.refresh_rounded),
                      label: const Text('无法读取离线歌曲，点击重试'),
                    ),
                  ),
                ),
              if (offline.isNotEmpty)
                _section(
                  '离线歌曲',
                  offline.length,
                  (context, index) => _offlineRow(offline[index]),
                  trailing: PopupMenuButton<_DownloadOrder>(
                    tooltip: '离线歌曲排序',
                    initialValue: _order,
                    onSelected: (order) => setState(() => _order = order),
                    icon: const Icon(Icons.sort_rounded,
                        color: AppColors.textSecondary),
                    itemBuilder: (context) => const [
                      PopupMenuItem(
                          value: _DownloadOrder.recent, child: Text('资料库顺序')),
                      PopupMenuItem(
                          value: _DownloadOrder.size, child: Text('占用空间从大到小')),
                    ],
                  ),
                ),
              if (empty && !_libraryFailed)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: _loading
                      ? const Center(
                          child: CircularProgressIndicator(
                              semanticsLabel: '正在读取离线歌曲'))
                      : const EmptyState(
                          icon: Icons.download_rounded,
                          title: '暂无下载',
                          action: Text(
                            '在歌曲旁点按下载，就可以离线收听。',
                            style: AppTypography.caption,
                            textAlign: TextAlign.center,
                          ),
                        ),
                ),
              const SliverToBoxAdapter(child: SizedBox(height: 16)),
            ],
          ),
        ),
      ],
    );
  }

  List<Track> _sortedBySize() {
    return [..._downloaded]..sort((a, b) {
        final bySize = (_sizes[b.id] ?? 0).compareTo(_sizes[a.id] ?? 0);
        return bySize == 0 ? a.title.compareTo(b.title) : bySize;
      });
  }

  Widget _section(String title, int count, IndexedWidgetBuilder builder,
      {Widget? trailing}) {
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      sliver: SliverMainAxisGroup(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(left: 4, top: 12, bottom: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text('$title · $count',
                          style: AppTypography.headline),
                    ),
                  ),
                  if (trailing != null) trailing,
                ],
              ),
            ),
          ),
          SliverList.builder(itemCount: count, itemBuilder: builder),
        ],
      ),
    );
  }

  Widget _activeRow(DownloadTask task) {
    return SongTile(
      key: ValueKey('active-${task.track.id}'),
      track: task.track,
      detail: task.retrying ? '连接中断，即将自动重试' : null,
      showActions: false,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          TrackDownloadButton(track: task.track, size: 19),
          _icon(
            tooltip: '取消下载',
            icon: Icons.close_rounded,
            onPressed: () => ImportDownloadQueue.cancelTrack(task.track.id),
          ),
        ],
      ),
    );
  }

  Widget _queuedRow(Track track) {
    return SongTile(
      key: ValueKey('queued-${track.id}'),
      track: track,
      showActions: false,
      trailing: _icon(
        tooltip: '取消排队',
        icon: Icons.close_rounded,
        onPressed: () => ImportDownloadQueue.cancelTrack(track.id),
      ),
    );
  }

  Widget _failedRow(Track track, String error) {
    return SongTile(
      key: ValueKey('failed-${track.id}'),
      track: track,
      detail: error.startsWith('无法下载') ? error : null,
      showActions: false,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _icon(
            tooltip: '重试',
            icon: Icons.refresh_rounded,
            color: AppColors.indigo,
            onPressed: () {
              Haptics.light();
              if (ImportDownloadQueue.contains(track.id)) {
                unawaited(ImportDownloadQueue.retryTrack(track.id));
              } else {
                DownloadManager.instance.retryDownload(track.id);
              }
            },
          ),
          _icon(
            tooltip: '忽略',
            icon: Icons.close_rounded,
            onPressed: () {
              unawaited(ImportDownloadQueue.cancelTrack(track.id));
              DownloadManager.instance.dismissFailed(track.id);
            },
          ),
        ],
      ),
    );
  }

  Widget _offlineRow(Track track) {
    final size = _sizes[track.id];
    return SongTile(
      key: ValueKey('done-${track.id}'),
      track: track,
      detail: size == null ? '已保存到设备' : formatBytes(size),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (AudioFolder.supported)
            _icon(
              tooltip: Platform.isMacOS ? '在 Finder 中显示' : '打开文件',
              icon: Icons.folder_open_rounded,
              onPressed: () => _openSong(track),
            ),
          _icon(
            tooltip: track.isLocal ? '删除本地文件' : '删除下载',
            icon: Icons.delete_outline_rounded,
            onPressed: () => deleteDownload(context, track),
          ),
        ],
      ),
    );
  }

  Widget _icon({
    required String tooltip,
    required IconData icon,
    required VoidCallback onPressed,
    Color color = AppColors.textSecondary,
  }) {
    return SizedBox.square(
      dimension: 48,
      child: IconButton(
        tooltip: tooltip,
        padding: EdgeInsets.zero,
        onPressed: onPressed,
        icon: Icon(icon, color: color, size: 21),
      ),
    );
  }
}

class _StorageSummary extends StatelessWidget {
  const _StorageSummary({required this.count, required this.size});

  final int count;
  final String size;

  @override
  Widget build(BuildContext context) {
    return _DownloadCard(
      child: Row(
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: AppColors.indigoSurface,
              borderRadius: BorderRadius.circular(AppRadius.md),
            ),
            child: const Padding(
              padding: EdgeInsets.all(10),
              child: Icon(Icons.storage_rounded,
                  color: AppColors.indigo, size: 22),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('离线存储', style: AppTypography.headline),
                const SizedBox(height: 3),
                Text('$count 首歌曲', style: AppTypography.caption),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              size,
              textAlign: TextAlign.end,
              style: AppTypography.headline.copyWith(
                color: AppColors.indigo,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ImportQueueCard extends StatelessWidget {
  const _ImportQueueCard({required this.queue, required this.onCancel});

  final ImportQueueState queue;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final queueAction = TextButton.styleFrom(foregroundColor: AppColors.indigo);
    final title = queue.paused
        ? '导入已暂停'
        : queue.failed == queue.pending
            ? '导入等待重试'
            : '正在导入资料库';
    final progress = '${queue.completed}/${queue.total} 首已完成';
    return _DownloadCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
              header: true, child: Text(title, style: AppTypography.headline)),
          const SizedBox(height: 4),
          Text(
            '$progress${queue.failed > 0 ? ' · ${queue.failed} 首失败' : ''}',
            style: AppTypography.caption,
          ),
          const SizedBox(height: 12),
          LinearProgressIndicator(
            value: queue.completed / queue.total,
            color: AppColors.indigo,
            backgroundColor: AppColors.white12,
            borderRadius: BorderRadius.circular(AppRadius.pill),
            semanticsLabel: '资料库导入进度',
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 4,
            children: [
              if (queue.paused || queue.failed < queue.pending)
                TextButton.icon(
                  style: queueAction,
                  icon: Icon(queue.paused
                      ? Icons.play_arrow_rounded
                      : Icons.pause_rounded),
                  onPressed: queue.paused
                      ? ImportDownloadQueue.continueDownloads
                      : ImportDownloadQueue.pause,
                  label: Text(queue.paused ? '继续导入' : '暂停导入'),
                ),
              if (queue.failed > 0)
                TextButton.icon(
                  style: queueAction,
                  icon: const Icon(Icons.refresh_rounded),
                  onPressed: ImportDownloadQueue.retryFailed,
                  label: const Text('重试失败项'),
                ),
              TextButton(
                onPressed: onCancel,
                child: const Text('取消剩余导入',
                    style: TextStyle(color: AppColors.textSecondary)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _DownloadCard extends StatelessWidget {
  const _DownloadCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 6, 16, 4),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceRaised,
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: AppColors.hairline),
      ),
      child: child,
    );
  }
}

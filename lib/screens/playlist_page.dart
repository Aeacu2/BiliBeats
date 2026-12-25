import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../app/app_services.dart';
import '../app/playback_actions.dart';
import '../models/playlist.dart';
import '../models/track.dart';
import '../services/database_service.dart';
import '../services/download_manager.dart';
import '../services/import_download_queue.dart';
import '../services/local_search.dart';
import '../state/library_controller.dart';
import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../utils/cover_picker.dart';
import '../utils/snack.dart';
import '../widgets/collection_header.dart';
import '../widgets/docked_player.dart';
import '../widgets/empty_state.dart';
import '../widgets/sheet.dart';
import '../widgets/song_tile.dart';
import '../widgets/track_download_button.dart';
import '../widgets/track_sheet.dart';

/// A playlist (or 收藏) as a full page.
///
/// Reads the playlist live from [LibraryController] by id, so edits made
/// anywhere (the player, a song's sheet) show up here immediately. Swipe a
/// row away to remove it; 编辑 turns on multi-select and reordering.
class PlaylistPage extends StatefulWidget {
  final String playlistId;

  const PlaylistPage({super.key, required this.playlistId});

  static Future<void> open(BuildContext context, String playlistId) {
    FocusManager.instance.primaryFocus?.unfocus();
    return Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlaylistPage(playlistId: playlistId),
    ));
  }

  @override
  State<PlaylistPage> createState() => _PlaylistPageState();
}

class _PlaylistPageState extends State<PlaylistPage> {
  LibraryController get _library => AppServices.instance.library;
  final _downloads = DownloadManager.instance;
  late final _changes =
      Listenable.merge([_library, ImportDownloadQueue.status]);
  StreamSubscription<void>? _downloadChanges;

  bool _editing = false;
  final Set<String> _selected = {};

  /// Rows swiped away whose removal is still being persisted. A dismissed
  /// row must leave the tree immediately.
  final Set<String> _removing = {};
  bool _poppingMissing = false;
  bool _queueing = false;
  bool _removingSelected = false;

  @override
  void initState() {
    super.initState();
    _downloadChanges = _downloads.taskChanges.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    unawaited(_downloadChanges?.cancel());
    super.dispose();
  }

  Playlist? get _playlist {
    for (final p in _library.playlists) {
      if (p.id == widget.playlistId) return p;
    }
    return null;
  }

  bool get _isFavorites => widget.playlistId == Playlist.favoritesId;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _changes,
      builder: (context, _) {
        final playlist = _playlist;
        if (playlist == null) {
          // Deleted elsewhere.
          if (_library.loaded && !_poppingMissing) {
            _poppingMissing = true;
            final navigator = Navigator.of(context);
            final route = ModalRoute.of(context);
            Future.microtask(() {
              if (!mounted || route == null || !route.isActive) return;
              if (navigator.canPop()) {
                if (route.isCurrent) {
                  navigator.pop();
                } else {
                  navigator.removeRoute(route);
                }
              }
            });
          }
          return Scaffold(
            backgroundColor: AppColors.background,
            appBar: AppBar(
              backgroundColor: AppColors.background,
              surfaceTintColor: Colors.transparent,
            ),
          );
        }
        _poppingMissing = false;
        final tracks = [
          for (final t in playlist.tracks)
            if (!_removing.contains(t.id)) t,
        ];
        final playable = _library.playableOf(tracks);
        final pending = ImportDownloadQueue.pendingIds;
        final failed = {
          for (final track in ImportDownloadQueue.failedTracks) track.id
        };
        final paused = ImportDownloadQueue.status.value.paused;
        final missing = [
          for (final track in tracks)
            if (!track.isLocal &&
                !_library.isDownloaded(track.id) &&
                !_downloads.isDownloading(track.id) &&
                !pending.contains(track.id))
              track,
        ];
        final waiting = tracks.any((track) =>
            pending.contains(track.id) && !failed.contains(track.id));
        final canResume = paused && waiting;
        final downloadLabel = _queueing
            ? '正在加入下载队列…'
            : canResume
                ? '继续下载'
                : missing.isNotEmpty
                    ? missing.length == tracks.length
                        ? '下载全部'
                        : '下载剩余 ${missing.length} 首'
                    : null;
        final cover = playlist.coverUrl;

        return PopScope(
          canPop: !_editing,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && _editing) _toggleEditing();
          },
          child: Scaffold(
            backgroundColor: AppColors.background,
            body: Center(
              child: ConstrainedBox(
                constraints:
                    const BoxConstraints(maxWidth: AppLayout.contentWidth),
                child: Column(
                  children: [
                    Expanded(
                      child: CustomScrollView(
                        slivers: [
                          _appBar(playlist, tracks),
                          SliverToBoxAdapter(
                            child: CollectionHeader(
                              title: playlist.name,
                              coverUrl: cover != null && cover.isNotEmpty
                                  ? cover
                                  : (tracks.isNotEmpty
                                      ? tracks.first.coverUrl
                                      : ''),
                              placeholder: _isFavorites
                                  ? Icons.favorite_rounded
                                  : Icons.queue_music_rounded,
                              placeholderColor: _isFavorites
                                  ? AppColors.accent
                                  : AppColors.textMuted,
                              playable: playable,
                              count: tracks.length,
                              showActions: !_editing,
                              downloadLabel: downloadLabel,
                              onDownload: _queueing
                                  ? null
                                  : canResume
                                      ? () => _queueDownloads(null)
                                      : () => _queueDownloads(missing),
                            ),
                          ),
                          if (tracks.isEmpty)
                            SliverToBoxAdapter(
                              child: EmptyState(
                                icon: Icons.library_music_outlined,
                                title: '还没有歌曲',
                                action: _isFavorites
                                    ? null
                                    : TextButton(
                                        onPressed: () => _addSongs(playlist),
                                        child: const Text('添加歌曲',
                                            style: TextStyle(
                                                color: AppColors.accent)),
                                      ),
                              ),
                            )
                          else
                            _list(playlist, tracks, playable, pending, failed,
                                paused),
                          const SliverToBoxAdapter(child: SizedBox(height: 24)),
                        ],
                      ),
                    ),
                    if (_editing)
                      _editBar(playlist, tracks)
                    else
                      const DockedPlayer(),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _appBar(Playlist playlist, List<Track> tracks) {
    return SliverAppBar(
      pinned: true,
      backgroundColor: AppColors.background,
      surfaceTintColor: Colors.transparent,
      leading: _editing
          ? TextButton(
              onPressed: () => setState(() {
                final all = tracks.map((t) => t.id).toSet();
                if (all.isNotEmpty && _selected.containsAll(all)) {
                  _selected.clear();
                } else {
                  _selected
                    ..clear()
                    ..addAll(all);
                }
              }),
              child: const Text('全选'),
            )
          : null,
      leadingWidth: _editing ? 72 : null,
      actions: [
        if (_editing)
          TextButton(
            onPressed: _toggleEditing,
            child: const Text('完成',
                style: TextStyle(
                    color: AppColors.accent, fontWeight: FontWeight.w600)),
          )
        else if (!_isFavorites && tracks.isNotEmpty)
          IconButton(
            tooltip: '添加歌曲',
            onPressed: () => _addSongs(playlist),
            icon: const Icon(Icons.add_rounded, color: AppColors.textSecondary),
          ),
        if (!_editing && (!_isFavorites || tracks.isNotEmpty))
          IconButton(
            tooltip: '更多',
            onPressed: () => _showMenu(playlist),
            icon: const Icon(Icons.more_horiz_rounded,
                color: AppColors.textSecondary),
          ),
        const SizedBox(width: 4),
      ],
    );
  }

  void _showMenu(Playlist playlist) {
    showAppSheet<void>(
      context,
      builder: (sheet) {
        void run(void Function() action) {
          Navigator.pop(sheet);
          action();
        }

        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 4),
            if (!_isFavorites)
              SheetAction(
                icon: Icons.add_rounded,
                label: '添加歌曲',
                onTap: () => run(() => _addSongs(playlist)),
              ),
            if (playlist.tracks.isNotEmpty)
              SheetAction(
                icon: Icons.checklist_rounded,
                label: '编辑',
                onTap: () => run(_toggleEditing),
              ),
            if (!_isFavorites) ...[
              SheetAction(
                icon: Icons.drive_file_rename_outline_rounded,
                label: '重命名',
                onTap: () => run(() => _rename(playlist)),
              ),
              SheetAction(
                icon: Icons.image_outlined,
                label: '更换封面',
                onTap: () => run(() => _pickCover(playlist)),
              ),
              SheetAction(
                icon: Icons.delete_outline_rounded,
                label: '删除歌单',
                color: AppColors.danger,
                onTap: () => run(() => _delete(playlist)),
              ),
            ],
            const SizedBox(height: 8),
          ],
        );
      },
    );
  }

  Widget _list(
    Playlist playlist,
    List<Track> tracks,
    List<Track> playable,
    Set<String> pending,
    Set<String> failed,
    bool paused,
  ) {
    if (_editing) {
      final order = [for (final track in tracks) track.id];
      return SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
        sliver: SliverReorderableList(
          // An external edit may change what the drop index refers to even
          // when the list length stays the same. Cancel that drag.
          key: ValueKey(jsonEncode(order)),
          itemCount: tracks.length,
          onReorderItem: (oldIndex, newIndex) =>
              _reorder(playlist.id, order, oldIndex, newIndex),
          itemBuilder: (context, index) {
            final track = tracks[index];
            final selected = _selected.contains(track.id);
            return Material(
              key: ValueKey(track.id),
              color: AppColors.background,
              // The shape of the row's own ripple, also while it is dragged.
              borderRadius: BorderRadius.circular(AppRadius.md),
              clipBehavior: Clip.antiAlias,
              child: SongTile(
                track: track,
                showActions: false,
                checked: selected,
                onTap: () => setState(() {
                  selected
                      ? _selected.remove(track.id)
                      : _selected.add(track.id);
                }),
                leading: Icon(
                  selected
                      ? Icons.check_circle_rounded
                      : Icons.radio_button_unchecked_rounded,
                  color: selected ? AppColors.accent : AppColors.white24,
                ),
                trailing: ReorderableDragStartListener(
                  index: index,
                  enabled: _removing.isEmpty,
                  child: const SizedBox(
                    width: 48,
                    height: 48,
                    child: Icon(Icons.drag_handle_rounded,
                        color: AppColors.textFaint),
                  ),
                ),
              ),
            );
          },
        ),
      );
    }

    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
      sliver: SliverList.builder(
        itemCount: tracks.length,
        itemBuilder: (context, index) {
          final track = tracks[index];
          final task = _downloads.taskFor(track.id);
          final downloaded = _library.isDownloaded(track.id);
          final queued = pending.contains(track.id);
          String? detail;
          Widget? trailing;
          if (!downloaded) {
            if (task != null) {
              detail = task.retrying ? '连接中断，正在重试' : '下载中';
              trailing = TrackDownloadButton(track: track, size: 22);
            } else if (failed.contains(track.id) ||
                _downloads.isFailed(track.id)) {
              detail = '下载失败';
              trailing = IconButton(
                tooltip: '重试下载',
                icon: const Icon(Icons.refresh_rounded),
                onPressed: () => _retryDownload(track.id),
              );
            } else if (queued) {
              detail = paused ? '下载已暂停' : '等待下载';
              trailing = const SizedBox.square(
                dimension: 48,
                child: Icon(Icons.schedule_rounded, color: AppColors.textFaint),
              );
            }
          }
          return Dismissible(
            key: ValueKey('dismiss-${track.id}'),
            direction: DismissDirection.endToStart,
            background: Container(
              alignment: Alignment.centerRight,
              padding: const EdgeInsets.only(right: 20),
              decoration: BoxDecoration(
                color: AppColors.danger.withValues(alpha: 0.18),
                borderRadius: BorderRadius.circular(AppRadius.md),
              ),
              child: const Icon(Icons.remove_circle_outline_rounded,
                  color: AppColors.danger),
            ),
            onDismissed: (_) => _removeOne(playlist, track),
            child: SongTile(
              track: track,
              queue: playable,
              detail: detail,
              trailing: trailing,
              onTap: () => openTrack(context, track, queue: playable),
            ),
          );
        },
      ),
    );
  }

  Widget _editBar(Playlist playlist, List<Track> tracks) {
    final selectedTracks = [
      for (final t in tracks)
        if (_selected.contains(t.id)) t,
    ];
    final none = selectedTracks.isEmpty;
    final unavailable = none || _removingSelected;
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
        decoration: const BoxDecoration(
          color: AppColors.backgroundElevated,
          border: Border(top: BorderSide(color: AppColors.hairline)),
        ),
        child: Row(
          children: [
            Expanded(
              child: TextButton.icon(
                onPressed: unavailable
                    ? null
                    : () async {
                        final added =
                            await PlaylistPicker.show(context, selectedTracks);
                        if (added && mounted && _editing) _toggleEditing();
                      },
                icon: const Icon(Icons.playlist_add_rounded),
                label: const Text('加入歌单'),
              ),
            ),
            Expanded(
              child: TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: AppColors.danger),
                onPressed: unavailable ? null : () => _removeSelected(playlist),
                icon: const Icon(Icons.remove_circle_outline_rounded),
                label: Text(none ? '移出' : '移出 ${selectedTracks.length} 首'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------------

  void _toggleEditing() {
    Haptics.light();
    setState(() {
      _editing = !_editing;
      _selected.clear();
    });
  }

  Future<void> _queueDownloads(List<Track>? tracks) async {
    if (_queueing) return;
    setState(() => _queueing = true);
    try {
      if (tracks == null) {
        await ImportDownloadQueue.continueDownloads();
      } else {
        final added = await ImportDownloadQueue.enqueueDownloads(tracks);
        if (mounted && added > 0) {
          showAppToast(context, message: '$added 首已加入下载队列');
        }
      }
    } catch (error) {
      debugPrint('Playlist download queue failed: $error');
      if (mounted) showAppToast(context, message: '无法加入下载队列，请重试');
    } finally {
      if (mounted) setState(() => _queueing = false);
    }
  }

  Future<void> _retryDownload(String id) async {
    try {
      if (ImportDownloadQueue.contains(id)) {
        await ImportDownloadQueue.retryTrack(id);
      } else {
        _downloads.retryDownload(id);
      }
    } catch (error) {
      debugPrint('Playlist download retry failed: $error');
      if (mounted) showAppToast(context, message: '无法重试下载');
    }
  }

  Future<void> _reorder(
    String playlistId,
    List<String> order,
    int oldIndex,
    int newIndex,
  ) async {
    if (_removing.isNotEmpty) return;
    Haptics.selection();
    // The target is the row originally at newIndex. Moving forward puts the
    // selected row after it, moving backward puts the selected row before it.
    await DatabaseService.movePlaylistTrack(
      playlistId,
      trackId: order[oldIndex],
      targetId: order[newIndex],
      after: oldIndex < newIndex,
    );
  }

  Future<void> _removeOne(Playlist playlist, Track track) async {
    if (_removing.contains(track.id)) return;
    final visible = [
      for (final t in playlist.tracks)
        if (!_removing.contains(t.id)) t,
    ];
    final index = visible.indexWhere((t) => t.id == track.id);
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _removing.add(track.id));
    try {
      await DatabaseService.removeTrackFromPlaylist(playlist.id, track.id);
    } finally {
      if (mounted) {
        setState(() => _removing.remove(track.id));
      } else {
        _removing.remove(track.id);
      }
    }
    if (!mounted || !messenger.mounted) return;
    // A swipe is easily made by mistake: it can be taken back.
    showAppSnackBar(
      messenger,
      message: '已从「${playlist.name}」移出',
      duration: const Duration(seconds: 4),
      actionLabel: index >= 0 ? '撤销' : null,
      onAction: index >= 0
          ? () =>
              DatabaseService.insertTrackInPlaylist(playlist.id, track, index)
          : null,
    );
  }

  Future<void> _removeSelected(Playlist playlist) async {
    if (_removingSelected) return;
    final selected = [
      for (final (index, track) in playlist.tracks.indexed)
        if (_selected.contains(track.id)) (track: track, index: index),
    ];
    if (selected.isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _removingSelected = true);
    try {
      await DatabaseService.removeTracksFromPlaylist(
          playlist.id, [for (final item in selected) item.track.id]);
      if (!mounted) return;
      setState(() {
        _selected.clear();
        _editing = false;
      });
      showAppSnackBar(
        messenger,
        message: '已从「${playlist.name}」移出 ${selected.length} 首',
        duration: const Duration(seconds: 4),
        actionLabel: '撤销',
        onAction: () =>
            DatabaseService.restorePlaylistTracks(playlist.id, selected),
      );
    } catch (error) {
      debugPrint('Playlist removal failed: $error');
      if (mounted) showAppToast(context, message: '无法移出所选歌曲，请重试');
    } finally {
      if (mounted) setState(() => _removingSelected = false);
    }
  }

  Future<void> _addSongs(Playlist playlist) async {
    final existing = playlist.tracks.map((t) => t.id).toSet();
    final candidates = [
      for (final t in _library.downloaded)
        if (!existing.contains(t.id)) t,
    ];
    if (candidates.isEmpty) {
      showAppSnackBar(ScaffoldMessenger.of(context), message: '没有可添加的歌曲');
      return;
    }
    final picked = await _SongPicker.show(context, candidates);
    if (picked == null || picked.isEmpty) return;
    await DatabaseService.addTracksToPlaylist(playlist.id, picked);
  }

  Future<void> _rename(Playlist playlist) async {
    final name = await promptForText(
      context,
      title: '重命名',
      confirm: '保存',
      initial: playlist.name,
    );
    if (name != null && name != playlist.name) {
      await DatabaseService.renamePlaylist(playlist.id, name);
    }
  }

  Future<void> _pickCover(Playlist playlist) async {
    final path = await pickCoverImage('playlist_${playlist.id}');
    if (path != null) await DatabaseService.setPlaylistCover(playlist.id, path);
  }

  Future<void> _delete(Playlist playlist) async {
    final navigator = Navigator.of(context);
    if (!await confirmAction(
      context,
      title: '删除「${playlist.name}」？',
      message: '歌曲和下载会保留。',
      confirm: '删除',
    )) {
      return;
    }
    if (!mounted) return;
    navigator.pop();
    await DatabaseService.deletePlaylist(playlist.id);
  }
}

/// Multi-select over downloaded songs, for adding to a playlist.
class _SongPicker extends StatefulWidget {
  final List<Track> tracks;

  const _SongPicker({required this.tracks});

  static Future<List<Track>?> show(BuildContext context, List<Track> tracks) {
    return showAppSheet<List<Track>>(
      context,
      expand: true,
      builder: (_) => _SongPicker(tracks: tracks),
    );
  }

  @override
  State<_SongPicker> createState() => _SongPickerState();
}

class _SongPickerState extends State<_SongPicker> {
  final Set<String> _selected = {};
  String _query = '';
  late List<Track> _matches = widget.tracks;

  void _filter(String input) {
    final query = input.trim();
    if (query == _query) return;
    setState(() {
      _query = query;
      _matches = query.isEmpty
          ? widget.tracks
          : LocalSearch.search(widget.tracks, query);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        SheetTitle(
          '添加歌曲',
          trailing: TextButton(
            onPressed: _selected.isEmpty
                ? null
                : () => Navigator.pop(context, [
                      for (final t in widget.tracks)
                        if (_selected.contains(t.id)) t,
                    ]),
            child: Text(
              _selected.isEmpty ? '添加' : '添加 ${_selected.length} 首',
              style: TextStyle(
                color:
                    _selected.isEmpty ? AppColors.textFaint : AppColors.accent,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
          child: TextField(
            onChanged: _filter,
            decoration: const InputDecoration(
              hintText: '搜索歌名或歌手',
              prefixIcon: Icon(Icons.search_rounded),
            ),
          ),
        ),
        Expanded(
          child: _matches.isEmpty
              ? const EmptyState(
                  icon: Icons.search_off_rounded, title: '没有匹配的歌曲')
              : ListView.builder(
                  key: ValueKey(_query),
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: const EdgeInsets.fromLTRB(16, 0, 8, 16),
                  itemExtent: SongTile.extentOf(context),
                  itemCount: _matches.length,
                  itemBuilder: (context, index) {
                    final track = _matches[index];
                    final checked = _selected.contains(track.id);
                    return SongTile(
                      track: track,
                      showActions: false,
                      checked: checked,
                      onTap: () => setState(() {
                        checked
                            ? _selected.remove(track.id)
                            : _selected.add(track.id);
                      }),
                      trailing: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Icon(
                          checked
                              ? Icons.check_circle_rounded
                              : Icons.radio_button_unchecked_rounded,
                          color: checked ? AppColors.accent : AppColors.white24,
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// Asks for a name, creates the playlist and opens it.
Future<void> createAndOpenPlaylist(BuildContext context) async {
  final name = await promptForText(context, title: '新建歌单', confirm: '创建');
  if (name == null) return;
  final created = await DatabaseService.createPlaylist(name);
  if (context.mounted) await PlaylistPage.open(context, created.id);
}

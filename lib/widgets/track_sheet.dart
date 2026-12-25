import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../app/app_services.dart';
import '../models/playlist.dart';
import '../models/track.dart';
import '../screens/artist_page.dart';
import '../services/audio_folder.dart';
import '../services/audio_player_handler.dart' show QueueAddResult;
import '../services/database_service.dart';
import '../services/download_manager.dart';
import '../services/trim_store.dart';
import '../state/library_controller.dart';
import '../theme/app_theme.dart';
import '../theme/haptics.dart';
import '../utils/format.dart';
import '../utils/snack.dart';
import 'cached_cover_image.dart';
import 'delete_download.dart';
import 'save_song.dart';
import 'sheet.dart';
import 'track_info_sheet.dart';
import 'trim_sheet.dart';

/// A song's sheet: what it is, and everything you can do with it.
///
/// Doubles as the preview for songs that are not downloaded yet — the
/// primary action is then 下载并播放, which downloads first and starts the
/// song only once it is on disk (the current song keeps playing meanwhile).
///
/// Opened from the player ([forPlayer]) it drops playback actions.
class TrackSheet extends StatefulWidget {
  final Track track;

  /// The queue 播放 should play within (default: the whole library).
  final List<Track>? queue;
  final bool forPlayer;

  const TrackSheet({
    super.key,
    required this.track,
    this.queue,
    this.forPlayer = false,
  });

  static Future<void> show(
    BuildContext context,
    Track track, {
    List<Track>? queue,
    bool forPlayer = false,
  }) {
    return showAppSheet<void>(
      context,
      builder: (_) =>
          TrackSheet(track: track, queue: queue, forPlayer: forPlayer),
    );
  }

  @override
  State<TrackSheet> createState() => _TrackSheetState();
}

class _TrackSheetState extends State<TrackSheet> {
  LibraryController get _library => AppServices.instance.library;
  final _downloads = DownloadManager.instance;
  late Stream<String> _downloadUpdates = _updatesFor(widget.track.id);
  bool _favBusy = false;

  Stream<String> _updatesFor(String id) =>
      _downloads.updates.where((changedId) => changedId == id);

  @override
  void didUpdateWidget(covariant TrackSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track.id != widget.track.id) {
      _downloadUpdates = _updatesFor(widget.track.id);
    }
  }

  /// Closes the sheet and returns a context that outlives it.
  BuildContext _dismiss() {
    final navigator = Navigator.of(context);
    navigator.pop();
    return navigator.context;
  }

  void _play() {
    Haptics.light();
    final track = _latest();
    final downloaded = _library.isDownloaded(track.id);
    final parent = _dismiss();
    unawaited(
        AppServices.instance.handler.playTrack(track, queue: widget.queue));
    if (!downloaded && parent.mounted) {
      showAppSnackBar(ScaffoldMessenger.of(parent), message: '下载完成后播放');
    }
  }

  void _download() {
    Haptics.light();
    unawaited(_downloads.startDownload(_latest()));
  }

  Future<void> _enqueue({required bool next}) async {
    Haptics.light();
    final track = _latest();
    final downloaded = _library.isDownloaded(track.id);
    final messenger = ScaffoldMessenger.of(_dismiss());
    if (!downloaded) {
      showAppSnackBar(messenger, message: '下载完成后加入播放队列');
    }
    try {
      final result =
          await AppServices.instance.handler.enqueueTrack(track, next: next);
      final message = switch (result) {
        QueueAddResult.added => next ? '已安排在下一首' : '已加入播放队列',
        QueueAddResult.alreadyQueued => '已在播放队列中',
        QueueAddResult.unavailable => '歌曲未就绪，无法加入播放队列',
        QueueAddResult.queueChanged => '播放队列已切换，可重新添加歌曲',
      };
      showAppSnackBar(messenger, message: message);
    } catch (error) {
      debugPrint('Adding to the playback queue failed: $error');
      showAppSnackBar(messenger, message: '无法加入播放队列，请重试');
    }
  }

  Future<void> _toggleFavorite() async {
    if (_favBusy) return;
    _favBusy = true;
    Haptics.light();
    try {
      await DatabaseService.toggleFavorite(_latest());
    } finally {
      _favBusy = false;
    }
  }

  Future<void> _deleteDownload() async {
    await deleteDownload(
      context,
      _latest(),
      onConfirmedLocalDelete: () {
        if (mounted) _dismiss();
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _library,
      builder: (context, _) {
        final track = _latest();
        final downloaded = _library.isDownloaded(track.id);
        final favorite = _library.isFavorite(track.id);
        final artists = LibraryController.artistNamesOf(track);
        final uploader =
            track.rawUploader ?? (track.isNamed ? '' : track.uploader);
        final credit = !downloaded && uploader.isNotEmpty && uploader != 'UP主'
            ? 'UP 主 $uploader'
            : LibraryController.artistOf(track);

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 8, 6),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    child: CachedCoverImage(
                      url: track.coverUrl,
                      width: 56,
                      height: 56,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          track.title,
                          maxLines: downloaded ? 2 : null,
                          overflow: downloaded ? TextOverflow.ellipsis : null,
                          style: AppTypography.headline.copyWith(fontSize: 16),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          credit,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.caption.copyWith(fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: favorite ? '取消收藏' : '收藏',
                    onPressed: _toggleFavorite,
                    icon: Icon(
                      favorite
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      color:
                          favorite ? AppColors.accent : AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            if (!widget.forPlayer || !downloaded)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 20, 8),
                child: _primary(track, downloaded),
              ),
            const SizedBox(height: 4),
            if (!widget.forPlayer && (downloaded || !track.isLocal)) ...[
              SheetAction(
                icon: Icons.playlist_play_rounded,
                label: downloaded ? '下一首播放' : '下载后下一首播放',
                onTap: () => _enqueue(next: true),
              ),
              SheetAction(
                icon: Icons.queue_music_rounded,
                label: downloaded ? '加入队列' : '下载并加入队列',
                onTap: () => _enqueue(next: false),
              ),
            ],
            SheetAction(
              icon: Icons.playlist_add_rounded,
              label: '加入歌单',
              onTap: () {
                final parent = _dismiss();
                PlaylistPicker.show(parent, [track]);
              },
            ),
            if (downloaded)
              for (final artist in artists.take(2))
                if (_library.artistNamed(artist) != null)
                  SheetAction(
                    icon: Icons.person_outline_rounded,
                    label: artist,
                    trailing: const Icon(Icons.chevron_right_rounded,
                        color: AppColors.textFaint),
                    onTap: () {
                      final parent = _dismiss();
                      ArtistPage.open(parent, artist);
                    },
                  ),
            if (downloaded)
              SheetAction(
                icon: Icons.edit_outlined,
                label: '编辑信息',
                onTap: () {
                  final parent = _dismiss();
                  TrackInfoSheet.show(parent, track);
                },
              ),
            if (downloaded)
              ValueListenableBuilder<int>(
                valueListenable: TrimStore.changes,
                builder: (context, _, __) {
                  final trim = TrimStore.of(track.id);
                  return SheetAction(
                    icon: Icons.content_cut_rounded,
                    label: '裁剪',
                    trailing: trim == null
                        ? null
                        : Text(
                            '${formatDuration(trim.start)} – '
                            '${trim.end == null ? '结尾' : formatDuration(trim.end!)}',
                            style: AppTypography.caption),
                    onTap: () {
                      final parent = _dismiss();
                      TrimSheet.show(parent, track);
                    },
                  );
                },
              ),
            if (downloaded && AudioFolder.canSaveSongs)
              SheetAction(
                icon: Icons.save_alt_rounded,
                label: '保存到',
                onTap: () => saveSong(context, track),
              )
            else if (downloaded && AudioFolder.supported)
              SheetAction(
                icon: Icons.folder_open_rounded,
                label: Platform.isMacOS ? '在 Finder 中显示' : '打开文件',
                onTap: () async {
                  final parent = _dismiss();
                  final messenger = ScaffoldMessenger.of(parent);
                  if (await AudioFolder.openSong(track.id)) return;
                  // No app opens the file itself: its folder, then.
                  if (!await AudioFolder.open()) {
                    showAppSnackBar(messenger,
                        message: Platform.isMacOS
                            ? '无法打开音乐文件所在目录'
                            : '在系统「文件」App 的侧栏中打开 BiliBeats');
                  }
                },
              ),
            if (downloaded)
              SheetAction(
                icon: Icons.delete_outline_rounded,
                // An imported song's file is its only copy.
                label: track.isLocal ? '删除歌曲文件' : '删除下载',
                color: AppColors.danger,
                onTap: _deleteDownload,
              ),
            const SizedBox(height: 8),
          ],
        );
      },
    );
  }

  /// The library's copy carries any edits made since the sheet's caller
  /// captured its [Track].
  Track _latest() => _library.downloadedTrack(widget.track.id) ?? widget.track;

  Widget _primary(Track track, bool downloaded) {
    if (downloaded) {
      return PrimaryButton(
        icon: Icons.play_arrow_rounded,
        label: '播放',
        onPressed: _play,
      );
    }
    if (track.isLocal) {
      return const PrimaryButton(label: '文件已删除', onPressed: null);
    }
    return StreamBuilder<String>(
      stream: _downloadUpdates,
      builder: (context, _) {
        final task = _downloads.taskFor(track.id);
        if (task != null) {
          return PrimaryButton(
            label: '${(task.fraction * 100).round()}%',
            onPressed: null,
            progress: task.fraction,
          );
        }
        final play = PrimaryButton(
          icon: Icons.play_arrow_rounded,
          label: '下载并播放',
          onPressed: _play,
        );
        final download = PrimaryButton(
          icon: Icons.download_rounded,
          label: '仅下载',
          secondary: true,
          onPressed: _download,
        );
        return LayoutBuilder(
          builder: (context, constraints) {
            final textSize = MediaQuery.textScalerOf(context)
                .scale(AppTypography.body.fontSize!);
            if (constraints.maxWidth < 2 * (5 * textSize + 52) + 10) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [play, const SizedBox(height: 8), download],
              );
            }
            return Row(children: [
              Expanded(child: play),
              const SizedBox(width: 10),
              Expanded(child: download),
            ]);
          },
        );
      },
    );
  }
}

/// Picks a playlist (or makes one) to add [tracks] to.
class PlaylistPicker extends StatefulWidget {
  final List<Track> tracks;

  const PlaylistPicker({super.key, required this.tracks});

  /// Completes with true when the tracks were added somewhere.
  static Future<bool> show(BuildContext context, List<Track> tracks) async {
    if (tracks.isEmpty) return false;
    final added = await showAppSheet<bool>(
      context,
      builder: (_) => PlaylistPicker(tracks: tracks),
    );
    return added == true;
  }

  @override
  State<PlaylistPicker> createState() => _PlaylistPickerState();
}

class _PlaylistPickerState extends State<PlaylistPicker> {
  bool _busy = false;

  Future<void> _commitAdd(
    ScaffoldMessengerState? messenger,
    Playlist playlist,
  ) async {
    try {
      // Membership never downloads: offline availability is its own action.
      await DatabaseService.addTracksToPlaylist(playlist.id, widget.tracks);
    } catch (e) {
      debugPrint('Add to playlist failed: $e');
      if (mounted) {
        showAppToast(context, message: '加入歌单失败，请重试');
      } else if (messenger != null && messenger.mounted) {
        showAppSnackBar(messenger, message: '加入歌单失败，请重试');
      }
      return;
    }
    if (mounted) Navigator.pop(context, true);
    if (messenger != null && messenger.mounted) {
      showAppSnackBar(messenger, message: '已加入「${playlist.name}」');
    }
  }

  Future<void> _addTo(Playlist playlist) async {
    if (_busy) return;
    _busy = true;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await _commitAdd(messenger, playlist);
    } finally {
      _busy = false;
    }
  }

  Future<void> _create() async {
    if (_busy) return;
    _busy = true;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final name = await promptForText(context, title: '新建歌单', confirm: '创建');
      if (name == null) return;
      final Playlist created;
      try {
        created = await DatabaseService.createPlaylist(name);
      } catch (e) {
        debugPrint('Create playlist failed: $e');
        if (mounted) {
          showAppToast(context, message: '创建歌单失败，请重试');
        } else if (messenger != null && messenger.mounted) {
          showAppSnackBar(messenger, message: '创建歌单失败，请重试');
        }
        return;
      }
      await _commitAdd(messenger, created);
    } finally {
      _busy = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final library = AppServices.instance.library;
    return ListenableBuilder(
      listenable: library,
      builder: (context, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetTitle(
            '加入歌单',
            detail:
                widget.tracks.length > 1 ? '${widget.tracks.length} 首' : null,
          ),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.5,
            ),
            child: ListView(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              children: [
                SheetAction(
                  icon: Icons.add_rounded,
                  label: '新建歌单',
                  onTap: _create,
                ),
                for (final playlist in library.playlists)
                  SheetAction(
                    icon: playlist.id == Playlist.favoritesId
                        ? Icons.favorite_rounded
                        : Icons.queue_music_rounded,
                    label: playlist.name,
                    trailing: Text('${playlist.tracks.length}',
                        style: AppTypography.caption.copyWith(fontSize: 13)),
                    onTap: () => _addTo(playlist),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}

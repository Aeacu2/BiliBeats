import 'package:flutter/material.dart';

import '../app/app_services.dart';
import '../models/track.dart';
import '../services/audio_player_handler.dart';
import '../theme/app_theme.dart';
import '../utils/snack.dart';
import 'empty_state.dart';
import 'sheet.dart';
import 'song_tile.dart';

/// What the player is queued to play, in play order.
///
/// Rows render [PlaybackQueueSnapshot] exactly as the handler publishes it
/// (itself read from the native player), so the highlighted row is always
/// the song that is actually playing. Tap a row to jump to it.
class PlaybackQueueSheet extends StatefulWidget {
  const PlaybackQueueSheet({super.key});

  static Future<void> show(BuildContext context) {
    return showAppSheet<void>(
      context,
      expand: true,
      builder: (_) => const PlaybackQueueSheet(),
    );
  }

  @override
  State<PlaybackQueueSheet> createState() => _PlaybackQueueSheetState();
}

class _PlaybackQueueSheetState extends State<PlaybackQueueSheet> {
  BiliBeatsAudioHandler get _handler => AppServices.instance.handler;

  // Open at the current song, not the top of a possibly very long queue.
  ScrollController? _scroll;
  bool _editing = false;
  List<Track>? _dragTracks;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final extent = SongTile.extentOf(context);
    final index = _handler.queueSnapshot.currentIndex;
    _scroll ??= ScrollController(
      initialScrollOffset: index > 1 ? (index - 1) * extent : 0,
    );
  }

  @override
  void dispose() {
    _scroll?.dispose();
    super.dispose();
  }

  Future<void> _select(String trackId) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await _handler.selectQueueTrack(trackId);
    } catch (error, stack) {
      debugPrint('Queue selection failed: $error\n$stack');
      if (mounted) {
        showAppToast(context, message: '暂时无法切换，请重试');
      } else if (messenger != null && messenger.mounted) {
        showAppSnackBar(messenger, message: '暂时无法切换，请重试');
      }
    }
  }

  Future<void> _edit(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      debugPrint('Queue edit failed: $error');
      if (mounted) showAppToast(context, message: '无法修改播放队列，请重试');
    }
  }

  void _reorder(List<Track> snapshot, int from, int to) {
    final tracks = _dragTracks ?? snapshot;
    _dragTracks = null;
    if (!_editing ||
        from == to ||
        from < 0 ||
        from >= tracks.length ||
        to < 0 ||
        to >= tracks.length) {
      return;
    }
    _edit(() => _handler.moveQueuedTrack(tracks[from].id, tracks[to].id,
        after: from < to));
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<PlaybackQueueSnapshot>(
      valueListenable: _handler.queueNotifier,
      builder: (context, snapshot, _) {
        return Column(
          children: [
            SheetTitle(
              '播放队列',
              detail: snapshot.tracks.isEmpty
                  ? null
                  : snapshot.currentIndex >= 0
                      ? '${snapshot.currentIndex + 1} / ${snapshot.tracks.length}'
                      : '${snapshot.tracks.length} 首',
              trailing: snapshot.tracks.length > 1 || _editing
                  ? TextButton(
                      onPressed: () => setState(() {
                        _editing = !_editing;
                        _dragTracks = null;
                      }),
                      child: Text(_editing ? '完成' : '编辑队列'),
                    )
                  : null,
            ),
            Expanded(
              child: snapshot.tracks.isEmpty
                  ? const EmptyState(
                      icon: Icons.queue_music_rounded,
                      title: '队列为空',
                    )
                  : ReorderableListView.builder(
                      scrollController: _scroll,
                      buildDefaultDragHandles: false,
                      onReorderStart: (_) => _dragTracks = snapshot.tracks,
                      onReorderItem: (from, to) =>
                          _reorder(snapshot.tracks, from, to),
                      itemExtent: SongTile.extentOf(context),
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                      itemCount: snapshot.tracks.length,
                      itemBuilder: (context, index) {
                        final track = snapshot.tracks[index];
                        final current = index == snapshot.currentIndex;
                        return Semantics(
                          key: ValueKey(track.id),
                          selected: current,
                          child: SongTile(
                            track: track,
                            queue: snapshot.tracks,
                            // Tapping the current song does not restart it.
                            showActions: !_editing,
                            onTap: current || _editing
                                ? null
                                : () => _select(track.id),
                            trailing: current
                                ? const Padding(
                                    padding:
                                        EdgeInsets.symmetric(horizontal: 14),
                                    child: Icon(Icons.graphic_eq_rounded,
                                        color: AppColors.accent, size: 20),
                                  )
                                : _editing
                                    ? Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          IconButton(
                                            tooltip: '移出队列',
                                            icon: const Icon(Icons
                                                .remove_circle_outline_rounded),
                                            onPressed: () => _edit(() =>
                                                _handler.removeQueuedTrack(
                                                    track.id)),
                                          ),
                                          ReorderableDragStartListener(
                                            index: index,
                                            child: const SizedBox.square(
                                              dimension: 48,
                                              child: Icon(
                                                  Icons.drag_handle_rounded),
                                            ),
                                          ),
                                        ],
                                      )
                                    : const SizedBox(width: 8),
                          ),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }
}

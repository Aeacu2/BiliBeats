import 'dart:async';

import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';

import '../app/app_services.dart';
import '../services/document_picker.dart';
import '../services/voice_recorder.dart';
import '../theme/app_theme.dart';
import '../utils/snack.dart';
import 'empty_state.dart';
import 'sheet.dart';

Future<bool> showVoiceRecordingOptions(BuildContext context) async =>
    await showAppSheet<bool>(
      context,
      builder: (context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SheetTitle('跟唱录音'),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: Text(
              '戴上耳机跟唱，麦克风会单独录下你的声音。',
              style:
                  AppTypography.body.copyWith(color: AppColors.textSecondary),
            ),
          ),
          SheetAction(
            icon: Icons.mic_rounded,
            label: '开始录音',
            onTap: () => Navigator.of(context).pop(true),
          ),
          SheetAction(
            icon: Icons.audio_file_outlined,
            label: '我的录音',
            onTap: () => unawaited(VoiceRecordingsSheet.show(context)),
          ),
        ],
      ),
    ) ==
    true;

class VoiceRecordingsSheet extends StatefulWidget {
  const VoiceRecordingsSheet({super.key});

  static Future<void> show(BuildContext context) => showAppSheet<void>(
        context,
        expand: true,
        builder: (context) => const VoiceRecordingsSheet(),
      );

  @override
  State<VoiceRecordingsSheet> createState() => _VoiceRecordingsSheetState();
}

class _VoiceRecordingsSheetState extends State<VoiceRecordingsSheet> {
  final _handler = AppServices.instance.handler;
  late Future<List<VoiceRecording>> _recordings;
  AudioPlayer? _player;
  String? _previewPath;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _recordings = VoiceRecording.list();
    _handler.playingNotifier.addListener(_songPlaybackChanged);
  }

  @override
  void dispose() {
    _handler.playingNotifier.removeListener(_songPlaybackChanged);
    final player = _player;
    if (player != null) unawaited(player.dispose());
    super.dispose();
  }

  void _songPlaybackChanged() {
    final player = _player;
    if (player != null && player.playing && _handler.playingNotifier.value) {
      unawaited(_operate(player.stop, '无法停止试听，请重试'));
    }
  }

  Future<void> _operate(Future<void> Function() action, String failure) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (_) {
      if (mounted) showAppToast(context, message: failure);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _preview(VoiceRecording recording, {required bool playing}) =>
      _operate(() async {
        final player = _player ??= AudioPlayer();
        await player.stop();
        if (playing || !mounted) return;
        await _handler.pause();
        if (!mounted) return;
        await player.setFilePath(recording.file.path);
        if (!mounted || _handler.playingNotifier.value) return;
        setState(() => _previewPath = recording.file.path);
        unawaited(player.play().catchError((Object error) {
          if (mounted) showAppToast(context, message: '无法播放录音，请重试');
        }));
      }, '无法播放录音，请重试');

  Future<void> _export(VoiceRecording recording) => _operate(() async {
        final saved = await DocumentPicker.save(
          recording.file.path,
          mimeType: 'audio/mp4',
        );
        if (saved && mounted) showAppToast(context, message: '已导出录音');
      }, '无法导出录音，请重试');

  Future<void> _delete(VoiceRecording recording) => _operate(() async {
        final confirmed = await confirmAction(
          context,
          title: '删除这段录音？',
          message: recording.title,
          confirm: '删除',
        );
        if (!confirmed || !mounted) return;
        if (_previewPath == recording.file.path) {
          await _player?.stop();
          _previewPath = null;
        }
        await recording.file.delete();
        if (mounted) setState(() => _recordings = VoiceRecording.list());
      }, '无法删除录音，请重试');

  @override
  Widget build(BuildContext context) => Column(
        children: [
          SheetTitle(
            '我的录音',
            trailing: IconButton(
              tooltip: '关闭录音列表',
              icon: const Icon(Icons.close_rounded),
              onPressed: () => Navigator.of(context).pop(),
            ),
          ),
          Expanded(
            child: FutureBuilder<List<VoiceRecording>>(
              future: _recordings,
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return EmptyState(
                    icon: Icons.error_outline_rounded,
                    title: '无法读取录音',
                    action: TextButton(
                      onPressed: () =>
                          setState(() => _recordings = VoiceRecording.list()),
                      child: const Text('重试'),
                    ),
                  );
                }
                if (!snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                final recordings = snapshot.data!;
                if (recordings.isEmpty) {
                  return const EmptyState(
                    icon: Icons.mic_none_rounded,
                    title: '还没有录音',
                  );
                }
                return StreamBuilder<PlayerState>(
                  stream: _player?.playerStateStream,
                  initialData: _player?.playerState,
                  builder: (context, player) => ListView.builder(
                    itemCount: recordings.length,
                    itemBuilder: (context, index) => _row(
                      context,
                      recordings[index],
                      playing: player.data?.playing == true &&
                          player.data?.processingState !=
                              ProcessingState.completed &&
                          _previewPath == recordings[index].file.path,
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      );

  Widget _row(
    BuildContext context,
    VoiceRecording recording, {
    required bool playing,
  }) {
    final localizations = MaterialLocalizations.of(context);
    final date = localizations.formatShortDate(recording.savedAt);
    final time = localizations
        .formatTimeOfDay(TimeOfDay.fromDateTime(recording.savedAt));
    return ListTile(
      title:
          Text(recording.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text('$date · $time'),
      leading: IconButton(
        tooltip: playing ? '停止试听' : '试听录音',
        onPressed: _busy ? null : () => _preview(recording, playing: playing),
        icon: Icon(playing ? Icons.stop_rounded : Icons.play_arrow_rounded),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '导出录音',
            onPressed: _busy ? null : () => _export(recording),
            icon: const Icon(Icons.file_download_outlined),
          ),
          IconButton(
            tooltip: '删除录音',
            onPressed: _busy ? null : () => _delete(recording),
            icon: const Icon(Icons.delete_outline_rounded),
          ),
        ],
      ),
    );
  }
}

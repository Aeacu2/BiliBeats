import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../models/track.dart';
import 'error_log.dart';
import 'store_files.dart';

enum VoiceRecordingPhase { idle, starting, recording, saving }

class VoiceRecording {
  const VoiceRecording(this.file, this.title, this.savedAt);

  final File file;
  final String title;
  final DateTime savedAt;

  static Future<Directory> _folder() async =>
      Directory(await StoreFiles.pathOf('bilibeat_recordings'));

  static Future<List<VoiceRecording>> list() async {
    final folder = await _folder();
    if (!await folder.exists()) return [];
    final recordings = <VoiceRecording>[];
    await for (final file in folder.list(followLinks: false)) {
      if (file is! File) continue;
      final name = file.uri.pathSegments.last;
      final divider = name.indexOf(' ');
      if (name.startsWith('.') || !name.endsWith('.m4a') || divider < 0) {
        continue;
      }
      recordings.add(VoiceRecording(
        file,
        name.substring(divider + 1, name.length - 4),
        await file.lastModified(),
      ));
    }
    recordings.sort((a, b) => b.savedAt.compareTo(a.savedAt));
    return recordings;
  }
}

/// A single foreground microphone take, independent of the music player's
/// output and transport. Native code writes to a staging file until it stops.
class VoiceRecorder extends ChangeNotifier with WidgetsBindingObserver {
  VoiceRecorder._();

  static final instance = VoiceRecorder._();
  static const _channel = MethodChannel('bilibeats/voice_recording');

  static bool get supported =>
      !kIsWeb && Platform.isAndroid && appFlavor == 'beta';

  VoiceRecordingPhase _phase = VoiceRecordingPhase.idle;
  VoiceRecordingPhase get phase => _phase;

  String? _trackId;
  String? get trackId => _trackId;
  String? _notice;
  String? get notice => _notice;

  File? _staged;
  String? _destination;
  bool _stopRequested = false;

  Future<void> start(Track track) async {
    if (_phase != VoiceRecordingPhase.idle) return;
    final binding = WidgetsBinding.instance;
    if (_isBackground(binding.lifecycleState)) return;
    binding.addObserver(this);
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'ended' && call.arguments == _staged?.path) {
        await stop();
      }
    });
    _trackId = track.id;
    _notice = null;
    _setPhase(VoiceRecordingPhase.starting);
    try {
      final allowed = await _channel.invokeMethod<bool>('requestPermission');
      if (_stopRequested) {
        _reset();
        return;
      }
      if (allowed != true) {
        _reset('请在系统设置中允许 BiliBeta 使用麦克风');
        return;
      }

      final folder = await (await VoiceRecording._folder()).create();
      await for (final entry in folder.list(followLinks: false)) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        if (name.startsWith('.') && name.endsWith('.part.m4a')) {
          await _deleteStaging(entry);
        }
      }
      if (_stopRequested) {
        _reset();
        return;
      }
      final stamp = DateTime.now().toIso8601String().replaceAll(':', '-');
      final clean =
          track.title.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
      final title = String.fromCharCodes(clean.runes.take(45)).trim();
      _destination =
          '${folder.path}/$stamp ${title.isEmpty ? '录音' : title}.m4a';
      final staged = _staged = File('${folder.path}/.$stamp.part.m4a');
      await _channel.invokeMethod<void>('start', {'path': staged.path});
    } catch (error, stack) {
      ErrorLog.record(error, stack, context: 'Voice recording start');
      await _deleteStaging(_staged);
      _reset('无法开始录音，请检查麦克风和可用存储空间');
      return;
    }
    _setPhase(VoiceRecordingPhase.recording);
    if (_stopRequested) await stop();
  }

  Future<void> stop() async {
    if (_phase == VoiceRecordingPhase.starting) {
      _stopRequested = true;
      return;
    }
    if (_phase != VoiceRecordingPhase.recording) return;
    _setPhase(VoiceRecordingPhase.saving);
    final staged = _staged!;
    try {
      final usable = await _channel.invokeMethod<bool>('stop');
      if (usable != true || await staged.length() == 0) {
        throw FileSystemException('No audio was recorded', staged.path);
      }
      await staged.rename(_destination!);
      _reset('录音已保存');
    } catch (error, stack) {
      ErrorLog.record(error, stack, context: 'Voice recording save');
      await _deleteStaging(staged);
      _reset('无法保存录音，请重试');
    }
  }

  static Future<void> _deleteStaging(File? file) async {
    if (file == null) return;
    try {
      await file.delete();
    } on FileSystemException catch (_) {}
  }

  static bool _isBackground(AppLifecycleState? state) =>
      state == AppLifecycleState.hidden ||
      state == AppLifecycleState.paused ||
      state == AppLifecycleState.detached;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isBackground(state)) unawaited(stop());
  }

  void _reset([String? notice]) {
    WidgetsBinding.instance.removeObserver(this);
    _channel.setMethodCallHandler(null);
    _trackId = null;
    _staged = null;
    _destination = null;
    _stopRequested = false;
    _notice = notice;
    _setPhase(VoiceRecordingPhase.idle);
  }

  void _setPhase(VoiceRecordingPhase phase) {
    _phase = phase;
    notifyListeners();
  }
}

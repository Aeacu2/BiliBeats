import 'dart:async';
import 'dart:io';

import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/services/voice_recorder.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('bilibeats/voice_recording');
  final recorder = VoiceRecorder.instance;
  const track = Track(
    id: 'voice-test',
    bvid: '',
    cid: 0,
    title: '一首歌/现场.part',
    rawTitle: '一首歌/现场.part',
    uploader: '',
    coverUrl: '',
    duration: 180,
    audioUrl: '',
  );
  late Directory docs;
  var takes = 0;

  setUpAll(() async => docs = await stubDocs('voice_takes'));
  tearDownAll(() => docs.delete(recursive: true));

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('only finalized takes are listed and a new take preserves earlier ones',
      () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'requestPermission':
        case 'stop':
          return true;
        case 'start':
          await File(call.arguments['path'] as String)
              .writeAsBytes([1, 2, ++takes]);
          return null;
        default:
          throw StateError(call.method);
      }
    });

    await recorder.start(track);
    expect(recorder.phase, VoiceRecordingPhase.recording);
    expect(await VoiceRecording.list(), isEmpty);
    await recorder.stop();

    final first = (await VoiceRecording.list()).single;
    expect(first.title, '一首歌_现场.part');
    expect(await first.file.readAsBytes(), [1, 2, 1]);

    await recorder.start(track);
    final stopped = Completer<void>();
    void onChange() {
      if (recorder.phase == VoiceRecordingPhase.idle) stopped.complete();
    }

    recorder.addListener(onChange);
    addTearDown(() => recorder.removeListener(onChange));
    recorder.didChangeAppLifecycleState(AppLifecycleState.hidden);
    await stopped.future;

    expect(await VoiceRecording.list(), hasLength(2));
    expect(await first.file.readAsBytes(), [1, 2, 1]);
  });

  test('leaving the player during the permission prompt cancels capture',
      () async {
    final permission = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (call) {
      expect(call.method, 'requestPermission');
      return permission.future;
    });

    final starting = recorder.start(track);
    expect(recorder.phase, VoiceRecordingPhase.starting);
    await recorder.stop();
    permission.complete(true);
    await starting;

    expect(recorder.phase, VoiceRecordingPhase.idle);
    expect(recorder.notice, isNull);
  });
}

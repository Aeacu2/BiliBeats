import 'package:bilibeats/app/app_services.dart';
import 'package:bilibeats/screens/home_page.dart';
import 'package:bilibeats/services/audio_player_handler.dart';
import 'package:bilibeats/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'fake_audio_player.dart';
import 'player_page_harness.dart' show pumpUntil;

void main() {
  testWidgets('home can retry after the library directory is unavailable',
      (tester) async {
    final docs = (await tester.runAsync(() => stubDocs('load_recovery')))!;
    useHermeticHttp();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    var available = false;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async =>
          available && call.method == 'getApplicationDocumentsDirectory'
              ? docs.path
              : null,
    );
    final handler = BiliBeatsAudioHandler(
        player: FakeAudioPlayer(), manageAudioSession: false);
    AppServices.init(handler);

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.darkTheme,
      home: Scaffold(body: HomePage(onSearch: () {})),
    ));
    await pumpUntil(tester, () => find.text('无法读取资料库').evaluate().isNotEmpty);

    available = true;
    await tester.tap(find.text('重试'));
    await pumpUntil(tester, () => find.text('还没有歌曲').evaluate().isNotEmpty);
    expect(find.text('无法读取资料库'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(handler.dispose);
  });
}

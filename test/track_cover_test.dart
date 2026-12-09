import 'dart:convert';

import 'package:bilibeats/services/audio_player_handler.dart';
import 'package:bilibeats/services/bilibili_sdk.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:bilibeats/services/lyrics_engine.dart';
import 'package:bilibeats/widgets/track_cover_sheet.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'fake_audio_player.dart';
import 'player_page_harness.dart';

void main() {
  late LocalAudioServer server;

  setUpAll(() async {
    await stubDocs('track_cover');
    useHermeticHttp();
    server = await LocalAudioServer.start();
  });

  tearDownAll(() => server.stop());

  testWidgetsWithHttp('cover choices update the player and survive naming',
      (tester) async {
    const video = 'https://i0.hdslb.com/video.jpg';
    const album = 'https://p1.music.126.net/album.jpg';
    final fake = FakeAudioPlayer();
    late BiliBeatsAudioHandler handler;
    await tester.runAsync(() async {
      handler = await startPlaying(server, fake, ['cover'], titles: ['大鱼']);
    });
    final track = handler.currentTrack!;
    BilibiliSdk.requestWith = (url, {cookies}) async {
      if (!Uri.parse(url).path.endsWith('/view')) return null;
      return jsonEncode({
        'code': 0,
        'data': {'bvid': track.bvid, 'title': track.title, 'pic': video},
      });
    };
    LyricsEngine.httpCache = (url, fetch) async {
      if (!Uri.parse(url).path.endsWith('/cloudsearch/pc')) return null;
      Map<String, Object> song(String title, String cover) => {
            'name': title,
            'al': {'picUrl': cover},
            'ar': [
              {'name': '周深'},
            ],
          };
      return jsonEncode({
        'code': 200,
        'result': {
          'songs': [
            song('大鱼 (Live)', album),
            song('大鱼', 'https://p2.music.126.net/album.jpg'),
            song('起风了', 'https://p1.music.126.net/unrelated.jpg'),
          ],
        },
      });
    };
    addTearDown(() {
      BilibiliSdk.requestWith = null;
      LyricsEngine.httpCache = null;
    });

    await pumpPlayer(tester);
    Future<void> openPicker() async {
      await tester.runAsync(() => tester.tap(find.byTooltip('封面选项')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    await openPicker();
    await pumpUntil(tester, () => find.text('大鱼 (Live)').evaluate().isNotEmpty);
    expect(find.text('视频原封面'), findsOneWidget);
    expect(find.text('从相册或文件选择'), findsOneWidget);
    expect(find.text('起风了'), findsNothing);
    expect(find.text('周深'), findsOneWidget);
    await tester.tap(find.text('大鱼 (Live)'));
    await pumpUntil(tester, () => handler.currentTrack?.coverUrl == album);
    expect(handler.currentTrack!.title, track.title);
    expect(handler.currentTrack!.coverEdited, isTrue);

    await tester.pump(const Duration(milliseconds: 400));
    await openPicker();
    await pumpUntil(
        tester, () => find.text('视频原封面').hitTestable().evaluate().isNotEmpty);
    await tester.tap(find.text('视频原封面'));
    await pumpUntil(tester, () => handler.currentTrack?.coverUrl == video);

    await tester.runAsync(() async {
      final named = await DatabaseService.updateTrackMetadata(
        track.copyWith(
          title: '大鱼（正式版）',
          uploader: '周深',
          named: true,
          matcher: 2,
          coverUrl: album,
        ),
      );
      expect(named.title, '大鱼（正式版）');
      expect(named.coverUrl, video);
      expect((await DatabaseService.downloadedTrack(track.id))!.coverEdited,
          isTrue);
      await handler.dispose();
    });
    await tester.pumpWidget(const SizedBox.shrink());
    expect(find.byType(TrackCoverSheet), findsNothing);
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bilibeats/app/app_services.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/screens/search_view.dart';
import 'package:bilibeats/services/audio_player_handler.dart';
import 'package:bilibeats/services/bilibili_sdk.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'fake_audio_player.dart';
import 'player_page_harness.dart' show pumpUntil;

void main() {
  late Directory docs;
  setUpAll(() async {
    docs = await stubDocs('search_pagination');
    addTearDown(() => docs.delete(recursive: true));
    useHermeticHttp();
  });

  testWidgets('general search can advance when the first page fits', (
    tester,
  ) async {
    const query = 'pagination regression';
    final pages = <int>[];
    BilibiliSdk.requestWith = (url, {cookies}) async {
      final uri = Uri.parse(url);
      if (!uri.path.endsWith('/search/all/v2')) return null;
      final page = int.parse(uri.queryParameters['page']!);
      pages.add(page);
      return jsonEncode({
        'code': 0,
        'data': {
          'page': page,
          'numPages': 2,
          'result': [
            {
              'result_type': 'video',
              'data': [
                {'bvid': 'pagination-$page', 'title': 'Result $page'},
              ],
            },
          ],
        },
      });
    };
    addTearDown(() => BilibiliSdk.requestWith = null);

    final handler = (await tester.runAsync(() async {
      final handler = BiliBeatsAudioHandler(
        player: FakeAudioPlayer(),
        manageAudioSession: false,
      );
      AppServices.init(handler);
      await AppServices.instance.library.reload();
      await AppServices.instance.onlineSearch.search(query);
      return handler;
    }))!;
    final text = ValueNotifier(query);
    addTearDown(text.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SearchView(query: text, onSearchOnline: (_) {}),
        ),
      ),
    );

    final scrollable = find.descendant(
      of: find.byType(CustomScrollView),
      matching: find.byType(Scrollable),
    );
    expect(
      tester.state<ScrollableState>(scrollable).position.maxScrollExtent,
      0,
    );
    expect(find.text('Result 1'), findsOneWidget);
    await tester.tap(find.text('加载更多'));
    await pumpUntil(tester, () => find.text('Result 2').evaluate().isNotEmpty);
    expect(AppServices.instance.onlineSearch.reachedEnd, isTrue);
    expect(pages, [1, 2]);
    expect(find.text('加载更多'), findsNothing);
    expect(find.text('Result 1'), findsOneWidget);
    expect(find.text('Result 2'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(handler.dispose);
  });

  testWidgets('typing stays local and an online search failure can retry', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const query = 'retry & regression';
    const launcherChannel = MethodChannel('plugins.flutter.io/url_launcher');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    MethodCall? launch;
    messenger.setMockMethodCallHandler(launcherChannel, (call) async {
      launch = call;
      return true;
    });
    addTearDown(
        () => messenger.setMockMethodCallHandler(launcherChannel, null));
    var searchRequests = 0;
    var fail = true;
    BilibiliSdk.requestWith = (url, {cookies}) async {
      final uri = Uri.parse(url);
      if (!uri.path.endsWith('/search/type') ||
          uri.queryParameters['keyword'] != query) {
        return null;
      }
      searchRequests++;
      return jsonEncode(
        fail
            ? {'code': -500}
            : {
                'code': 0,
                'data': {
                  'result': [
                    {
                      'bvid': 'retry-success',
                      'title': '【Premiere】Recovered result',
                      'author': 'Actual uploader',
                      'duration': '03:16',
                    },
                  ],
                },
              },
      );
    };
    addTearDown(() => BilibiliSdk.requestWith = null);

    final handler = BiliBeatsAudioHandler(
      player: FakeAudioPlayer(),
      manageAudioSession: false,
    );
    AppServices.init(handler);
    final search = AppServices.instance.onlineSearch;
    final text = ValueNotifier('retry');
    addTearDown(text.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(1.5)),
          child: child!,
        ),
        home: Scaffold(
          body: SearchView(query: text, onSearchOnline: search.search),
        ),
      ),
    );

    text.value = query;
    await tester.pump();
    expect(searchRequests, 0);
    expect(find.text('设备上没有匹配的歌曲'), findsOneWidget);

    await tester.tap(find.text('B 站'));
    await pumpUntil(
      tester,
      () => find.text('在线搜索失败').evaluate().isNotEmpty,
    );
    expect(searchRequests, greaterThan(0));
    expect(find.text('没有搜索结果'), findsNothing);
    await tester.tap(find.text('去 B 站搜'));
    await tester.pump();
    expect(launch?.method, 'launch');
    final url = Uri.parse(launch!.arguments['url'] as String);
    expect(url.host, 'search.bilibili.com');
    expect(url.path, '/all');
    expect(url.queryParameters, {'keyword': query});
    expect(launch!.arguments['useWebView'], isFalse);

    fail = false;
    await tester.tap(find.text('重试'));
    await pumpUntil(
      tester,
      () => find.text('【Premiere】Recovered result').evaluate().isNotEmpty,
    );
    expect(find.text('1 个结果'), findsOneWidget);
    expect(find.text('03:16 · UP 主 Actual uploader'), findsOneWidget);
    expect(
        tester.widget<Text>(find.text('【Premiere】Recovered result')).maxLines,
        2);
    expect(find.text('在线搜索失败'), findsNothing);

    BilibiliSdk.requestWith =
        (url, {cookies}) async => '{"code":0,"data":{"result":[]}}';
    unawaited(search.search(query));
    await pumpUntil(
      tester,
      () => find.text('没有搜索结果').evaluate().isNotEmpty,
    );
    expect(find.text('没有搜索结果'), findsOneWidget);
    expect(find.text('粘贴视频链接'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(handler.dispose);
  });

  testWidgets('local search playback queues only the matching songs',
      (tester) async {
    final tracks = [
      for (final title in ['match first', 'other track', 'match second'])
        Track(
          id: title.replaceAll(' ', '_'),
          bvid: 'BVtest',
          cid: 1,
          title: title,
          rawTitle: title,
          uploader: 'artist',
          coverUrl: '',
          duration: 123,
        ),
    ];
    final handler = (await tester.runAsync(() async {
      final audio = Directory('${docs.path}/bilibeat_audio')
        ..createSync(recursive: true);
      for (final track in tracks) {
        File('${audio.path}/audio_${track.id}.m4a').writeAsBytesSync([0]);
        File('${audio.path}/audio_${track.id}.ready').createSync();
      }
      await DatabaseService.saveDownloadedTracks(tracks);
      final handler = BiliBeatsAudioHandler(
          player: FakeAudioPlayer(), manageAudioSession: false);
      AppServices.init(handler);
      await AppServices.instance.library.reload();
      return handler;
    }))!;
    final query = ValueNotifier('match');
    addTearDown(query.dispose);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
      body: SearchView(query: query, onSearchOnline: (_) {}),
    )));
    await tester.tap(find.text('match first'));
    await pumpUntil(tester, () => handler.currentTrack?.id == tracks.first.id);
    expect(
        handler.queueSnapshot.tracks, unorderedEquals([tracks[0], tracks[2]]));
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(handler.dispose);
    await tester.pump(const Duration(seconds: 5));
  });
}

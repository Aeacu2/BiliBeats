import 'package:bilibeats/services/import_download_queue.dart';
// Renders the main screens to PNG, for looking at layout changes without a
// device. Not part of the suite (no `_test` suffix); run it by hand:
//
//   flutter test test/render_screens.dart --update-goldens
//
// Images land in build/screens/. Needs a CJK font at [_cjkFont] (macOS ships
// one; on Linux, WenQuanYi Zen Hei); without it the run is skipped.
// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bilibeats/app/app_services.dart';
import 'package:bilibeats/app/app_shell.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/screens/now_playing_page.dart';
import 'package:bilibeats/services/audio_player_handler.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:bilibeats/services/lyrics_engine.dart';
import 'package:bilibeats/state/library_controller.dart';
import 'package:bilibeats/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'fake_audio_player.dart';
import 'favorite_import_fixture.dart';
import 'player_page_harness.dart' show pumpUntil;
import 'package:bilibeats/services/bili_account.dart';
import 'package:bilibeats/services/bilibili_sdk.dart';
import 'package:bilibeats/widgets/download_management_sheet.dart';

/// The first CJK font found: macOS's, else a common Linux one.
final _cjkFont = [
  '/Library/Fonts/Arial Unicode.ttf',
  '/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc',
].firstWhere((path) => File(path).existsSync(), orElse: () => '');
final _out = '${Directory.current.path}/build/screens';

const _songs = [
  ['大鱼', '周深', '【4K60帧】周深《大鱼》现场 纯享版'],
  ['光年之外', 'G.E.M.邓紫棋', 'G.E.M.邓紫棋【光年之外】MV'],
  ['起风了', '买辣椒也用券', '起风了'],
  ['岁月', '黄绮珊 & 周深', '【声生不息3】 黄绮珊&周深《岁月》'],
  ['孤勇者', '陈奕迅', '陈奕迅 - 孤勇者'],
  ['夜曲', '周杰伦', '周杰伦《夜曲》'],
  ['Lemon', '米津玄師', '米津玄師 - Lemon'],
  ['晴天', '周杰伦', '周杰伦《晴天》'],
  ['不舍', '周深', '周深翻唱《不舍》'],
  ['平凡之路', '朴树', '朴树 - 平凡之路'],
];

/// A soft two-colour gradient standing in for album art.
Future<List<int>> _cover(int i) async {
  const size = 240.0;
  final hue = (i * 47) % 360;
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    const Rect.fromLTWH(0, 0, size, size),
    Paint()
      ..shader = ui.Gradient.linear(Offset.zero, const Offset(size, size), [
        HSLColor.fromAHSL(1, hue.toDouble(), 0.75, 0.6).toColor(),
        HSLColor.fromAHSL(1, (hue + 70) % 360, 0.6, 0.25).toColor(),
      ]),
  );
  final image = await recorder.endRecording().toImage(240, 240);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

Future<void> _loadFonts() async {
  Future<ByteData> bytes(String path) async =>
      ByteData.view(File(path).readAsBytesSync().buffer);
  for (final family in ['Roboto', '.SF Pro Text', '.SF Pro Display']) {
    final loader = FontLoader(family)..addFont(bytes(_cjkFont));
    await loader.load();
  }
  // The SDK's own copy of the icon font (`flutter test` sets FLUTTER_ROOT).
  final icons = FontLoader('MaterialIcons')
    ..addFont(bytes('${Platform.environment['FLUTTER_ROOT']}'
        '/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf'));
  await icons.load();
}

void main({bool accountOnly = false}) {
  if (!File(_cjkFont).existsSync()) {
    print('No CJK font at $_cjkFont; nothing rendered.');
    return;
  }

  late Directory docs;
  late List<Track> tracks;

  setUpAll(() async {
    docs = await stubDocs('shots');
    await BiliAccountStore.ensureLoaded();
    await _loadFonts();
    final audio = Directory('${docs.path}/bilibeat_audio')..createSync();
    final covers = Directory('${docs.path}/covers')..createSync();
    for (var i = 0; i < _songs.length; i++) {
      File('${covers.path}/c$i.png').writeAsBytesSync(await _cover(i));
    }
    tracks = [
      for (var i = 0; i < _songs.length; i++)
        Track(
          id: 'BVs${i}_p1',
          bvid: 'BVs$i',
          cid: 1,
          title: _songs[i][0],
          rawTitle: _songs[i][2],
          uploader: _songs[i][1],
          coverUrl: '${covers.path}/c$i.png',
          duration: 200 + i * 7,
          loudness: -14,
        ),
    ];
    for (final t in tracks) {
      File('${audio.path}/audio_${t.id}.m4a')
          .writeAsBytesSync(List.filled(4096, 1));
      File('${audio.path}/audio_${t.id}.ready').writeAsBytesSync([]);
      File('${audio.path}/audio_${t.id}.json')
          .writeAsStringSync(jsonEncode(t.toMap()));
    }
    File('${docs.path}/bilibeat_downloaded.json')
        .writeAsStringSync(jsonEncode([for (final t in tracks) t.toMap()]));
    File('${docs.path}/bilibeat_recently_played.json').writeAsStringSync(
        jsonEncode([for (final t in tracks.take(6)) t.toMap()]));
    File('${docs.path}/bilibeat_playlists.json').writeAsStringSync(jsonEncode([
      {
        'id': 'favorites',
        'name': '收藏',
        'tracks': [for (final t in tracks.take(4)) t.toMap()],
      },
      {
        'id': 'pl_1',
        'name': '深夜循环',
        'tracks': [for (final t in tracks.skip(3).take(5)) t.toMap()],
      },
      {
        'id': 'pl_2',
        'name': '通勤',
        'tracks': [for (final t in tracks.skip(6)) t.toMap()],
      },
    ]));
    // Loaded here, in real time: the library parse runs in an isolate,
    // which never completes under a widget test's fake clock.
    await DatabaseService.getDownloadedTracks();
  });

  Future<void> settle(WidgetTester tester, [int rounds = 12]) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump(const Duration(milliseconds: 120));
    }
  }

  Future<void> shot(WidgetTester tester, String name) async {
    await settle(tester);
    print('$_out/$name.png');
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('$_out/$name.png'),
    );
  }

  Future<BiliBeatsAudioHandler> boot(WidgetTester tester,
      {bool play = true}) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    tester.view.padding = const FakeViewPadding(top: 141, bottom: 102);
    tester.view.viewPadding = const FakeViewPadding(top: 141, bottom: 102);
    addTearDown(tester.view.reset);

    final fake = FakeAudioPlayer()..positionValue = const Duration(seconds: 72);
    final handler =
        BiliBeatsAudioHandler(player: fake, manageAudioSession: false);
    AppServices.init(handler);
    await tester.runAsync(() async {
      await LibraryController.instance.reload();
      if (play) await handler.playTrack(tracks[0], queue: tracks);
    });
    return handler;
  }

  /// Stops the handler's timers, which a widget test may not leave pending.
  Future<void> finish(
      WidgetTester tester, BiliBeatsAudioHandler handler) async {
    await tester.runAsync(() async {
      await handler.pause();
      await handler.dispose();
    });
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  }

  if (!accountOnly) {
    testWidgets('home lenses', (tester) async {
      final handler = await boot(tester);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.darkTheme.copyWith(
            textTheme:
                AppTheme.darkTheme.textTheme.apply(fontFamily: 'Roboto')),
        debugShowCheckedModeBanner: false,
        home: const AppShell(),
      ));
      await shot(tester, 'home_songs');
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = const FakeViewPadding();
      tester.view.viewPadding = const FakeViewPadding();
      await shot(tester, 'home_desktop');
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      tester.view.padding = const FakeViewPadding(top: 141, bottom: 102);
      tester.view.viewPadding = const FakeViewPadding(top: 141, bottom: 102);
      await settle(tester);
      await tester.tap(find.byTooltip('排序'));
      await shot(tester, 'home_sort');
      await tester.tapAt(const Offset(195, 120));
      await settle(tester);
      await tester.tap(find.text('歌单'));
      await shot(tester, 'home_playlists');
      await tester.tap(find.text('歌手'));
      await shot(tester, 'home_artists');
      await tester.tap(find.byTooltip('设置'));
      await shot(tester, 'settings');
      await tester.tap(find.text('哔哩哔哩账号'));
      await shot(tester, 'login_options');
      var loginCodeAvailable = false;
      BilibiliSdk.requestWith = (url, {cookies}) async {
        if (url.endsWith('/qrcode/generate')) {
          return loginCodeAvailable
              ? '{"code":0,"data":{"url":"https://passport.bilibili.com","qrcode_key":"render"}}'
              : null;
        }
        return '{"code":0,"data":{"code":86101}}';
      };
      addTearDown(() => BilibiliSdk.requestWith = null);
      await tester.tap(find.text('扫码登录'));
      await shot(tester, 'login_error');
      loginCodeAvailable = true;
      await tester.tap(find.text('重试'));
      await shot(tester, 'login_qr');
      Navigator.of(tester.element(find.text('用哔哩哔哩 App 扫码'))).pop();
      await settle(tester);
      BilibiliSdk.requestWith = null;
      await tester.tap(find.text('音质升级'));
      await shot(tester, 'quality_upgrade');
      Navigator.of(tester.element(find.text('音质升级').last)).pop();
      await settle(tester);
      final backup = find.text('文件备份与恢复');
      if (backup.evaluate().isNotEmpty) {
        await tester.tap(backup);
        await shot(tester, 'library_backup');
        Navigator.of(tester.element(find.text('保存备份文件'))).pop();
        await settle(tester);
      }
      await tester.tap(find.text('下载管理'));
      await settle(tester);
      await shot(tester, 'downloads');
      await tester.tap(find.byTooltip('离线歌曲排序'));
      await shot(tester, 'downloads_sort');
      Navigator.of(tester.element(find.text('离线歌曲排序'))).pop();
      await settle(tester);
      await tester.tapAt(const Offset(195, 60));
      await settle(tester);
      await finish(tester, handler);
    });

    testWidgets('player', (tester) async {
      final handler = await boot(tester);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.darkTheme.copyWith(
            textTheme:
                AppTheme.darkTheme.textTheme.apply(fontFamily: 'Roboto')),
        debugShowCheckedModeBanner: false,
        home: const NowPlayingPage(),
      ));
      await shot(tester, 'player');
      await tester.tap(find.byTooltip('睡眠定时'));
      await shot(tester, 'player_sleep_timer');
      Navigator.of(tester.element(find.text('播完本首'))).pop();
      await settle(tester);
      BilibiliSdk.requestWith = (url, {cookies}) async => jsonEncode({
            'code': 0,
            'data': {
              'bvid': tracks.first.bvid,
              'title': tracks.first.title,
              'pic': tracks.first.coverUrl,
            },
          });
      LyricsEngine.httpCache = (url, fetch) async => jsonEncode({
            'code': 200,
            'result': {
              'songs': [
                {
                  'name': '大鱼',
                  'al': {'picUrl': 'https://p1.music.126.net/preview.jpg'},
                  'ar': [
                    {'name': '周深'},
                  ],
                },
              ],
            },
          });
      try {
        await tester.tap(find.byTooltip('封面选项'));
        await shot(tester, 'player_cover_options');
        Navigator.of(tester.element(find.text('封面选项'))).pop();
        await settle(tester);
      } finally {
        BilibiliSdk.requestWith = null;
        LyricsEngine.httpCache = null;
      }
      await tester.tap(find.byTooltip('更多'));
      await shot(tester, 'player_more');
      await tester.tapAt(const Offset(195, 60));
      await settle(tester);
      await tester.tap(find.byTooltip('播放队列'));
      await shot(tester, 'player_queue');
      await tester.tapAt(const Offset(195, 60));
      await settle(tester);
      await tester.tap(find.byTooltip('更多'));
      await settle(tester);
      await tester.tap(find.text('裁剪'));
      await shot(tester, 'player_trim');
      await tester.tapAt(const Offset(195, 60));
      await settle(tester);
      await tester.tap(find.widgetWithText(TextButton, '歌词'));
      await shot(tester, 'player_lyrics');
      await tester.tap(find.text('查找歌词'));
      await shot(tester, 'lyrics_search');
      await tester.tap(find.text('粘贴'));
      await shot(tester, 'lyrics_editor');
      await finish(tester, handler);
    });

    testWidgets('collections and sheets', (tester) async {
      final handler = await boot(tester);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.darkTheme.copyWith(
            textTheme:
                AppTheme.darkTheme.textTheme.apply(fontFamily: 'Roboto')),
        debugShowCheckedModeBanner: false,
        home: const AppShell(),
      ));
      await settle(tester);
      await tester.longPress(find.text('光年之外').last);
      await shot(tester, 'song_sheet');
      await tester.tap(find.text('加入歌单'));
      await shot(tester, 'song_playlist_picker');
      Navigator.of(tester.element(find.text('加入歌单').last)).pop();
      await settle(tester);
      await tester.longPress(find.text('光年之外').last);
      await settle(tester);
      await tester.tap(find.text('编辑信息'));
      await shot(tester, 'song_info');
      await tester.tapAt(const Offset(195, 60));
      await settle(tester);
      await tester.tap(find.text('歌单'));
      await settle(tester);
      await tester.ensureVisible(find.text('深夜循环'));
      await tester.tap(find.text('深夜循环'));
      await shot(tester, 'playlist');
      await tester.tap(find.descendant(
          of: find.byType(SliverAppBar), matching: find.byTooltip('更多')));
      await settle(tester);
      await tester.tap(find.text('编辑'));
      await settle(tester);
      await shot(tester, 'playlist_edit');
      await tester.tap(find.text('完成'));
      await settle(tester);
      await tester.pageBack();
      await settle(tester);
      await tester.tap(find.text('歌手'));
      await settle(tester);
      final artist = find.descendant(
        of: find.byType(SliverGrid),
        matching: find.text('周深'),
      );
      await tester.ensureVisible(artist);
      await tester.tap(artist);
      await shot(tester, 'artist');
      await tester.pageBack();
      await settle(tester);
      await tester.tap(find.byType(TextField).first);
      await tester.enterText(find.byType(TextField).first, '周');
      await shot(tester, 'search');
      BilibiliSdk.requestWith = (url, {cookies}) async => '{"code":-412}';
      addTearDown(() => BilibiliSdk.requestWith = null);
      await tester.enterText(find.byType(TextField).first, 'Taylor Swift');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await pumpUntil(tester, () => AppServices.instance.onlineSearch.failed);
      await shot(tester, 'search_error');
      tester.view.physicalSize = const Size(960, 1890);
      await shot(tester, 'search_error_narrow');
      BilibiliSdk.requestWith =
          (url, {cookies}) async => '{"code":0,"data":{"result":[]}}';
      await tester.tap(find.text('重试'));
      await pumpUntil(tester, () => find.text('没有搜索结果').evaluate().isNotEmpty);
      await shot(tester, 'search_empty');
      await finish(tester, handler);
    });
  }
  if (accountOnly) {
    testWidgets('account import and persistent queue', (tester) async {
      Future<void> operation(Future<void> Function() work) async {
        var done = false;
        Object? failure;
        StackTrace? trace;
        unawaited(work().then((_) {
          done = true;
        }, onError: (Object e, StackTrace st) {
          failure = e;
          trace = st;
          done = true;
        }));
        await pumpUntil(tester, () => done);
        if (failure != null) Error.throwWithStackTrace(failure!, trace!);
      }

      await settle(tester);
      final handler = await boot(tester, play: false);
      BilibiliSdk.requestWith = favoriteImportResponse;
      await settle(tester);
      await operation(() => BiliAccountStore.save(importAccount));
      await tester.pumpWidget(MaterialApp(
          theme: AppTheme.darkTheme.copyWith(
              textTheme:
                  AppTheme.darkTheme.textTheme.apply(fontFamily: 'Roboto')),
          home: const AppShell(),
          debugShowCheckedModeBanner: false));
      await settle(tester);
      await tester.tap(find.byTooltip('设置'));
      await settle(tester);
      await tester.tap(find.text('哔哩哔哩账号'));
      await shot(tester, 'account_options');
      await tester.tap(find.text('导入 B 站收藏夹'));
      await shot(tester, 'favorite_folders');
      await tester.tap(find.text('夜里听'));
      await shot(tester, 'favorite_selection');
      await tester.tap(find.byTooltip('选择分P').first);
      await shot(tester, 'favorite_parts');
      await tester.pumpWidget(const SizedBox());
      await operation(() async {
        await ImportDownloadQueue.cancelAll();
        await ImportDownloadQueue.pause();
        await ImportDownloadQueue.enqueueDownloads(tracks
            .take(5)
            .map((t) => Track.fromMap({...t.toMap(), 'id': 'queue_${t.id}'}))
            .toList());
      });
      await tester.pumpWidget(MaterialApp(
          theme: AppTheme.darkTheme.copyWith(
              textTheme:
                  AppTheme.darkTheme.textTheme.apply(fontFamily: 'Roboto')),
          home: const Scaffold(body: DownloadManagementSheet()),
          debugShowCheckedModeBanner: false));
      await shot(tester, 'import_queue');
      await tester.pumpWidget(const SizedBox());
      await operation(() async {
        await ImportDownloadQueue.cancelAll();
        await BiliAccountStore.logOut();
      });
      BilibiliSdk.requestWith = null;
      await finish(tester, handler);
    });
  }
}

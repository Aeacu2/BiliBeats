import 'dart:convert';
import 'dart:io';

import 'package:bilibeats/app/app_services.dart';
import 'package:bilibeats/app/app_shell.dart';
import 'package:bilibeats/models/lyrics.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/screens/now_playing_page.dart';
import 'package:bilibeats/services/audio_player_handler.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:bilibeats/state/library_controller.dart';
import 'package:bilibeats/state/lyrics_controller.dart';
import 'package:bilibeats/theme/app_theme.dart';
import 'package:bilibeats/widgets/lyrics_view.dart';
import 'package:bilibeats/widgets/mini_player.dart';
import 'package:bilibeats/widgets/song_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'fake_audio_player.dart';

/// Every icon control is touched where it is drawn: its touch area is
/// centred on its glyph and at least 48 pt each way.
///
/// A glyph pushed to one edge of its target (to line it up with a margin)
/// leaves the area that answers mostly on one side of what the finger aims
/// at; on the player that made the end buttons and 收藏 feel unresponsive.
/// Line glyphs up by moving the target, never the glyph within it.
void main() {
  late List<Track> tracks;

  setUpAll(() async {
    final docs = await stubDocs('touch');
    final audio = Directory('${docs.path}/bilibeat_audio')..createSync();
    tracks = [
      for (var i = 0; i < 4; i++)
        Track(
          id: 'BVt${i}_p1',
          bvid: 'BVt$i',
          cid: 1,
          title: 'song $i',
          rawTitle: 'video $i',
          uploader: 'singer $i',
          coverUrl: '',
          duration: 200,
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
    await DatabaseService.getDownloadedTracks();
  });

  Future<BiliBeatsAudioHandler> boot(
    WidgetTester tester,
    Widget home, {
    double width = 390,
    double height = 844,
    double textScale = 1,
  }) async {
    tester.view.physicalSize = Size(width * 3, height * 3);
    tester.view.devicePixelRatio = 3;
    tester.view.padding = const FakeViewPadding(top: 141, bottom: 102);
    addTearDown(tester.view.reset);
    final handler = BiliBeatsAudioHandler(
        player: FakeAudioPlayer(), manageAudioSession: false);
    AppServices.init(handler);
    await tester.runAsync(() async {
      await LibraryController.instance.reload();
      await handler.playTrack(tracks[0], queue: tracks);
    });
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.darkTheme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: home,
    ));
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    return handler;
  }

  Future<void> finish(
      WidgetTester tester, BiliBeatsAudioHandler handler) async {
    await tester.runAsync(() async {
      await handler.pause();
      await handler.dispose();
    });
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  }

  /// Checks each control that carries a tooltip and draws one glyph.
  void expectCentredTargets(WidgetTester tester, {required int atLeast}) {
    var checked = 0;
    for (final element in find.byType(Tooltip).evaluate()) {
      final tooltip = element.widget as Tooltip;
      // An IconButton's tooltip covers its visible 40 pt disc; the area
      // that answers is the whole button, tap-target padding included.
      Element hit = element;
      element.visitAncestorElements((ancestor) {
        if (ancestor.widget is IconButton) {
          hit = ancestor;
          return false;
        }
        return ancestor.widget is! Tooltip &&
            ancestor.depth > element.depth - 16;
      });
      final target = find.byElementPredicate((e) => e == hit);
      final icons =
          find.descendant(of: target, matching: find.byType(Icon)).evaluate();
      if (icons.isEmpty) continue;
      final box = tester.getRect(target);
      final glyph =
          tester.getRect(find.byElementPredicate((e) => e == icons.first));
      final name = tooltip.message;
      expect((box.center - glyph.center).distance, lessThan(1.0),
          reason:
              '「$name」: touch area $box is not centred on its glyph $glyph');
      expect(box.width, greaterThanOrEqualTo(48), reason: '「$name」 width');
      expect(box.height, greaterThanOrEqualTo(48), reason: '「$name」 height');
      checked++;
    }
    expect(checked, greaterThanOrEqualTo(atLeast));
  }

  testWidgets('on the player', (tester) async {
    final handler = await boot(tester, const NowPlayingPage());
    // 收起 · 睡眠定时 · 更多 · 收藏 · play mode · 上一首 · 播放 · 下一首 · 播放队列
    expectCentredTargets(tester, atLeast: 9);
    await finish(tester, handler);
  });

  testWidgets('player controls fit a 320-point window', (tester) async {
    final handler = await boot(tester, const NowPlayingPage(), width: 320);
    expectCentredTargets(tester, atLeast: 9);
    expect(find.text('正在播放'), findsNothing);
    final cover = find.widgetWithText(TextButton, '封面');
    final lyrics = find.widgetWithText(TextButton, '歌词');
    for (final tab in [cover, lyrics]) {
      expect(tester.getSize(tab).width, greaterThanOrEqualTo(48));
      expect(tester.getSize(tab).height, greaterThanOrEqualTo(48));
      expect(tester.getCenter(tab).dy,
          closeTo(tester.getCenter(find.byTooltip('更多')).dy, 1));
    }
    await tester.tap(lyrics);
    await tester.pump();
    expect(find.byTooltip('歌词选项').hitTestable(), findsOneWidget);
    await tester.tap(cover);
    await tester.pump();
    expect(find.byTooltip('歌词选项'), findsNothing);
    expect(tester.takeException(), isNull);
    await finish(tester, handler);
  });

  testWidgets('short player with large text scrolls to playback controls',
      (tester) async {
    final handler = await boot(tester, const NowPlayingPage(),
        width: 320, height: 460, textScale: 2);
    expect(find.byTooltip('睡眠定时').hitTestable(), findsOneWidget);
    expect(find.widgetWithText(TextButton, '封面').hitTestable(), findsOneWidget);
    expect(find.widgetWithText(TextButton, '歌词').hitTestable(), findsOneWidget);
    final play = find.byTooltip('暂停');
    await tester.ensureVisible(play);
    await tester.pump();
    expect(play.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await finish(tester, handler);
  });

  testWidgets('MIX Flip window can open and resize the playing lyrics',
      (tester) async {
    final handler =
        await boot(tester, const AppShell(), width: 809 / 3, height: 1392 / 3);
    await tester.tap(find.descendant(
      of: find.byType(MiniPlayer),
      matching: find.text('song 0'),
    ));
    await tester.pumpAndSettle();

    expectCentredTargets(tester, atLeast: 5);
    for (final tooltip in ['上一首', '暂停', '下一首']) {
      expect(find.byTooltip(tooltip).hitTestable(), findsOneWidget);
    }

    final lyrics = AppServices.instance.lyrics;
    lyrics.state.value = LyricsState.loading;
    await tester.tap(find.widgetWithText(TextButton, '歌词'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('正在查找歌词…').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.runAsync(() => lyrics.choose(
          tracks.first,
          const Lyrics(source: 'user', lines: [
            LyricLine(time: 0, text: 'First test line'),
            LyricLine(time: 10, text: 'Second test line'),
          ]),
        ));
    await tester.pumpAndSettle();
    expect(find.byType(LyricsView).hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('暂停'));
    await tester.pumpAndSettle();
    expect(handler.playingNotifier.value, isFalse);
    const position = Duration(seconds: 12);
    await tester.runAsync(() => handler.seek(position));

    for (final size in [const Size(1224, 2912), const Size(809, 1392)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(find.byType(LyricsView).hitTestable(), findsOneWidget);
      expect(find.byTooltip('播放').hitTestable(), findsOneWidget);
      expect(handler.currentTrack?.id, tracks.first.id);
      expect(handler.position, position);
      expect(tester.takeException(), isNull);
    }
    await finish(tester, handler);
  });

  testWidgets('wide player keeps the cover and controls side by side',
      (tester) async {
    final handler = await boot(tester, const NowPlayingPage(), width: 960);
    final cover = find.byKey(const ValueKey('art'));
    final play = find.byTooltip('暂停');
    expect(tester.getCenter(cover).dx, lessThan(480));
    expect(tester.getCenter(play).dx, greaterThan(480));
    expect(tester.takeException(), isNull);
    await finish(tester, handler);
  });

  testWidgets('home rows and collection grids grow with system text size',
      (tester) async {
    final handler =
        await boot(tester, const AppShell(), width: 320, textScale: 2);
    expect(tester.getSize(find.byType(SongTile).first).height,
        greaterThan(SongTile.extent));
    await tester.tap(find.text('歌单'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('歌手'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);
    await finish(tester, handler);
  });

  testWidgets('the settings switch responds to keyboard activation',
      (tester) async {
    final handler = await boot(tester, const AppShell());
    await tester.tap(find.byTooltip('设置'));
    await tester.pump(const Duration(milliseconds: 500));
    final normalise = find.widgetWithText(SwitchListTile, '音量均衡');
    final initial = handler.normalizeVolume.value;
    final focus = Focus.of(tester.element(find.text('音量均衡')));
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(tester.widget<SwitchListTile>(normalise).value, !initial);
    await finish(tester, handler);
  });

  testWidgets('on the home screen and its mini player', (tester) async {
    final handler = await boot(tester, const AppShell());
    // 设置 · 排序 · each row's 更多 · the mini player's two buttons
    expectCentredTargets(tester, atLeast: 6);

    // A song's sheet.
    await tester.tap(find.byTooltip('更多').first);
    await tester.pump(const Duration(seconds: 1));
    expectCentredTargets(tester, atLeast: 7);
    await tester.tapAt(const Offset(195, 60));
    await tester.pump(const Duration(seconds: 1));

    // Searching: the clear button, the library's matches.
    await tester.tap(find.byType(TextField).first);
    await tester.enterText(find.byType(TextField).first, 'song');
    await tester.pump(const Duration(seconds: 1));
    expect(find.byTooltip('清除'), findsOneWidget);
    expectCentredTargets(tester, atLeast: 2);
    await finish(tester, handler);
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bilibeats/app/app_services.dart';
import 'package:bilibeats/app/app_shell.dart';
import 'package:bilibeats/main.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/services/audio_player_handler.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:bilibeats/state/library_controller.dart';
import 'package:bilibeats/theme/app_theme.dart';
import 'package:bilibeats/theme/motion.dart';
import 'package:bilibeats/utils/snack.dart';
import 'package:bilibeats/widgets/download_management_sheet.dart';
import 'package:bilibeats/widgets/sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'fake_audio_player.dart';
import 'player_page_harness.dart' show pumpUntil;

void main() {
  late List<Track> tracks;

  setUpAll(() async {
    useHermeticHttp();
    final docs = await stubDocs('ui_polish');
    final audio = Directory('${docs.path}/bilibeat_audio')..createSync();
    tracks = [
      for (var i = 0; i < 4; i++)
        Track(
          id: 'BVui${i}_p1',
          bvid: 'BVui$i',
          cid: 1,
          title: 'ui_song_$i',
          rawTitle: 'video $i',
          uploader: 'ui_singer_$i',
          coverUrl: '',
          duration: 200,
        ),
    ];
    for (final (index, t) in tracks.indexed) {
      File('${audio.path}/audio_${t.id}.m4a')
          .writeAsBytesSync(List.filled(4096 * (index + 1), 1));
      File('${audio.path}/audio_${t.id}.ready').writeAsBytesSync([]);
      File('${audio.path}/audio_${t.id}.json')
          .writeAsStringSync(jsonEncode(t.toMap()));
    }
    File('${docs.path}/bilibeat_downloaded.json')
        .writeAsStringSync(jsonEncode([for (final t in tracks) t.toMap()]));
    File('${docs.path}/bilibeat_recently_played.json')
        .writeAsStringSync(jsonEncode([for (final t in tracks) t.toMap()]));
    File('${docs.path}/bilibeat_playlists.json').writeAsStringSync(jsonEncode([
      {
        'id': 'favorites',
        'name': '收藏',
        'tracks': [tracks.first.toMap()],
      },
    ]));
    await DatabaseService.getDownloadedTracks();
  });

  Future<BiliBeatsAudioHandler> boot(
    WidgetTester tester, {
    bool reduceMotion = false,
  }) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    tester.view.padding = const FakeViewPadding(top: 141, bottom: 102);
    addTearDown(tester.view.reset);

    final handler = BiliBeatsAudioHandler(
      player: FakeAudioPlayer(),
      manageAudioSession: false,
    );
    AppServices.init(handler);
    await tester.runAsync(LibraryController.instance.reload);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.darkTheme,
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(390, 844),
          devicePixelRatio: 3,
          padding: const EdgeInsets.only(top: 47, bottom: 34),
          disableAnimations: reduceMotion,
        ),
        child: const AppShell(),
      ),
    ));
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    return handler;
  }

  Future<void> finish(
    WidgetTester tester,
    BiliBeatsAudioHandler handler,
  ) async {
    await tester.runAsync(() async {
      await handler.pause();
      await handler.dispose();
    });
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  }

  Future<Color> pixelAt(
    WidgetTester tester,
    Finder finder,
    Offset globalOffset,
  ) async {
    final element = finder.evaluate().single;
    final box = element.renderObject! as RenderBox;
    final local = box.globalToLocal(globalOffset);
    final image = await captureImage(element);
    try {
      final bytes = (await tester.runAsync(image.toByteData))!;
      final px = local.dx.round().clamp(0, image.width - 1);
      final py = local.dy.round().clamp(0, image.height - 1);
      final i = (py * image.width + px) * 4;
      final r = bytes.getUint8(i);
      final g = bytes.getUint8(i + 1);
      final b = bytes.getUint8(i + 2);
      final a = bytes.getUint8(i + 3);
      return Color.fromARGB(a, r, g, b);
    } finally {
      image.dispose();
    }
  }

  testWidgets('home lens tabs clip press highlight to inset rounded pill',
      (tester) async {
    final handler = await boot(tester);

    for (final label in ['歌曲', '歌单', '歌手']) {
      final inkFinder = find.ancestor(
        of: find.text(label),
        matching: find.byType(InkWell),
      );
      final ink = tester.widget<InkWell>(inkFinder);
      expect(ink.customBorder, isNotNull,
          reason: '$label InkWell must use a rounded pill customBorder');

      final rect = tester.getRect(inkFinder);
      final path = ink.customBorder!.getOuterPath(Offset.zero & rect.size);
      expect(path.contains(const Offset(1, 1)), isFalse,
          reason: '$label highlight path must not fill sharp top-left corner');
      expect(path.contains(Offset(rect.width - 1, rect.height - 1)), isFalse,
          reason:
              '$label highlight path must not fill sharp bottom-right corner');
    }

    // Hold down on each lens tab and verify the outer sharp corners stay
    // AppColors.fieldFill while the rounded inset pill interior lights up.
    for (final label in ['歌曲', '歌单', '歌手']) {
      final tabInk = find.ancestor(
        of: find.text(label),
        matching: find.byType(InkWell),
      );
      final segRect = tester.getRect(tabInk);
      final pillContainer = find.ancestor(
        of: tabInk,
        matching: find.byWidgetPredicate(
          (w) =>
              w is Material &&
              w.shape is StadiumBorder &&
              w.clipBehavior == Clip.antiAlias,
        ),
      );
      expect(pillContainer, findsOneWidget);

      final cornerBefore = await pixelAt(
        tester,
        find.byType(AppShell),
        segRect.topLeft + const Offset(1, 1),
      );
      final innerBefore = await pixelAt(
        tester,
        find.byType(AppShell),
        segRect.topLeft + const Offset(20, 10),
      );

      final gesture = await tester.startGesture(segRect.center);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 220));

      final cornerPressed = await pixelAt(
        tester,
        find.byType(AppShell),
        segRect.topLeft + const Offset(1, 1),
      );
      final innerPressed = await pixelAt(
        tester,
        find.byType(AppShell),
        segRect.topLeft + const Offset(20, 10),
      );

      expect(cornerPressed, equals(cornerBefore),
          reason: '$label sharp outer corner must stay unlit when pressed');
      expect((innerPressed.r * 255).round(),
          greaterThan((innerBefore.r * 255).round()),
          reason: '$label inset rounded pill interior must light up');

      await gesture.up();
      await tester.pumpAndSettle();
    }

    await finish(tester, handler);
  });

  testWidgets('playlist and new-playlist cards highlight inside rounded cover',
      (tester) async {
    final handler = await boot(tester);

    await tester.tap(find.text('歌单'));
    await tester.pumpAndSettle();

    for (final label in ['收藏', '新建歌单']) {
      final cardInk = find.ancestor(
        of: find.text(label),
        matching: find.byType(InkWell),
      );
      final clip = find.descendant(
        of: cardInk,
        matching: find.byType(ClipRRect),
      );
      expect(clip, findsOneWidget);
      final artRect = tester.getRect(clip);

      final cornerBefore = await pixelAt(
        tester,
        find.byType(AppShell),
        artRect.topLeft + const Offset(1, 1),
      );
      final insideBefore = await pixelAt(
        tester,
        find.byType(AppShell),
        artRect.topCenter + const Offset(0, 14),
      );

      final gesture = await tester.startGesture(artRect.center);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 200));

      final cornerPressed = await pixelAt(
        tester,
        find.byType(AppShell),
        artRect.topLeft + const Offset(1, 1),
      );
      final insidePressed = await pixelAt(
        tester,
        find.byType(AppShell),
        artRect.topCenter + const Offset(0, 14),
      );

      expect(cornerPressed, equals(cornerBefore),
          reason: '$label outer corner outside radius must stay dark');
      expect((insidePressed.r * 255).round(),
          greaterThan((insideBefore.r * 255).round()),
          reason: '$label rounded card interior must illuminate on press');

      await gesture.cancel();
      await tester.pumpAndSettle();
    }

    await finish(tester, handler);
  });

  testWidgets('artist card tap highlights inside circle, never a rectangle',
      (tester) async {
    final handler = await boot(tester);

    await tester.tap(find.text('歌手'));
    await tester.pumpAndSettle();

    final artistLabel = find.descendant(
      of: find.byType(SliverGrid),
      matching: find.text('ui_singer_0'),
    );
    expect(artistLabel, findsOneWidget);

    final cardInk = find.ancestor(
      of: artistLabel,
      matching: find.byType(InkWell),
    );
    final clipOval = find.descendant(
      of: cardInk,
      matching: find.byType(ClipOval),
    );
    expect(clipOval, findsOneWidget);
    final artRect = tester.getRect(clipOval);

    final cornerBefore = await pixelAt(
      tester,
      find.byType(AppShell),
      artRect.topLeft + const Offset(2, 2),
    );
    final circleBefore = await pixelAt(
      tester,
      find.byType(AppShell),
      artRect.topCenter + const Offset(0, 12),
    );

    final gesture = await tester.startGesture(artRect.center);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 200));

    final cornerPressed = await pixelAt(
      tester,
      find.byType(AppShell),
      artRect.topLeft + const Offset(2, 2),
    );
    final circlePressed = await pixelAt(
      tester,
      find.byType(AppShell),
      artRect.topCenter + const Offset(0, 12),
    );

    expect(cornerPressed, equals(cornerBefore),
        reason: 'corner outside artist circle must stay dark on press');
    expect((circlePressed.r * 255).round(),
        greaterThan((circleBefore.r * 255).round()),
        reason: 'inside of artist circle must illuminate on press');

    await gesture.cancel();
    await tester.pumpAndSettle();
    await finish(tester, handler);
  });

  testWidgets('search overlay transitions cleanly and restores home state',
      (tester) async {
    final handler = await boot(tester);

    await tester.tap(find.byType(TextField).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('取消'), findsOneWidget);

    // Home is offstage once the search transition finishes.
    expect(find.text('歌曲'), findsNothing);

    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('取消'), findsNothing);
    expect(find.text('歌曲'), findsOneWidget);

    await finish(tester, handler);
  });

  testWidgets('downloads are reachable while idle and search has shortcuts',
      (tester) async {
    final handler = await boot(tester);

    await tester.tap(find.byTooltip('下载管理'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('下载管理'), findsOneWidget);
    Navigator.of(tester.element(find.text('下载管理'))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('取消'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('取消'), findsNothing);
    expect(find.text('歌曲'), findsOneWidget);

    await finish(tester, handler);
  });

  testWidgets('offline sort uses a sheet and can order songs by file size',
      (tester) async {
    final handler = await boot(tester);
    await tester.tap(find.byTooltip('下载管理'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await pumpUntil(
        tester, () => find.text('离线歌曲 · 4 · 40.0 KB').evaluate().isNotEmpty);
    await tester.pumpAndSettle();

    double rowY(int i) => tester
        .getTopLeft(find.descendant(
          of: find.byType(DownloadManagementSheet),
          matching: find.text(tracks[i].title),
        ))
        .dy;
    expect(rowY(0), lessThan(rowY(3)));
    await tester.tap(find.byTooltip('离线歌曲排序'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(SheetTitle, '离线歌曲排序'), findsOneWidget);
    await tester.tap(find.text('占用空间从大到小'));
    await tester.pumpAndSettle();
    expect(rowY(3), lessThan(rowY(0)));

    await finish(tester, handler);
  });

  testWidgets('audio startup failure shows recovery without opening the shell',
      (tester) async {
    final startup = Completer<bool>();
    await tester.pumpWidget(BiliBeatsApp(startup: startup.future));
    expect(find.text('正在启动播放器…'), findsOneWidget);
    expect(find.byType(AppShell), findsNothing);

    startup.complete(false);
    await tester.pumpAndSettle();
    expect(find.text('无法启动播放器'), findsOneWidget);
    expect(find.text('复制错误日志'), findsOneWidget);
    expect(find.byType(AppShell), findsNothing);
  });

  testWidgets('toast animates in and dismisses without leaked timers',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.darkTheme,
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showAppToast(
              context,
              message: '已保存提示',
              duration: const Duration(milliseconds: 500),
            ),
            child: const Text('触发'),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('触发'));
    await tester.pump();
    expect(find.text('已保存提示'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(find.text('已保存提示'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('theme and reduced-motion tokens behave consistently',
      (tester) async {
    expect(AppTheme.darkTheme.highlightColor, AppColors.white10);
    expect(AppTheme.darkTheme.splashColor, AppColors.white12);
    expect(AppTheme.darkTheme.bottomSheetTheme.clipBehavior, Clip.antiAlias);
    expect(AppTheme.darkTheme.dialogTheme.clipBehavior, Clip.antiAlias);

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.darkTheme,
      home: MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: Scaffold(
          body: Builder(
            builder: (context) {
              expect(AppMotion.reduceMotionOf(context), isTrue);
              expect(
                  AppMotion.durationOf(context, AppMotion.base), Duration.zero);
              return PrimaryButton(label: '确定', onPressed: () {});
            },
          ),
        ),
      ),
    ));
    expect(find.text('确定'), findsOneWidget);
  });
}

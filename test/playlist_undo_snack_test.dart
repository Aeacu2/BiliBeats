import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bilibeats/app/app_services.dart';
import 'package:bilibeats/app/app_shell.dart';
import 'package:bilibeats/models/playlist.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/screens/playlist_page.dart';
import 'package:bilibeats/screens/settings_sheet.dart';
import 'package:bilibeats/services/audio_player_handler.dart';
import 'package:bilibeats/services/bili_account.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:bilibeats/services/library_transfer.dart';
import 'package:bilibeats/state/library_controller.dart';
import 'package:bilibeats/theme/app_theme.dart';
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
    final docs = await stubDocs('playlist_undo');
    await BiliAccountStore.ensureLoaded();
    final audio = Directory('${docs.path}/bilibeat_audio')..createSync();
    tracks = [
      for (var i = 0; i < 4; i++)
        Track(
          id: 'BVundo${i}_p1',
          bvid: 'BVundo$i',
          cid: 1,
          title: 'undo_song_$i',
          rawTitle: 'video $i',
          uploader: 'singer_$i',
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
    File('${docs.path}/bilibeat_playlists.json').writeAsStringSync(jsonEncode({
      'schema_version': 1,
      'data': [
        {
          'id': Playlist.favoritesId,
          'name': '收藏',
          'tracks': [for (final t in tracks) t.toMap()],
        },
      ],
    }));
    await DatabaseService.getDownloadedTracks();
    await DatabaseService.getPlaylists();
  });

  Future<void> resetFavorites() async {
    final fav = await DatabaseService.getFavoritesPlaylist();
    final ids = [for (final t in fav.tracks) t.id];
    if (ids.isNotEmpty) {
      await DatabaseService.removeTracksFromPlaylist(Playlist.favoritesId, ids);
    }
    await DatabaseService.addTracksToPlaylist(Playlist.favoritesId, tracks);
    await LibraryController.instance.reload();
  }

  Future<void> settleIO(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<BiliBeatsAudioHandler> boot(WidgetTester tester, Widget home) async {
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
    await tester.pumpWidget(MaterialApp(theme: AppTheme.darkTheme, home: home));
    await settleIO(tester);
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

  testWidgets(
    'swiping off 收藏 shows 撤销, restores at index, and auto-dismisses after 4s',
    (tester) async {
      await tester.runAsync(resetFavorites);
      final handler = await boot(
        tester,
        const PlaylistPage(playlistId: Playlist.favoritesId),
      );

      // Swipe track 1 off 收藏 and do NOT tap 撤销: it must auto-dismiss.
      await tester.drag(
        find.byKey(ValueKey('dismiss-${tracks[1].id}')),
        const Offset(-500, 0),
      );
      await tester.pumpAndSettle();
      await pumpUntil(tester, () => find.text('撤销').evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('已从「收藏」移出'), findsOneWidget);
      expect(find.text('撤销'), findsOneWidget);
      expect(find.text('undo_song_1'), findsNothing);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.text('撤销'), findsNothing);
      expect(find.text('已从「收藏」移出'), findsNothing);
      expect(find.text('undo_song_1'), findsNothing);

      // Now swipe track 2 (at index 1 in [0, 2, 3]) and tap 撤销.
      await tester.drag(
        find.byKey(ValueKey('dismiss-${tracks[2].id}')),
        const Offset(-500, 0),
      );
      await tester.pumpAndSettle();
      await pumpUntil(tester, () => find.text('撤销').evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('undo_song_2'), findsNothing);

      await tester.tap(find.text('撤销'));
      await tester.pump();
      await pumpUntil(
        tester,
        () => find.text('undo_song_2').evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();

      expect(
        LibraryController.instance.favorites!.tracks.map((t) => t.id).toList(),
        [tracks[0].id, tracks[2].id, tracks[3].id],
      );
      expect(find.text('撤销'), findsNothing);

      await finish(tester, handler);
    },
  );

  testWidgets('rapid multi-swipe preserves undo order', (tester) async {
    await tester.runAsync(resetFavorites);
    final handler = await boot(
      tester,
      const PlaylistPage(playlistId: Playlist.favoritesId),
    );

    // Swipe track 0 and immediately swipe track 2 before disk saves finish.
    await tester.drag(
      find.byKey(ValueKey('dismiss-${tracks[0].id}')),
      const Offset(-500, 0),
    );
    await tester.pumpAndSettle();
    await tester.drag(
      find.byKey(ValueKey('dismiss-${tracks[2].id}')),
      const Offset(-500, 0),
    );
    await tester.pumpAndSettle();

    await pumpUntil(tester, () => find.text('撤销').evaluate().isNotEmpty);
    await settleIO(tester);
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text('撤销'), findsOneWidget);
    await tester.tap(find.text('撤销'));
    await tester.pump();
    await pumpUntil(
      tester,
      () => find.text('undo_song_2').evaluate().isNotEmpty,
    );
    await tester.pumpAndSettle();

    expect(
      LibraryController.instance.favorites!.tracks.map((t) => t.id).toList(),
      [tracks[1].id, tracks[2].id, tracks[3].id],
    );

    await finish(tester, handler);
  });

  testWidgets(
    'dismissing SettingsSheet while _export is pending does not pop AppShell',
    (tester) async {
      final exportGate = Completer<void>();
      var exportCalled = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          exportCalled = true;
          await exportGate.future;
          return null;
        }
        return null;
      });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final handler = await boot(
        tester,
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const AppShell()),
              ),
              child: const Text('push_shell'),
            ),
          ),
        ),
      );

      await tester.tap(find.text('push_shell'));
      await tester.pumpAndSettle();
      await settleIO(tester);
      expect(find.byType(AppShell), findsOneWidget);

      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsSheet), findsOneWidget);

      final export = find.text('导出资料库');
      await tester.ensureVisible(export);
      await tester.pumpAndSettle();
      await tester.tap(export);
      await pumpUntil(tester, () => exportCalled);

      // Dismiss the sheet while Clipboard.setData is still pending.
      await tester.tapAt(const Offset(195, 60));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsSheet), findsNothing);
      expect(find.byType(AppShell), findsOneWidget);

      exportGate.complete();
      await tester.pumpAndSettle();

      expect(find.byType(AppShell), findsOneWidget);
      expect(find.text('push_shell'), findsNothing);
      expect(tester.takeException(), isNull);

      await finish(tester, handler);
    },
  );

  testWidgets(
    'dismissing SettingsSheet while _import is pending does not pop AppShell',
    (tester) async {
      final encoded = LibraryTransfer.encode(
        LibrarySnapshot(tracks: tracks, playlists: const []),
      );
      final importGate = Completer<Map<String, dynamic>?>();
      var importCalled = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') {
          importCalled = true;
          return importGate.future;
        }
        return null;
      });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final handler = await boot(
        tester,
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const AppShell()),
              ),
              child: const Text('push_shell'),
            ),
          ),
        ),
      );

      await tester.tap(find.text('push_shell'));
      await tester.pumpAndSettle();
      await settleIO(tester);
      expect(find.byType(AppShell), findsOneWidget);

      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsSheet), findsOneWidget);

      final import = find.text('导入资料库');
      await tester.ensureVisible(import);
      await tester.pumpAndSettle();
      await tester.tap(import);
      await pumpUntil(tester, () => importCalled);

      // Dismiss the sheet while Clipboard.getData is still pending.
      await tester.tapAt(const Offset(195, 60));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsSheet), findsNothing);
      expect(find.byType(AppShell), findsOneWidget);

      importGate.complete(<String, dynamic>{'text': encoded});
      await tester.pumpAndSettle();

      expect(find.byType(AppShell), findsOneWidget);
      expect(find.text('push_shell'), findsNothing);
      expect(find.text('导入'), findsNothing);
      expect(tester.takeException(), isNull);

      await finish(tester, handler);
    },
  );
}

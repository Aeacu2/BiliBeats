import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bilibeats/models/lyrics.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/services/audio_download_service.dart';
import 'package:bilibeats/services/audio_player_handler.dart';
import 'package:bilibeats/services/bili_account.dart';
import 'package:bilibeats/services/error_log.dart';
import 'package:bilibeats/services/lyrics_engine.dart';
import 'package:bilibeats/services/lyrics_store.dart';
import 'package:bilibeats/services/prefs.dart';
import 'package:bilibeats/services/search_history.dart';
import 'package:bilibeats/services/store_files.dart';
import 'package:bilibeats/services/trim_store.dart';
import 'package:bilibeats/state/library_controller.dart';
import 'package:bilibeats/state/lyrics_controller.dart';
import 'package:bilibeats/state/online_search_controller.dart';
import 'package:bilibeats/state/recommendations_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'fake_audio_player.dart';

void main() {
  late Directory docs;
  late LocalAudioServer server;

  setUpAll(() async {
    docs = await stubDocs('review_fixes');
    useRealHttp();
    server = await LocalAudioServer.start();
  });

  tearDownAll(() async {
    LyricsEngine.httpCache = null;
    await server.stop();
  });

  Future<Track> downloaded(String name, {String title = '大鱼'}) async {
    server.serveInstant(name);
    final track = serverTrack(server, name, title: title);
    await AudioDownloadService.ensureDownloaded(track);
    return track;
  }

  group('TrimStore', () {
    test('rejects negative start and inverted or zero-length ranges', () {
      expect(Trim.fromMap({'s': -1}), isNull);
      expect(Trim.fromMap({'s': -10, 'e': 5000}), isNull);
      expect(Trim.fromMap({'s': 1000, 'e': 1000}), isNull);
      expect(Trim.fromMap({'s': 2000, 'e': 1000}), isNull);
      expect(Trim.fromMap({'s': 0}), isNull);
      expect(
        Trim.fromMap({'s': 1000, 'e': 5000}),
        const Trim(
          start: Duration(seconds: 1),
          end: Duration(seconds: 5),
        ),
      );
    });

    test('pre-load clear is not resurrected when disk load finishes', () async {
      await StoreFiles.write('bilibeat_trims.json', {
        'pre-clear': {'s': 5000},
      });
      TrimStore.reset();

      final loading = TrimStore.ensureLoaded();
      final clearing = TrimStore.set('pre-clear', null);
      await Future.wait([loading, clearing]);

      expect(TrimStore.of('pre-clear'), isNull);

      TrimStore.reset();
      await TrimStore.ensureLoaded();
      expect(TrimStore.of('pre-clear'), isNull);
    });

    test('failed write leaves in-memory trims unchanged', () async {
      const keep = Trim(start: Duration(seconds: 3));
      await TrimStore.set('rollback-a', keep);

      final path = '${docs.path}/bilibeat_trims.json';
      final file = File(path);
      if (await file.exists()) await file.delete();
      final blocker = Directory(path);
      await blocker.create();

      try {
        await expectLater(
          TrimStore.set('rollback-a', const Trim(start: Duration(seconds: 9))),
          throwsA(isA<FileSystemException>()),
        );
        expect(TrimStore.of('rollback-a'), keep);
      } finally {
        if (await blocker.exists()) await blocker.delete();
        await StoreFiles.write('bilibeat_trims.json', {
          'rollback-a': keep.toMap(),
        });
      }
    });
  });

  group('LyricsController races', () {
    void emptyCatalog({Completer<void>? gate, Completer<void>? entered}) {
      LyricsEngine.httpCache = (url, fetch) async {
        if (gate != null && url.contains('music.163.com/api/search')) {
          if (entered != null && !entered.isCompleted) entered.complete();
          await gate.future;
        }
        if (url.contains('music.163.com/api/search')) {
          return jsonEncode({
            'result': {'songs': <Object>[]},
          });
        }
        if (url.contains('lrclib')) return '[]';
        return null;
      };
    }

    test('rematch keeps previous pin intact when skipped to another song',
        () async {
      emptyCatalog();
      final a = await downloaded('lc-skip-a');
      final b = await downloaded('lc-skip-b');
      final handler = BiliBeatsAudioHandler(
        player: FakeAudioPlayer(),
        manageAudioSession: false,
      );
      final controller = LyricsController(
        handler,
        subtitles: (bvid, {cid = 0}) async => null,
      );

      await handler.playTrack(a, queue: [a, b]);
      await waitFor(
          () => controller.state.value.status != LyricsStatus.loading);

      const pinned = Lyrics(
        source: 'user',
        title: 'mine',
        lines: [LyricLine(time: 1, text: 'hello')],
      );
      await controller.choose(a, pinned);
      expect(controller.state.value.lyrics.pinned, isTrue);

      final gate = Completer<void>();
      final entered = Completer<void>();
      emptyCatalog(gate: gate, entered: entered);

      final rematching = controller.rematch(a);
      await entered.future;
      await handler.playTrack(b, queue: [a, b]);
      gate.complete();
      await rematching;
      await pumpEventQueue();

      expect(handler.currentTrack, b);
      expect(LyricsStore.peek(a.id)?.title, 'mine');
      expect(LyricsStore.peek(a.id)?.pinned, isTrue);

      controller.dispose();
      await handler.dispose();
    });

    test('rematch does not touch disposed controller state', () async {
      emptyCatalog();
      final a = await downloaded('lc-disp-a');
      final handler = BiliBeatsAudioHandler(
        player: FakeAudioPlayer(),
        manageAudioSession: false,
      );
      final controller = LyricsController(
        handler,
        subtitles: (bvid, {cid = 0}) async => null,
      );

      await handler.playTrack(a, queue: [a]);
      await waitFor(
          () => controller.state.value.status != LyricsStatus.loading);
      await controller.choose(
        a,
        const Lyrics(
          source: 'user',
          title: 'mine',
          lines: [LyricLine(time: 1, text: 'hello')],
        ),
      );

      final gate = Completer<void>();
      final entered = Completer<void>();
      emptyCatalog(gate: gate, entered: entered);

      final rematching = controller.rematch(a);
      await entered.future;
      controller.dispose();
      gate.complete();
      await rematching;

      await handler.dispose();
    });

    test('logging out during loading does not wedge state in loading',
        () async {
      await BiliAccountStore.save(
        const BiliAccount(cookies: 'SESSDATA=test', mid: 1, name: 'u'),
      );
      final gate = Completer<void>();
      final entered = Completer<void>();
      emptyCatalog(gate: gate, entered: entered);

      final a = await downloaded('lc-logout-a');
      final handler = BiliBeatsAudioHandler(
        player: FakeAudioPlayer(),
        manageAudioSession: false,
      );
      final controller = LyricsController(
        handler,
        subtitles: (bvid, {cid = 0}) async => null,
      );

      await handler.playTrack(a, queue: [a]);
      await entered.future;
      expect(controller.state.value.status, LyricsStatus.loading);

      await BiliAccountStore.logOut();
      gate.complete();

      await waitFor(
          () => controller.state.value.status != LyricsStatus.loading);
      expect(controller.state.value.status, LyricsStatus.empty);

      controller.dispose();
      await handler.dispose();
    });
  });

  group('Controllers & stores', () {
    test('SearchHistory filters empty/duplicates and caps at 12 entries',
        () async {
      await StoreFiles.write('bilibeat_search_history.json', [
        '',
        '  ',
        'q1',
        'q1',
        for (var i = 2; i <= 15; i++) 'q$i',
      ]);
      final parsed = await SearchHistory.get();
      expect(parsed, [for (var i = 1; i <= 12; i++) 'q$i']);

      for (var i = 1; i <= 15; i++) {
        await SearchHistory.add('item$i');
      }
      final updated = await SearchHistory.get();
      expect(updated.length, 12);
      expect(updated.first, 'item15');
    });

    test(
        'OnlineSearchController clear is silent when idle and loadMore skips '
        'failed', () async {
      useHermeticHttp();
      try {
        final controller = OnlineSearchController();
        // Wait for async constructor _loadHistory() disk read before counting notifications.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await pumpEventQueue();
        var notifications = 0;
        controller.addListener(() => notifications++);

        controller.clear();
        expect(notifications, 0);

        await controller.search('周深');
        expect(controller.failed, isTrue);
        notifications = 0;
        await controller.loadMore();
        expect(notifications, 0);
        expect(controller.loadingMore, isFalse);

        controller.dispose();
      } finally {
        useRealHttp();
      }
    });

    test('RecommendationsController leaves loaded false on empty failure',
        () async {
      useHermeticHttp();
      try {
        await BiliAccountStore.logOut();
        final recs = RecommendationsController();
        // Force a seed so RecommendationEngine hits the blocked external HTTP.
        await SearchHistory.add('周深');
        await recs.refresh();

        expect(recs.failed, isTrue);
        expect(recs.loaded, isFalse);

        recs.dispose();
      } finally {
        useRealHttp();
      }
    });

    test(
        'ErrorLog scrubs secrets/paths, avoids double install, bounds giant '
        'logs', () async {
      final prevFlutter = FlutterError.onError;
      final prevPlatform = PlatformDispatcher.instance.onError;
      var forwarded = 0;
      FlutterError.onError = (_) => forwarded++;
      ErrorLog.install();
      ErrorLog.install();
      await ErrorLog.clear();

      try {
        FlutterError.onError!(
          FlutterErrorDetails(
            exception: StateError(
              'fail https://api.bilibili.com/x?SESSDATA=secret123 '
              'in /Users/alice/Music/song.m4a',
            ),
          ),
        );
        final log = await ErrorLog.read();
        expect(forwarded, 1);
        expect(RegExp(r'^\[\d{4}-', multiLine: true).allMatches(log).length, 1);
        expect(log, isNot(contains('SESSDATA=secret123')));
        expect(log, isNot(contains('/Users/alice/')));
        expect(log, contains('/Users/<user>/Music/song.m4a'));

        await ErrorLog.clear();
        final giant = 'g' * (300 << 10);
        ErrorLog.record(giant, null);
        final trimmed = await ErrorLog.read();
        expect(trimmed, isNotEmpty);
        expect(ErrorLog.hasEntries.value, isTrue);
        expect(trimmed.length, lessThanOrEqualTo(256 << 10));
      } finally {
        FlutterError.onError = prevFlutter;
        PlatformDispatcher.instance.onError = prevPlatform;
        await ErrorLog.clear();
      }
    });

    test('LibraryController setSort is not overwritten by initial _loadSort',
        () async {
      await Prefs.set('librarySort', 'title');
      final library = LibraryController.instance;
      await library.setSort(LibrarySort.forgotten);
      await pumpEventQueue();
      expect(library.sort, LibrarySort.forgotten);
    });
  });
}

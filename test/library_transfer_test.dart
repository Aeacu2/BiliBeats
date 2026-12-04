import 'package:bilibeats/services/import_download_queue.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:bilibeats/models/playlist.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:bilibeats/services/library_transfer.dart';
import 'package:bilibeats/services/store_files.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';

/// A library copied as text on one device and pasted on another.
void main() {
  Track song(String key, {bool named = false, String cover = ''}) => Track(
        id: 'BV1move${key}_p1',
        bvid: 'BV1move$key',
        cid: 7,
        title: named ? '大鱼' : '【4K】周深《大鱼》现场 $key',
        rawTitle: '【4K】周深《大鱼》现场 $key',
        uploader: named ? '周深' : 'the uploader',
        coverUrl: cover.isEmpty ? 'https://example.com/$key.jpg' : cover,
        duration: 200,
        audioUrl: 'https://example.com/signed/$key.m4s',
        named: named,
        rawUploader: named ? 'the uploader' : null,
        matcher: named ? 0 : null,
      );

  setUpAll(() async {
    await stubDocs('transfer');
    await DatabaseService.getDownloadedTracks();
  });

  setUp(ImportDownloadQueue.resetForTest);

  test('an unreadable import queue is preserved before it is replaced',
      () async {
    final path = await StoreFiles.pathOf('bilibeat_import.json');
    addTearDown(() async {
      final unreadable = File('$path.unreadable');
      if (await unreadable.exists()) await unreadable.delete();
    });
    final file = File(path);
    const damaged = '{"unfinished":';
    await file.writeAsString(damaged);
    await ImportDownloadQueue.resume();
    await ImportDownloadQueue.cancelAll();
    expect(await File('$path.unreadable').readAsString(), damaged);
  });

  /// The queue is written to disk between downloads: real IO, real time.
  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  test('the text carries each song\'s name and the playlists, in order', () {
    final a = song('A', named: true);
    final b = song('B');
    final text = LibraryTransfer.encode(LibrarySnapshot(
      tracks: [a, b],
      playlists: [
        (name: '收藏', favorites: true, tracks: [b]),
        (name: '夜里听', favorites: false, tracks: [b, a]),
      ],
    ));
    expect(text, startsWith(LibraryTransfer.prefix));

    final back = LibraryTransfer.decode('看看这个\n$text\n')!;
    expect(back.tracks.map((t) => t.id), [a.id, b.id]);
    final named = back.tracks.first;
    expect(named.title, '大鱼');
    expect(named.uploader, '周深');
    expect(named.rawTitle, a.rawTitle);
    expect(named.rawUploader, 'the uploader');
    expect(named.matcher, 0);
    expect(named.isNamed, isTrue);
    expect(named.audioUrl, isNull, reason: 'a signed address expires');
    expect(back.playlists[0].favorites, isTrue);
    expect(back.playlists[1].name, '夜里听');
    expect(back.playlists[1].tracks.map((t) => t.id), [b.id, a.id]);
  });

  test('artwork that is a file on this device does not travel', () {
    final local = song('C', cover: '/data/user/0/app/bilibeat_covers/c.jpg');
    final back = LibraryTransfer.decode(LibraryTransfer.encode(
        LibrarySnapshot(tracks: [local], playlists: const [])))!;
    expect(back.tracks.single.coverUrl, isEmpty);
  });

  test('text that expands without end is not read', () {
    // A sealed, well-formed paste of 70 MB of spaces: a few kB of text.
    final body = base64Url.encode(gzip.encode(List.filled(70 << 20, 0x20)));
    final seal = sha256.convert(ascii.encode(body)).toString().substring(0, 8);
    expect(
        LibraryTransfer.decode('${LibraryTransfer.prefix}$body.$seal'), isNull);
  });

  test('a pasted download address is not fetched', () {
    // Export never writes one; a hand-made text might.
    final body = base64Url.encode(gzip.encode(utf8.encode(jsonEncode({
      't': [
        {
          ...song('J').toMap(),
          'audioUrl': 'https://example.com/anything',
          'coverUrl': '/data/user/0/elsewhere/c.jpg',
        }
      ],
      'p': const [],
    }))));
    final seal = sha256.convert(ascii.encode(body)).toString().substring(0, 8);
    final back =
        LibraryTransfer.decode('${LibraryTransfer.prefix}$body.$seal')!;
    expect(back.tracks.single.audioUrl, isNull);
    expect(back.tracks.single.coverUrl, isEmpty);
  });

  test('invalid download identities are skipped in tracks and playlists', () {
    final good = song('Safe');
    final body = base64Url.encode(gzip.encode(utf8.encode(jsonEncode({
      't': [
        {...good.toMap(), 'id': '../escape'},
        {...good.toMap(), 'bvid': '${good.bvid}&other=1'},
        {...good.toMap(), 'id': 'BVdifferent_p1'},
        good.toMap(),
        {...good.toMap(), 'title': 'duplicate'},
      ],
      'p': [
        {
          'n': 'test',
          'i': [0, 1, 2, 4]
        }
      ],
    }))));
    final seal = sha256.convert(ascii.encode(body)).toString().substring(0, 8);

    final snapshot =
        LibraryTransfer.decode('${LibraryTransfer.prefix}$body.$seal')!;
    expect(snapshot.tracks.single.id, good.id);
    expect(
        snapshot.playlists.single.tracks.single, same(snapshot.tracks.single));
  });

  test('a snapshot counts only tracks that can be downloaded on another device',
      () async {
    const local = Track(
      id: 'local_only',
      bvid: '',
      cid: 0,
      title: 'Local audio',
      rawTitle: 'Local audio',
      uploader: 'Artist',
      coverUrl: '',
      duration: 200,
    );
    final playlist = await DatabaseService.createPlaylist('Local files');
    await DatabaseService.addTrackToPlaylist(playlist.id, local);
    final snapshot = await LibraryTransfer.snapshot();
    expect(snapshot.tracks, isNot(contains(local)));
    expect(
        snapshot.playlists.map((p) => p.name), isNot(contains(playlist.name)));
  });

  test('unsafe track ids and non-string covers are rejected on decode', () {
    final safe = song('Safe');
    final body = base64Url.encode(gzip.encode(utf8.encode(jsonEncode({
      't': [
        {...safe.toMap(), 'id': '../../prefs'},
        {...safe.toMap(), 'coverUrl': 12345},
        {...safe.toMap(), 'id': 'a/b'},
      ],
      'p': [
        {
          'n': '混杂',
          'i': [0, 1, 1, 2],
        },
      ],
    }))));
    final seal = sha256.convert(ascii.encode(body)).toString().substring(0, 8);
    final back =
        LibraryTransfer.decode('${LibraryTransfer.prefix}$body.$seal')!;
    expect(back.tracks.map((t) => t.id), [safe.id]);
    expect(back.tracks.single.coverUrl, isEmpty);
    expect(back.playlists.single.tracks.map((t) => t.id), [safe.id]);

    final onlyUnsafe = base64Url.encode(gzip.encode(utf8.encode(jsonEncode({
      't': [
        {...safe.toMap(), 'id': '../../prefs'},
      ],
      'p': const <Object>[],
    }))));
    final unsafeSeal =
        sha256.convert(ascii.encode(onlyUnsafe)).toString().substring(0, 8);
    expect(
      LibraryTransfer.decode(
          '${LibraryTransfer.prefix}$onlyUnsafe.$unsafeSeal'),
      isNull,
    );
  });

  test('text that is not a library is not one', () {
    expect(LibraryTransfer.decode(''), isNull);
    expect(LibraryTransfer.decode('https://b23.tv/abc'), isNull);
    expect(LibraryTransfer.decode('${LibraryTransfer.prefix}not-a-library'),
        isNull);
    final cut = LibraryTransfer.encode(
        LibrarySnapshot(tracks: [song('D')], playlists: const []));
    expect(LibraryTransfer.decode(cut.substring(0, cut.length - 12)), isNull,
        reason: 'a copy that lost its end is refused, not half imported');
  });

  test(
      'importing downloads what is missing, a few at a time, and merges '
      'playlists by name', () async {
    final here = song('E');
    await DatabaseService.saveDownloadedTrack(here);
    final mine = await DatabaseService.createPlaylist('夜里听');
    await DatabaseService.addTrackToPlaylist(mine.id, here);

    final incoming = [
      for (final k in ['F', 'G', 'H', 'I']) song(k)
    ];
    var running = 0;
    var most = 0;
    final fetched = <String>[];
    final gate = Completer<void>();
    ImportDownloadQueue.downloadWith = (track) async {
      most = ++running > most ? running : most;
      await gate.future;
      running--;
      fetched.add(track.id);
      return true;
    };

    final result = await LibraryTransfer.import(LibrarySnapshot(
      tracks: [here, ...incoming],
      playlists: [
        (name: '收藏', favorites: true, tracks: [incoming[0]]),
        (name: '夜里听', favorites: false, tracks: [incoming[1], here]),
        (name: '新的', favorites: false, tracks: [incoming[2]]),
      ],
    ));
    expect(result, (queued: 4, present: 1, playlists: 3));
    expect(ImportDownloadQueue.remaining.value, 4);

    gate.complete();
    await until(() => ImportDownloadQueue.remaining.value == 0);
    expect(most, 2);
    expect(fetched.toSet(), incoming.map((t) => t.id).toSet());
    expect(ImportDownloadQueue.remaining.value, 0);

    final lists = await DatabaseService.getPlaylists();
    Playlist named(String name) => lists.firstWhere((p) => p.name == name);
    expect(lists.where((p) => p.name == '夜里听'), hasLength(1));
    expect(named('夜里听').tracks.map((t) => t.id), [incoming[1].id, here.id]);
    expect(named('新的').tracks.single.id, incoming[2].id);
    expect(
        lists
            .firstWhere((p) => p.id == Playlist.favoritesId)
            .tracks
            .map((t) => t.id),
        contains(incoming[0].id));
  });

  test('two incoming playlists of one name become one here', () async {
    ImportDownloadQueue.downloadWith = (_) async => true;
    final a = song('J'), b = song('K');
    await LibraryTransfer.import(LibrarySnapshot(
      tracks: [a, b],
      playlists: [
        (name: '通勤', favorites: false, tracks: [a]),
        (name: '通勤 ', favorites: false, tracks: [b]),
      ],
    ));
    final lists = await DatabaseService.getPlaylists();
    final same = lists.where((p) => p.name == '通勤');
    expect(same, hasLength(1));
    expect(same.single.tracks.map((t) => t.id).toSet(), {a.id, b.id});
    await until(() => ImportDownloadQueue.remaining.value == 0);
  });

  test('an unfinished import carries on after a restart', () async {
    final tracks = [song('J'), song('K')];
    final fetched = <String>[];
    ImportDownloadQueue.downloadWith = (track) async {
      // J cannot be had this time; K is never reached before the app dies.
      if (track.id == tracks[0].id) return false;
      return Completer<bool>().future;
    };
    await LibraryTransfer.import(
        LibrarySnapshot(tracks: tracks, playlists: const []));
    await until(() => ImportDownloadQueue.remaining.value == 1);
    expect(ImportDownloadQueue.remaining.value, 1,
        reason: 'a failure is not hammered again in the same run');

    ImportDownloadQueue.resetForTest();
    ImportDownloadQueue.downloadWith = (track) async {
      fetched.add(track.id);
      return true;
    };
    await ImportDownloadQueue.resume();
    await until(() => ImportDownloadQueue.remaining.value == 0);
    expect(fetched.toSet(), {tracks[0].id, tracks[1].id});
    expect(ImportDownloadQueue.remaining.value, 0);
  });
  test('pause survives restart and resume continues the same queue', () async {
    await ImportDownloadQueue.cancelAll();
    await ImportDownloadQueue.pause();
    final called = <String>[];
    ImportDownloadQueue.downloadWith = (t) async {
      called.add(t.id);
      return true;
    };
    await ImportDownloadQueue.enqueueDownloads(
        [song('pause1'), song('pause2')]);
    expect(called, isEmpty);
    expect(ImportDownloadQueue.status.value.paused, isTrue);
    ImportDownloadQueue.resetForTest();
    ImportDownloadQueue.downloadWith = (t) async {
      called.add(t.id);
      return true;
    };
    await ImportDownloadQueue.resume();
    expect(called, isEmpty);
    expect(ImportDownloadQueue.status.value.pending, 2);
    await ImportDownloadQueue.continueDownloads();
    await until(() => ImportDownloadQueue.remaining.value == 0);
    expect(called, hasLength(2));
    expect(ImportDownloadQueue.status.value.completed, 2);
  });

  test(
      'cancelling queued songs persists and does not erase playlist membership',
      () async {
    await ImportDownloadQueue.cancelAll();
    await ImportDownloadQueue.pause();
    final one = song('cancel1');
    final two = song('cancel2');
    final playlist = await DatabaseService.createPlaylist('取消下载保留歌单');
    await DatabaseService.addTracksToPlaylist(playlist.id, [one, two]);
    await ImportDownloadQueue.enqueueDownloads([one, two]);
    await ImportDownloadQueue.cancelTrack(one.id);
    ImportDownloadQueue.resetForTest();
    final called = <String>[];
    ImportDownloadQueue.downloadWith = (t) async {
      called.add(t.id);
      return true;
    };
    await ImportDownloadQueue.resume();
    await ImportDownloadQueue.continueDownloads();
    await until(() => ImportDownloadQueue.remaining.value == 0);
    expect(called, [two.id]);
    final local = (await DatabaseService.getPlaylists())
        .firstWhere((p) => p.id == playlist.id);
    expect(local.tracks, hasLength(2));
    await ImportDownloadQueue.pause();
    await ImportDownloadQueue.enqueueDownloads([one]);
    await ImportDownloadQueue.cancelAll();
    ImportDownloadQueue.resetForTest();
    ImportDownloadQueue.downloadWith = (t) async {
      called.add(t.id);
      return true;
    };
    await ImportDownloadQueue.resume();
    expect(ImportDownloadQueue.status.value.pending, 0);
    expect(called, [two.id]);
  });

  test(
      'retry failed imports uses the queue and duplicate imports do not reset work',
      () async {
    await ImportDownloadQueue.cancelAll();
    var calls = 0;
    ImportDownloadQueue.downloadWith = (t) async {
      calls++;
      return false;
    };
    final t = song('retry');
    expect(await ImportDownloadQueue.enqueueDownloads([t]), 1);
    await until(() => ImportDownloadQueue.status.value.failed == 1);
    expect(calls, 1);
    expect(await ImportDownloadQueue.enqueueDownloads([t]), 0);
    expect(calls, 1);
    ImportDownloadQueue.downloadWith = (t) async {
      calls++;
      return true;
    };
    await ImportDownloadQueue.retryFailed();
    await until(() => ImportDownloadQueue.status.value.pending == 0);
    expect(calls, 2);
  });

  test('late completion of a cancelled job cannot remove a requeued song',
      () async {
    await ImportDownloadQueue.cancelAll();
    final gate = Completer<bool>();
    var calls = 0;
    ImportDownloadQueue.downloadWith = (t) {
      calls++;
      return gate.future;
    };
    final t = song('late');
    await ImportDownloadQueue.enqueueDownloads([t]);
    await until(() => calls == 1);
    await ImportDownloadQueue.cancelTrack(t.id);
    await ImportDownloadQueue.pause();
    await ImportDownloadQueue.enqueueDownloads([t]);
    gate.complete(true);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(ImportDownloadQueue.contains(t.id), isTrue);
    expect(ImportDownloadQueue.status.value.completed, 0);
    ImportDownloadQueue.downloadWith = (t) async {
      calls++;
      return true;
    };
    await ImportDownloadQueue.continueDownloads();
    await until(() => ImportDownloadQueue.status.value.pending == 0);
    expect(calls, 2);
  });

  test(
      'per-item queue errors skip only the bad item and downloaded tracks '
      'leave failedTracks', () async {
    await ImportDownloadQueue.cancelAll();
    ImportDownloadQueue.resetForTest();
    final already = song('AlreadyDone');
    final valid = song('StillPending');
    await DatabaseService.saveDownloadedTrack(already);

    final path = await StoreFiles.pathOf('bilibeat_import.json');
    addTearDown(() async {
      final unreadable = File('$path.unreadable');
      if (await unreadable.exists()) await unreadable.delete();
    });
    await File(path).writeAsString(jsonEncode({
      'schema_version': StoreFiles.schemaVersion,
      'data': {
        'paused': true,
        'completed': -5,
        'items': [
          {
            'track': {'bad': true},
            'attempts': 0,
          },
          {
            'track': already.toMap(),
            'attempts': 2,
          },
          {
            'track': valid.toMap(),
            'attempts': -3,
          },
        ],
      },
    }));

    await ImportDownloadQueue.resume();
    expect(await File('$path.unreadable').exists(), isFalse);
    expect(ImportDownloadQueue.status.value.completed, 0);
    expect(ImportDownloadQueue.contains(already.id), isFalse);
    expect(ImportDownloadQueue.contains(valid.id), isTrue);
    expect(ImportDownloadQueue.queuedTracks.single.id, valid.id);

    ImportDownloadQueue.downloadWith = (_) async => false;
    await ImportDownloadQueue.continueDownloads();
    await until(() => ImportDownloadQueue.status.value.failed == 1);
    expect(ImportDownloadQueue.failedTracks.single.id, valid.id);

    await DatabaseService.saveDownloadedTrack(valid);
    await until(() => ImportDownloadQueue.failedTracks.isEmpty);
    expect(ImportDownloadQueue.contains(valid.id), isFalse);
  });
}

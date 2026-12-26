import 'dart:io';

import 'package:bilibeats/services/database_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'playlist_storage_helpers.dart';

final class _BlockedPlaylistRename extends IOOverrides {
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.contains('bilibeat_playlists2.json.') && path.endsWith('.tmp')
        ? _PlaylistTemp(file)
        : file;
  }
}

class _PlaylistTemp implements File {
  final File file;

  _PlaylistTemp(this.file);

  @override
  Future<File> writeAsBytes(List<int> bytes,
          {FileMode mode = FileMode.write, bool flush = false}) =>
      file.writeAsBytes(bytes, mode: mode, flush: flush);

  @override
  Future<File> rename(String newPath) async =>
      throw FileSystemException('Playlist write blocked', newPath);

  @override
  Future<bool> exists() => file.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The first launch after the upgrade: playlists move from the older file,
/// in which every song is kept in full, to one that names downloads by id.
void main() {
  late Directory docs;
  late String legacy;
  final kept = song('A_p1'); // downloaded
  final gone = song('B_p1'); // listed as downloaded, but its file is gone
  final saved = song('C_p1'); // in a playlist, never downloaded
  final renamed = song('D_p1'); // downloaded, renamed in the playlist only
  final drifted = song('E_p1'); // downloaded; the playlist's copy drifted

  setUpAll(() async {
    docs = await stubDocs('playlist_storage');
    await downloaded(docs, kept);
    await downloaded(docs, renamed);
    await downloaded(docs, drifted);
    await store(docs, 'bilibeat_downloaded.json',
        [kept.toMap(), gone.toMap(), renamed.toMap(), drifted.toMap()]);
    await store(docs, 'bilibeat_playlists.json', [
      playlist('favorites', [kept.toMap()]),
      playlist('pl_1', [
        kept.toMap(),
        gone.toMap(),
        saved.toMap(),
        renamed.copyWith(title: 'my name').toMap(),
        drifted.copyWith(loudness: -7.5, matcher: 3, rawUploader: 'UP').toMap(),
      ]),
    ]);
    legacy = await File('${docs.path}/bilibeat_playlists.json').readAsString();
  });

  test('every song comes over, and downloads are written by id', () async {
    final lists = await DatabaseService.getPlaylists();
    final list = lists.firstWhere((p) => p.id == 'pl_1');
    expect([for (final t in list.tracks) t.title],
        ['song A_p1', 'song B_p1', 'song C_p1', 'my name', 'song E_p1']);

    final written = await stored(docs, 'bilibeat_playlists2.json') as List;
    final entries = written.firstWhere((p) => p['id'] == 'pl_1')['tracks'];
    expect(entries, [
      kept.id,
      gone.toMap(),
      saved.toMap(),
      renamed.copyWith(title: 'my name').toMap(),
      // Differed only in what is worked out: now the download's copy.
      drifted.id,
    ]);
  });

  test('the older file is left exactly as it was', () async {
    await DatabaseService.createPlaylist('new');
    expect(await File('${docs.path}/bilibeat_playlists.json').readAsString(),
        legacy);
  });

  test('moving tracks uses ids after another track is prepended', () async {
    final a = song('move-a_p1');
    final b = song('move-b_p1');
    final c = song('move-c_p1');
    final prepended = song('move-new_p1');
    final list = await DatabaseService.createPlaylist('move');
    await DatabaseService.addTracksToPlaylist(list.id, [a, b, c]);
    await DatabaseService.addTrackToPlaylist(list.id, prepended);

    await DatabaseService.movePlaylistTrack(
      list.id,
      trackId: a.id,
      targetId: c.id,
      after: true,
    );
    expect(list.tracks, [prepended, b, c, a]);

    await DatabaseService.removeTrackFromPlaylist(list.id, c.id);
    await DatabaseService.movePlaylistTrack(
      list.id,
      trackId: b.id,
      targetId: c.id,
      after: true,
    );
    expect(list.tracks, [prepended, b, a]);
  });

  test('a deleted download is written in full into its playlists', () async {
    await DatabaseService.removeDownloadedTrack(kept);
    final written = await stored(docs, 'bilibeat_playlists2.json') as List;
    for (final id in ['favorites', 'pl_1']) {
      final entries = written.firstWhere((p) => p['id'] == id)['tracks'];
      expect((entries as List).first, kept.toMap(), reason: id);
    }
  });

  test('failed playlist persistence keeps a removed track resolvable',
      () async {
    final track = song('Retained_p1');
    await downloaded(docs, track);
    await DatabaseService.saveDownloadedTrack(track);
    final list = await DatabaseService.createPlaylist('retained');
    await DatabaseService.addTrackToPlaylist(list.id, track);

    Future<List<dynamic>> entries() async {
      final written = await stored(docs, 'bilibeat_playlists2.json') as List;
      return written.firstWhere((p) => p['id'] == list.id)['tracks'] as List;
    }

    Future<Iterable<dynamic>> manifestIds() async {
      final manifest = await stored(docs, 'bilibeat_downloaded.json') as List;
      return manifest.map((row) => row['id']);
    }

    expect(await entries(), [track.id]);
    await IOOverrides.runWithIOOverrides(
      () => DatabaseService.removeDownloadedTrack(track),
      _BlockedPlaylistRename(),
    );
    expect(await DatabaseService.downloadedTrack(track.id), isNull);
    expect(await entries(), [track.id]);
    expect(await manifestIds(), contains(track.id));

    await DatabaseService.saveDownloadedTrack(song('Unrelated_p1'));
    expect(await manifestIds(), contains(track.id));

    await DatabaseService.renamePlaylist(list.id, 'retained again');
    expect(await entries(), [track.toMap()]);
    await DatabaseService.saveDownloadedTrack(song('Another_p1'));
    expect(await manifestIds(), isNot(contains(track.id)));
  });

  test('an edit applied everywhere is written by id again', () async {
    final edited = renamed.copyWith(title: 'one name');
    await DatabaseService.updateTrackMetadata(edited);
    final written = await stored(docs, 'bilibeat_playlists2.json') as List;
    final entries = written.firstWhere((p) => p['id'] == 'pl_1')['tracks'];
    expect((entries as List)[3], renamed.id);
  });
}

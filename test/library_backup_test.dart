import 'dart:io';

import 'package:bilibeats/models/lyrics.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/services/audio_download_service.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:bilibeats/services/library_backup.dart';
import 'package:bilibeats/services/lyrics_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';

void main() {
  test(
      'backups validate before merging offline media, covers and pinned lyrics',
      () async {
    final docs = await stubDocs('backup');
    addTearDown(() => docs.delete(recursive: true));
    useHermeticHttp();
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProvider, (_) async => docs.path);
    const filesChannel = MethodChannel('bilibeats/backup');
    final external = File('${docs.path}/export.bilibeats');
    var selected = external;
    messenger.setMockMethodCallHandler(filesChannel, (call) async {
      final path = call.arguments['path'] as String;
      if (call.method == 'save') {
        expect(path, endsWith('.bilibeats'));
        await File(path).copy(external.path);
      } else {
        expect(call.method, 'open');
        await selected.copy(path);
      }
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(filesChannel, null));

    final covers = await Directory('${docs.path}/bilibeat_covers').create();
    final album = await File('${covers.path}/album.png').writeAsBytes([55, 66]);
    final art = await File('${covers.path}/song.png').writeAsBytes([77, 88]);
    final audioBytes = List.generate(150000, (i) => i % 256);
    final hash = sha1.convert(audioBytes).toString().substring(0, 20);
    final local = Track(
      id: 'local_$hash',
      bvid: '',
      cid: 0,
      title: '本地歌曲',
      rawTitle: '本地歌曲',
      uploader: '歌手',
      coverUrl: art.path,
      coverEdited: true,
      duration: 100,
      named: true,
    );
    const bili = Track(
      id: 'BV1Remote123_p1',
      bvid: 'BV1Remote123',
      cid: 1,
      title: '在线歌曲',
      rawTitle: '在线歌曲',
      uploader: '歌手',
      coverUrl: 'https://i0.hdslb.com/test.jpg',
      duration: 180,
    );
    final audioFolder = await AudioDownloadService.audioFolder();
    for (final (index, track) in [local, bili].indexed) {
      final incoming = await File('$audioFolder/$index.part')
          .writeAsBytes(index == 0 ? audioBytes : [42, 43, 44]);
      await AudioDownloadService.adopt(track, incoming);
    }
    await DatabaseService.saveDownloadedTracks([bili, local]);
    final playlist = await DatabaseService.createPlaylist('旅行');
    await DatabaseService.addTracksToPlaylist(playlist.id, [local, bili]);
    await DatabaseService.setPlaylistCover(playlist.id, album.path);
    await DatabaseService.toggleFavorite(local);
    const original = Lyrics(
      source: 'user',
      offset: 1.5,
      lines: [LyricLine(time: 2, text: '备份歌词')],
    );
    await LyricsStore.pin(local.id, original);
    await LyricsStore.putAutomatic(bili.id, original,
        expectedRevision: LyricsStore.revisionOf(bili.id));

    expect(await LibraryBackup.saveFile(canPresent: () => true), isTrue);
    await DatabaseService.deletePlaylist(playlist.id);
    await DatabaseService.toggleFavorite(local);
    await DatabaseService.removeDownloadedTrack(local);
    await DatabaseService.removeDownloadedTrack(bili);
    await LyricsStore.clear(local.id);
    await LyricsStore.clear(bili.id);
    await art.delete();
    await album.delete();

    selected = File('${docs.path}/damaged.bilibeats');
    final damaged = await external.readAsBytes();
    damaged[damaged.length - 50] ^= 1;
    await selected.writeAsBytes(damaged);
    var asked = false;
    Future<bool> confirm(BackupContents contents) async {
      asked = true;
      expect(contents, (songs: 2, playlists: 1, audio: 2, lyrics: 1));
      return true;
    }

    await expectLater(LibraryBackup.openFile(confirm), throwsFormatException);
    expect(asked, isFalse);
    expect(await DatabaseService.getDownloadedTracks(), isEmpty);

    selected = external;
    expect(await LibraryBackup.openFile((_) async => false), isFalse);
    expect(await DatabaseService.getDownloadedTracks(), isEmpty);
    final existingList = await DatabaseService.createPlaylist('设备上的歌单');
    await DatabaseService.addTrackToPlaylist(
      existingList.id,
      local.copyWith(title: '本机歌名', coverUrl: '', coverEdited: false),
    );
    expect(await LibraryBackup.openFile(confirm), isTrue);
    expect(asked, isTrue);
    final restored = await DatabaseService.getDownloadedTracks();
    expect(restored.map((track) => track.id), [local.id, bili.id]);
    expect(restored.first.title, '本机歌名');
    expect(restored.first.coverEdited, isTrue);
    expect(await File(restored.first.coverUrl).readAsBytes(), [77, 88]);
    expect(
        await File(await AudioDownloadService.audioPathForId(local.id))
            .readAsBytes(),
        audioBytes);
    expect(
        await File(await AudioDownloadService.audioPathForId(bili.id))
            .readAsBytes(),
        [42, 43, 44]);
    final collection = (await DatabaseService.getPlaylists())
        .singleWhere((p) => p.id == playlist.id);
    expect(collection.tracks.map((track) => track.id), [local.id, bili.id]);
    expect(await File(collection.coverUrl!).readAsBytes(), [55, 66]);
    expect(await DatabaseService.isFavorite(local.id), isTrue);
    expect((await LyricsStore.get(local.id))?.offset, 1.5);
    expect(await LyricsStore.get(bili.id), isNull);

    const newer = Lyrics(
      source: 'user',
      lines: [LyricLine(time: 0, text: '本机修改')],
    );
    await LyricsStore.pin(local.id, newer);
    await DatabaseService.renamePlaylist(playlist.id, '本机歌单名');
    expect(await LibraryBackup.openFile(confirm), isTrue);
    expect(await DatabaseService.getDownloadedTracks(), hasLength(2));
    final merged = (await DatabaseService.getPlaylists())
        .singleWhere((p) => p.id == playlist.id);
    expect(merged.name, '本机歌单名');
    expect(merged.tracks, hasLength(2));
    expect((await LyricsStore.get(local.id))?.lines.single.text, '本机修改');
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bilibeats/app/app_services.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/services/audio_download_service.dart';
import 'package:bilibeats/services/audio_player_handler.dart';
import 'package:bilibeats/services/bilibili_sdk.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:bilibeats/services/download_manager.dart';
import 'package:bilibeats/state/library_controller.dart';
import 'package:bilibeats/utils/format.dart';
import 'package:bilibeats/widgets/song_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'fake_audio_player.dart';
import 'player_page_harness.dart' show pumpUntil;

final class _BlockedDelete extends IOOverrides {
  final String audioPath;

  _BlockedDelete(this.audioPath);

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path == audioPath ? _ReadOnlyAudio(file) : file;
  }
}

class _ReadOnlyAudio implements File {
  final File file;

  _ReadOnlyAudio(this.file);

  @override
  Future<bool> exists() => file.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async =>
      throw FileSystemException('Access denied', file.path);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Download management verification (M5 §4, M2 §6.3): failed tracking,
/// retry/dismiss, live active state, and download-only removal that
/// preserves collection membership.
void main() {
  late LocalAudioServer server;

  setUpAll(() async {
    await stubDocs('download_mgmt');
    useHermeticHttp(allowMockCdn: true);
    server = await LocalAudioServer.start();
  });

  tearDownAll(() async {
    await server.stop();
  });

  Track t(String name) => serverTrack(server, name);

  test('concurrent callers await the same completed download', () async {
    const name = 'dm-shared';
    server.serveInstant(name);
    final first = DownloadManager.instance.startDownload(t(name));
    final second = DownloadManager.instance.startDownload(t(name));
    expect(identical(first, second), isTrue);
    await Future.wait([first, second]);
    expect(await AudioDownloadService.isDownloaded(t(name)), isTrue);
  });

  test('download progress updates the row without changing the task list',
      () async {
    const name = 'dm-progress-only';
    final track = t(name);
    final gate = Completer<void>();
    server.serveGated(name, gate, List.filled(256 * 1024, 1));
    final manager = DownloadManager.instance;
    final overview = <int>[];
    final progress = <double>[];
    final overviewSub =
        manager.taskChanges.listen((_) => overview.add(manager.activeCount));
    final rowSub = manager.updates.where((id) => id == track.id).listen((_) {
      final task = manager.taskFor(track.id);
      if (task != null) progress.add(task.fraction);
    });
    addTearDown(overviewSub.cancel);
    addTearDown(rowSub.cancel);
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });

    final download = manager.startDownload(track);
    await waitFor(() => server.requested.contains(name));
    expect(overview, [1]);
    gate.complete();
    await download;
    await pumpEventQueue();

    expect(progress.any((fraction) => fraction > 0), isTrue);
    expect(overview, [1, 0]);
  });

  testWidgets('a visible song follows download completion and deletion',
      (tester) async {
    const name = 'dm-song-tile';
    final track = t(name);
    final gate = Completer<void>();
    server.serveGated(name, gate, List.filled(256 * 1024, 1));
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final handler = BiliBeatsAudioHandler(
      player: FakeAudioPlayer(),
      manageAudioSession: false,
    );
    AppServices.init(handler);
    await tester.runAsync(LibraryController.instance.reload);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SongTile(
      track: track.copyWith(coverUrl: ''),
    ))));
    expect(find.byTooltip('下载供离线播放'), findsOneWidget);

    late final Future<void> download;
    await tester.runAsync(() async {
      download = DownloadManager.instance.startDownload(track);
      await waitFor(() => server.requested.contains(name));
    });
    await tester.pump();
    expect(find.byTooltip('下载中'), findsOneWidget);

    await tester.runAsync(() async {
      gate.complete();
      await download;
    });
    final menu = find.byTooltip('更多');
    await pumpUntil(tester, () => menu.evaluate().isNotEmpty);
    expect(find.byTooltip('下载供离线播放'), findsNothing);

    await tester.runAsync(() => DatabaseService.removeDownloadedTrack(track));
    await pumpUntil(
        tester, () => find.byTooltip('下载供离线播放').evaluate().isNotEmpty);
    expect(menu, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(handler.dispose);
  });

  test('cancelling during the initial file check does not start a download',
      () async {
    const name = 'dm-cancel-before-start';
    server.serveInstant(name);
    final future = DownloadManager.instance.startDownload(t(name));
    DownloadManager.instance.cancelDownload(t(name).id);
    await future;
    expect(await AudioDownloadService.isDownloaded(t(name)), isFalse);
  });

  test('failed downloads appear with their track and error', () async {
    const name = 'dm-fail-a';
    server.serveError(name);

    await DownloadManager.instance.startDownload(t(name));

    final failed = DownloadManager.instance.failedTasks;
    expect(failed.any((f) => f.track.id == 'ht-$name'), isTrue);
    final entry = failed.firstWhere((f) => f.track.id == 'ht-$name');
    expect(entry.error, isNotEmpty);
  });

  test('retry moves a failed task back to active and completes', () async {
    const name = 'dm-retry-a';
    server.serveError(name);

    await DownloadManager.instance.startDownload(t(name));
    expect(DownloadManager.instance.isFailed('ht-$name'), isTrue);

    server.serveInstant(name);
    expect(DownloadManager.instance.retryDownload('ht-$name'), isTrue);

    await waitForTrue(() => AudioDownloadService.isDownloaded(t(name)));
    expect(DownloadManager.instance.isFailed('ht-$name'), isFalse);
  });

  test('dismiss drops a failed item without downloading', () async {
    const name = 'dm-dismiss-a';
    server.serveError(name);

    await DownloadManager.instance.startDownload(t(name));
    expect(DownloadManager.instance.isFailed('ht-$name'), isTrue);

    DownloadManager.instance.dismissFailed('ht-$name');
    expect(DownloadManager.instance.isFailed('ht-$name'), isFalse);
    expect(await AudioDownloadService.isDownloaded(t(name)), isFalse);
  });

  test('retry of an unknown id returns false', () {
    expect(DownloadManager.instance.retryDownload('dm-no-such-id'), isFalse);
  });

  test('remove-download preserves playlists and favorites', () async {
    const name = 'dm-preserve-a';
    server.serveInstant(name);
    final track = t(name);

    await DownloadManager.instance.startDownload(track);
    await waitForTrue(() => AudioDownloadService.isDownloaded(track));

    final playlist = await DatabaseService.createPlaylist('保存测试');
    await DatabaseService.addTrackToPlaylist(playlist.id, track);
    await DatabaseService.toggleFavorite(track);

    await DatabaseService.removeDownloadedTrack(track);

    expect(await AudioDownloadService.isDownloaded(track), isFalse);
    final playlists = await DatabaseService.getPlaylists();
    final reloaded = playlists.firstWhere((p) => p.id == playlist.id);
    expect(reloaded.tracks.any((e) => e.id == track.id), isTrue);
    expect(await DatabaseService.isFavorite(track.id), isTrue);
  });

  test('failed deletion keeps the audio ready and the library entry', () async {
    const name = 'dm-delete-blocked';
    server.serveInstant(name);
    final track = t(name);
    final path = await AudioDownloadService.ensureDownloaded(track);

    await expectLater(
      IOOverrides.runWithIOOverrides(
        () => DatabaseService.removeDownloadedTrack(track),
        _BlockedDelete(path),
      ),
      throwsA(isA<FileSystemException>()),
    );

    AudioDownloadService.invalidateMemo(track.id);
    expect(await AudioDownloadService.isDownloaded(track), isTrue);
    expect(await DatabaseService.downloadedTrack(track.id), track);

    await DatabaseService.removeDownloadedTrack(track);
    expect(await AudioDownloadService.isDownloaded(track), isFalse);
    expect(await DatabaseService.downloadedTrack(track.id), isNull);
  });

  test('removing audio cancels an upgrade in flight', () async {
    const name = 'dm-delete-upgrade';
    server.serveInstant(name);
    final track = t(name);
    final path = await AudioDownloadService.ensureDownloaded(track);
    final gate = Completer<void>();
    server.serveGated('$name-cdn', gate);
    BilibiliSdk.requestWith = (_, {cookies}) async => jsonEncode({
          'code': 0,
          'data': {
            'dash': {
              'audio': [
                {'id': 30280, 'baseUrl': server.urlFor('$name-cdn')},
              ],
            },
          },
        });
    addTearDown(() {
      BilibiliSdk.requestWith = null;
      if (!gate.isCompleted) gate.complete();
    });

    final upgrade = expectLater(
        AudioDownloadService.ensureDownloaded(track, force: true),
        throwsA(isA<DownloadCancelled>()));
    await waitFor(() => server.requested.contains('$name-cdn'));
    final removal = DatabaseService.removeDownloadedTrack(track);
    await pumpEventQueue();
    await expectLater(AudioDownloadService.ensureDownloaded(track),
        throwsA(isA<DownloadCancelled>()));
    gate.complete();
    await Future.wait([upgrade, removal]);

    expect(await File(path).exists(), isFalse);
    expect(await AudioDownloadService.isDownloaded(track), isFalse);
    expect(await DatabaseService.downloadedTrack(track.id), isNull);

    await AudioDownloadService.ensureDownloaded(track);
    expect(await AudioDownloadService.isDownloaded(track), isTrue);
    expect(await DatabaseService.downloadedTrack(track.id), track);
  });

  test('a song taken out of a playlist goes back where it was', () async {
    final songs = [t('dm-undo-a'), t('dm-undo-b'), t('dm-undo-c')];
    final playlist = await DatabaseService.createPlaylist('撤销测试');
    await DatabaseService.addTracksToPlaylist(playlist.id, songs);

    await DatabaseService.removeTrackFromPlaylist(playlist.id, songs[1].id);
    await DatabaseService.insertTrackInPlaylist(playlist.id, songs[1], 1);
    // Twice is still once.
    await DatabaseService.insertTrackInPlaylist(playlist.id, songs[1], 1);

    final reloaded = (await DatabaseService.getPlaylists())
        .firstWhere((p) => p.id == playlist.id);
    expect(reloaded.tracks.map((e) => e.id), songs.map((e) => e.id));
  });

  test('storage breakdown reports downloaded bytes', () async {
    const name = 'dm-size-a';
    server.serveInstant(name);
    final track = t(name);

    await DownloadManager.instance.startDownload(track);
    await waitForTrue(() => AudioDownloadService.isDownloaded(track));

    final path = await AudioDownloadService.ensureDownloaded(track);
    final folder = File(path).parent.path;
    await File('$folder/audio_empty.m4a').create();
    await File('$folder/audio_empty.ready').create();
    await File('$folder/audio_unverified.m4a').writeAsBytes([1]);

    final breakdown = await AudioDownloadService.storageBreakdown();
    expect(breakdown[track.id], greaterThan(1024));
    expect(breakdown, isNot(contains('empty')));
    expect(breakdown, isNot(contains('unverified')));
  });

  group('formatBytes', () {
    test('formats zero and small byte counts in B', () {
      expect(formatBytes(0), '0 B');
      expect(formatBytes(-10), '0 B');
      expect(formatBytes(512), '512 B');
      expect(formatBytes(1023), '1023 B');
    });

    test('formats kilobytes correctly', () {
      expect(formatBytes(1024), '1.0 KB');
      expect(formatBytes(1536), '1.5 KB');
      expect(formatBytes(50 * 1024), '50.0 KB');
      expect(formatBytes(512 * 1024), '512 KB');
    });

    test('formats megabytes correctly without inflating to GB', () {
      expect(formatBytes(1024 * 1024), '1.0 MB');
      expect(formatBytes((5.4 * 1024 * 1024).round()), '5.4 MB');
      expect(formatBytes(120 * 1024 * 1024), '120 MB');
    });

    test('formats gigabytes correctly', () {
      expect(formatBytes(1024 * 1024 * 1024), '1.0 GB');
      expect(formatBytes((2.5 * 1024 * 1024 * 1024).round()), '2.5 GB');
    });
  });

  test('a download called off is neither kept nor listed as failed', () async {
    const name = 'dm-cancel-a';
    final gate = Completer<void>();
    server.serveGated(name, gate);
    final track = t(name);

    final running = DownloadManager.instance.startDownload(track);
    await waitFor(() => DownloadManager.instance.isDownloading(track.id));
    DownloadManager.instance.cancelDownload(track.id);
    gate.complete();
    await running;

    expect(DownloadManager.instance.isDownloading(track.id), isFalse);
    expect(DownloadManager.instance.isFailed(track.id), isFalse);
    expect(await AudioDownloadService.isDownloaded(track), isFalse);
    final path = await AudioDownloadService.audioPathForId(track.id);
    expect(await File('$path.part').exists(), isFalse);

    // And it can be downloaded afterwards like any other.
    server.serveInstant(name);
    await DownloadManager.instance.startDownload(track);
    expect(await AudioDownloadService.isDownloaded(track), isTrue);
  });
}

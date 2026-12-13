import 'package:bilibeats/models/play_stat.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:bilibeats/state/library_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';

/// 排序 → 最近播放: what was played comes first, the latest on top; songs
/// never played follow in the order they were downloaded.
void main() {
  Track track(String key) => Track(
        id: 'BV1sorting${key}_p1',
        bvid: 'BV1sorting$key',
        cid: 1,
        title: 'song $key',
        rawTitle: 'song $key',
        uploader: 'someone',
        coverUrl: '',
        duration: 200,
      );

  setUpAll(() async {
    await stubDocs('sort');
    await DatabaseService.getDownloadedTracks();
  });

  test('songs are ordered by when they were last played', () async {
    final library = LibraryController.instance;
    // Downloaded a, b, c, d in turn: the newest download is listed first.
    for (final key in ['a', 'b', 'c', 'd']) {
      await DatabaseService.saveDownloadedTrack(track(key));
    }
    await DatabaseService.addRecentlyPlayed(track('b'));
    await DatabaseService.addRecentlyPlayed(track('a'));
    await library.setSort(LibrarySort.played);
    await library.reload();

    List<String> titles() =>
        [for (final t in library.sortedDownloaded) t.title];
    expect(titles(), ['song a', 'song b', 'song d', 'song c']);

    // Playing one moves it to the top.
    await DatabaseService.addRecentlyPlayed(track('c'));
    await library.reload();
    expect(titles(), ['song c', 'song a', 'song b', 'song d']);

    await library.setSort(LibrarySort.recent);
    expect(titles(), ['song d', 'song c', 'song b', 'song a']);
  });

  test('最常播放 counts listens; 很久没听 starts with the unheard', () async {
    final library = LibraryController.instance;
    // From the test above: downloaded a, b, c, d; last played c, a, b.
    await DatabaseService.recordPlay(track('b'));
    await DatabaseService.recordPlay(track('b'));
    await DatabaseService.recordPlay(track('a'));
    await library.setSort(LibrarySort.mostPlayed);
    await library.reload();

    List<String> titles() =>
        [for (final t in library.sortedDownloaded) t.title];
    expect(library.playsOf(track('b').id)?.count, 2);
    // Equal counts (none, for c and d) fall back to the latest played.
    expect(titles(), ['song b', 'song a', 'song c', 'song d']);

    // Never heard (c was only started), oldest download first; then the
    // longest ago heard: b before a.
    await library.setSort(LibrarySort.forgotten);
    expect(titles(), ['song c', 'song d', 'song b', 'song a']);
  });

  test('很久没听 puts the older download first when two were heard alike',
      () async {
    final library = LibraryController.instance;
    final at = DateTime(2026);
    // c and d heard at the same moment; a and b later.
    await DatabaseService.recordPlay(track('d'), at: at);
    await DatabaseService.recordPlay(track('c'), at: at);
    await DatabaseService.recordPlay(track('a'), at: DateTime(2026, 2));
    await DatabaseService.recordPlay(track('b'), at: DateTime(2026, 3));
    await library.setSort(LibrarySort.forgotten);
    await library.reload();
    expect([for (final t in library.sortedDownloaded) t.title],
        ['song c', 'song d', 'song a', 'song b']);
  });

  test('a cached order only depends on the listening data it uses', () async {
    final library = LibraryController.instance;
    await library.setSort(LibrarySort.played);
    await library.reload();
    final recentlyPlayedOrder = library.sortedDownloaded;
    await DatabaseService.recordPlay(track('d'));
    await library.reload();
    expect(library.sortedDownloaded, same(recentlyPlayedOrder));

    await library.setSort(LibrarySort.forgotten);
    final forgottenOrder = library.sortedDownloaded;
    await DatabaseService.addRecentlyPlayed(track('d'));
    await library.reload();
    expect(library.sortedDownloaded, same(forgottenOrder));
  });

  test('a listen counts once half the song is heard, at most four minutes', () {
    expect(PlayStat.needed(const Duration(minutes: 3)),
        const Duration(seconds: 90));
    expect(PlayStat.needed(const Duration(minutes: 20)),
        const Duration(minutes: 4));
  });
}

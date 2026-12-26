import 'package:bilibeats/services/import_download_queue.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bilibeats/models/subtitles.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/services/bili_account.dart';
import 'package:bilibeats/services/bili_favorites.dart';
import 'package:bilibeats/services/bilibili_sdk.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:bilibeats/services/recommendation_engine.dart';
import 'package:bilibeats/services/store_files.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'package:bilibeats/services/prefs.dart';

const a = BiliAccount(cookies: 'SESSDATA=testA', mid: 10, name: 'A');
const b = BiliAccount(cookies: 'SESSDATA=testB', mid: 20, name: 'B');
Track track(String id) => Track(
    id: '${id}_p1',
    bvid: id,
    cid: 1,
    title: '《大鱼》翻唱',
    rawTitle: '《大鱼》翻唱',
    uploader: 'UP',
    coverUrl: '',
    duration: 240);
String body(Map data) => jsonEncode({'code': 0, 'data': data});
Map media(int i) => {
      'type': 2,
      'bvid': 'BV$i',
      'title': '歌曲$i',
      'duration': 240,
      'ugc': {'first_cid': i + 1},
      'upper': {'name': 'UP'}
    };

void main() {
  setUpAll(() async {
    await stubDocs('bili_features');
    useHermeticHttp();
  });
  setUp(() async {
    await BiliAccountStore.save(a);
    await BiliAccountStore.setHistoryEnabled(a, false);
    await Prefs.set('biliFavoriteSources', {});
    RecommendationEngine.clearAccountData();
  });
  tearDown(() {
    BilibiliSdk.requestWith = null;
    BilibiliSdk.postWith = null;
    RecommendationEngine.historyWith = BilibiliSdk.watchHistory;
  });

  test('a failed folder page can resume without a partial successful import',
      () async {
    var fail = true;
    final pages = <int>[];
    BilibiliSdk.requestWith = (url, {cookies}) async {
      final page = int.parse(Uri.parse(url).queryParameters['pn']!);
      pages.add(page);
      if (page == 2 && fail) return null;
      return body({
        'medias': [media(page)],
        'has_more': page == 1
      });
    };
    final scan = FavoriteScan(1, a);
    await expectLater(scan.read(), throwsA(isA<BiliApiException>()));
    expect(scan.complete, isFalse);
    expect(scan.tracks, hasLength(1));
    fail = false;
    await scan.read();
    expect(scan.complete, isTrue);
    expect(scan.tracks, hasLength(2));
    expect(pages, [1, 2, 2]);
  });

  test(
      'folders over 1000 are read completely and failed pages return no snapshot',
      () async {
    var calls = 0;
    BilibiliSdk.requestWith = (url, {cookies}) async {
      final page = int.parse(Uri.parse(url).queryParameters['pn']!);
      calls++;
      return body({
        'medias': [for (var i = 0; i < 20; i++) media((page - 1) * 20 + i)],
        'has_more': page < 52
      });
    };
    expect(await BilibiliSdk.favoriteTracks(1), hasLength(1040));
    expect(calls, 52);
    BilibiliSdk.requestWith =
        (url, {cookies}) async => Uri.parse(url).queryParameters['pn'] == '1'
            ? body({
                'medias': [media(1)],
                'has_more': true
              })
            : null;
    expect(await BilibiliSdk.favoriteTracks(1), isNull);
  });

  test('closing a scan or changing accounts prevents further pages', () async {
    var calls = 0;
    BilibiliSdk.requestWith = (url, {cookies}) async {
      calls++;
      return body({
        'medias': [media(1)],
        'has_more': true
      });
    };
    final scan = FavoriteScan(1, a);
    await scan.read(onProgress: () => scan.cancelled = true);
    expect(calls, 1);
    expect(scan.complete, isFalse);
    await BiliAccountStore.save(b);
    await expectLater(
        FavoriteScan(1, a).read(), throwsA(isA<BiliApiException>()));
  });

  test('a stale folder response is discarded after a new login', () async {
    final requested = Completer<void>();
    final response = Completer<String>();
    BilibiliSdk.requestWith = (url, {cookies}) {
      expect(Uri.parse(url).queryParameters['up_mid'], '${a.mid}');
      expect(cookies, contains(a.cookies));
      requested.complete();
      return response.future;
    };
    final pending = BilibiliSdk.favoriteFolders(a);
    await requested.future;
    await BiliAccountStore.save(b);
    response.complete(body({
      'list': [
        {'id': 55, 'title': 'Private folder', 'media_count': 1},
      ],
    }));
    expect(await pending, isNull);
    expect(await BilibiliSdk.favoriteFolders(a), isNull);
  });

  test('a stale favorite write cannot expire a renewed session', () async {
    const account = BiliAccount(
        cookies: 'SESSDATA=session; bili_jct=test', mid: 10, name: 'A');
    await BiliAccountStore.save(account);
    final requested = Completer<void>();
    final response = Completer<String>();
    BilibiliSdk.postWith = (url, fields, account) {
      requested.complete();
      return response.future;
    };
    final pending = BilibiliSdk.createFavoriteFolder(account, 'folder');
    final failure = expectLater(pending, throwsA(isA<BiliApiException>()));
    await requested.future;
    await BiliAccountStore.save(account);
    response.complete('{"code":-101}');
    await failure;
    expect(BiliAccountStore.current.value, same(account));
    expect(BiliAccountStore.expired, isFalse);
  });

  Future<({int queued, String playlistId})> add(int folder,
          {String name = '默认收藏夹',
          bool recommend = false,
          List<Track>? tracks,
          BiliAccount account = a}) =>
      BiliFavorites.importSelection(
          account: account,
          folderId: folder,
          folderName: name,
          tracks: tracks ?? [track('BVsource$folder')],
          recommend: recommend,
          download: false);

  test('source IDs isolate equal names and reimport preserves custom names',
      () async {
    final unrelated = await DatabaseService.createPlaylist('默认收藏夹');
    final first = await add(101);
    final second = await add(102);
    expect(first.playlistId, isNot(second.playlistId));
    expect(first.playlistId, isNot(unrelated.id));
    final renamed = await add(101, name: '远端新名字');
    expect(renamed.playlistId, first.playlistId);
    var lists = await DatabaseService.getPlaylists();
    expect(lists.firstWhere((p) => p.id == first.playlistId).name, '远端新名字');
    await DatabaseService.renamePlaylist(first.playlistId, '我的名字');
    await add(101, name: '又改了');
    lists = await DatabaseService.getPlaylists();
    final local = lists.firstWhere((p) => p.id == first.playlistId);
    expect(local.name, '我的名字');
    expect(local.tracks, hasLength(1));
    await BiliAccountStore.save(b);
    final otherAccount = await add(101, account: b);
    expect(otherAccount.playlistId, isNot(first.playlistId));
  });

  test(
      'opted-in favourites seed recommendations without downloads and can opt out',
      () async {
    final song = track('BVseed');
    final result = await add(103, recommend: true, tracks: [song]);
    expect(result.queued, 0);
    expect(await DatabaseService.getDownloadedTracks(), isEmpty);
    expect(
        (await BiliFavorites.recommendationTracks(a.mid)).single.id, song.id);
    expect(await BiliFavorites.recommendationTracks(b.mid), isEmpty);
    await add(103);
    expect(await BiliFavorites.recommendationTracks(a.mid), isEmpty);
  });

  test('history paginates past nonmusic and ignores accidental starts',
      () async {
    final queries = <Map<String, String>>[];
    Map item(String id, String zone, int progress) => {
          'title': '《歌曲》',
          'tag_name': zone,
          'duration': 240,
          'progress': progress,
          'history': {'bvid': id, 'cid': 1, 'page': 1}
        };
    BilibiliSdk.requestWith = (url, {cookies}) async {
      final query = Uri.parse(url).queryParameters;
      queries.add(query);
      if (query['max'] == null) {
        return body({
          'list': [item('BVgame', '网络游戏', 100)],
          'cursor': {'max': 12, 'view_at': 34, 'business': 'archive'}
        });
      }
      return body({
        'list': [item('BVbrief', '音乐现场', 1), item('BVmusic', '音乐现场', -1)],
        'cursor': {'max': 0}
      });
    };
    final watched = await BilibiliSdk.watchHistory();
    expect(watched!.map((t) => t.bvid), ['BVmusic']);
    expect(queries, hasLength(2));
    expect(queries[1]['max'], '12');
    expect(queries[1]['view_at'], '34');
  });

  test('history is opt-in per account and logout cannot reuse its cache',
      () async {
    var calls = 0;
    RecommendationEngine.historyWith = ({account}) async {
      expect(account, same(a));
      calls++;
      return [track('BVwatched')];
    };
    expect(await RecommendationEngine.accountHistory(), isEmpty);
    expect(calls, 0);
    await BiliAccountStore.setHistoryEnabled(a, true);
    expect(await RecommendationEngine.accountHistory(), hasLength(1));
    await BiliAccountStore.logOut();
    expect(await RecommendationEngine.accountHistory(), isEmpty);
    await BiliAccountStore.save(b);
    expect(await RecommendationEngine.accountHistory(), isEmpty);
    expect(calls, 1);
  });

  test('an in-flight history request cannot return another account data',
      () async {
    await BiliAccountStore.setHistoryEnabled(a, true);
    final gate = Completer<List<Track>?>();
    RecommendationEngine.historyWith = ({account}) => gate.future;
    final pending = RecommendationEngine.accountHistory();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await BiliAccountStore.save(b);
    gate.complete([track('BVold')]);
    expect(await pending, isEmpty);
    expect(await RecommendationEngine.accountHistory(), isEmpty);
  });

  test('clearing recommendation history discards its pending response',
      () async {
    await BiliAccountStore.setHistoryEnabled(a, true);
    final started = Completer<void>();
    final response = Completer<List<Track>?>();
    RecommendationEngine.historyWith = ({account}) {
      started.complete();
      return response.future;
    };
    final pending = RecommendationEngine.accountHistory();
    await started.future;

    RecommendationEngine.clearAccountData();
    final refreshed = track('BVfresh');
    RecommendationEngine.historyWith = ({account}) async => [refreshed];
    expect(await RecommendationEngine.accountHistory(), [refreshed]);

    response.complete([track('BVold')]);
    expect(await pending, isEmpty);
    expect(await RecommendationEngine.accountHistory(), [refreshed]);
  });

  test('an expired authenticated request updates account state', () async {
    BilibiliSdk.requestWith = (url, {cookies}) async => '{"code":-101}';
    expect(await BilibiliSdk.accountFor(a.cookies), isNull);
    expect(BiliAccountStore.current.value, isNull);
    expect(BiliAccountStore.expired, isTrue);
    await BiliAccountStore.save(b);
    // A late response for A is not allowed to expire B.
    await BiliAccountStore.expire(a);
    expect(BiliAccountStore.current.value, same(b));
  });

  test('a public audio lookup retries anonymously after login expiry',
      () async {
    final requests = <({String url, String? cookies})>[];
    BilibiliSdk.requestWith = (url, {cookies}) async {
      requests.add((url: url, cookies: cookies));
      if (cookies != null) return '{"code":-101}';
      return body({
        'dash': {
          'audio': [
            {'id': 30232, 'baseUrl': 'https://example.com/public-audio'}
          ]
        }
      });
    };

    final stream = await BilibiliSdk.fetchAudioStream('BV1TEST', 123);

    expect(stream?['url'], 'https://example.com/public-audio');
    expect(requests.map((r) => r.cookies), [a.cookies, null]);
    expect(requests.last.url, requests.first.url);
    expect(BiliAccountStore.current.value, isNull);
    expect(BiliAccountStore.expired, isTrue);
  });

  test('expiration from the old account cannot overwrite a pending login',
      () async {
    final signIn = BiliAccountStore.save(b);
    final staleResponse = BiliAccountStore.expire(a);
    await Future.wait([signIn, staleResponse]);

    expect(BiliAccountStore.current.value, same(b));
    expect(BiliAccountStore.expired, isFalse);
    final path =
        await StoreFiles.pathOf('bilibeat_private/bilibeat_account.json');
    final saved =
        StoreFiles.unwrap(jsonDecode(await File(path).readAsString()));
    expect(BiliAccount.fromMap(saved)?.mid, b.mid);
  });

  test('subtitle cache is isolated by login, including cached absence',
      () async {
    var lists = 0;
    BilibiliSdk.requestWith = (url, {cookies}) async {
      if (url.contains('/player/')) {
        lists++;
        return body({
          'subtitle': {
            'subtitles': BiliAccountStore.current.value?.mid == a.mid
                ? []
                : [
                    {
                      'lan': 'ai-zh',
                      'type': 1,
                      'subtitle_url': 'https://i0.hdslb.com/subtitle'
                    }
                  ]
          }
        });
      }
      return jsonEncode({
        'body': [
          {'from': 0, 'to': 2, 'content': '一行歌词'}
        ]
      });
    };
    expect(await BilibiliSdk.fetchSubtitles('BVcache', cid: 1), isNull);
    expect(await BilibiliSdk.fetchSubtitles('BVcache', cid: 1), isNull);
    expect(lists, 1);
    await BiliAccountStore.save(b);
    expect((await BilibiliSdk.fetchSubtitles('BVcache', cid: 1))!.lines,
        hasLength(1));
    expect(lists, 2);
    await BiliAccountStore.logOut();
    expect(await BilibiliSdk.fetchSubtitles('BVcache', cid: 1), isNull);
  });

  test('subtitle callers share a lookup only within the same login', () async {
    final oldStarted = Completer<void>();
    final oldReply = Completer<void>();
    final newStarted = Completer<void>();
    final newReply = Completer<void>();
    final oldRevision = BiliAccountStore.revision;
    var lists = 0;
    var files = 0;
    BilibiliSdk.requestWith = (url, {cookies}) async {
      if (url.contains('/player/')) {
        lists++;
        final oldLogin = oldRevision == BiliAccountStore.revision;
        final started = oldLogin ? oldStarted : newStarted;
        if (!started.isCompleted) started.complete();
        await (oldLogin ? oldReply : newReply).future;
        return body({
          'subtitle': {
            'subtitles': [
              {'lan': 'zh-CN', 'subtitle_url': 'https://i0.hdslb.com/subtitle'}
            ],
          },
        });
      }
      files++;
      return '{"body":[{"from":0,"to":2,"content":"一行歌词"}]}';
    };

    Future<Subtitles?> request() =>
        BilibiliSdk.fetchSubtitles('BVoverlap', cid: 1);
    final old = request();
    final sameOld = request();
    await oldStarted.future;
    await BiliAccountStore.logOut();
    await BiliAccountStore.save(a);
    final refreshed = request();
    await newStarted.future;
    oldReply.complete();
    expect(await old, isNull);
    expect(await sameOld, isNull);
    final joined = request();
    newReply.complete();

    final result = await refreshed;
    expect(result?.lines.single.text, '一行歌词');
    expect(await joined, same(result));
    expect(await request(), same(result));
    expect(lists, 2);
    expect(files, 1);
  });

  test('accepting an import queues only the chosen parts', () async {
    ImportDownloadQueue.resetForTest();
    await ImportDownloadQueue.cancelAll();
    final selected = Track.fromMap(
        {...track('BVparts').toMap(), 'id': 'BVparts_p2', 'cid': 2});
    final downloaded = <String>[];
    ImportDownloadQueue.downloadWith = (t) async {
      downloaded.add(t.id);
      return true;
    };
    final result = await BiliFavorites.importSelection(
        account: a,
        folderId: 999,
        folderName: '只选第二首',
        tracks: [selected],
        recommend: false,
        download: true);
    expect(result.queued, 1);
    await waitFor(() => ImportDownloadQueue.status.value.pending == 0);
    expect(downloaded, ['BVparts_p2']);
    ImportDownloadQueue.resetForTest();
  });
}

import 'dart:async';
import 'dart:convert';

import 'package:bilibeats/services/bili_http.dart';
import 'package:bilibeats/services/bilibili_sdk.dart';
import 'package:bilibeats/services/wbi_signer.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';

/// How requests to Bilibili are formed and how its answers are read —
/// offline: the signer falls back to its built-in keys.
void main() {
  test('only the scheme of an address is made secure', () {
    expect(
        secureUrl('http://i0.hdslb.com/a.jpg'), 'https://i0.hdslb.com/a.jpg');
    expect(secureUrl('//i0.hdslb.com/a.jpg'), 'https://i0.hdslb.com/a.jpg');
    expect(secureUrl('https://cdn/x?from=http://y'),
        'https://cdn/x?from=http://y');
    expect(
        secureUrl('http://cdn/x?from=http://y'), 'https://cdn/x?from=http://y');
    expect(secureUrl(''), '');
  });

  setUpAll(useHermeticHttp);

  test('overlapping hints share requests and incomplete hints can be retried',
      () async {
    const bvid = 'BV1Shared123';
    final response = Completer<void>();
    var requests = 0;
    BilibiliSdk.requestWith = (url, {cookies}) async {
      requests++;
      await response.future;
      return Uri.parse(url).path.endsWith('/tag')
          ? '{"code":0,"data":[]}'
          : '{"code":0,"data":{"desc":"同一首歌"}}';
    };
    addTearDown(() => BilibiliSdk.requestWith = null);

    final first = BilibiliSdk.fetchVideoHints(bvid);
    final second = BilibiliSdk.fetchVideoHints(bvid);
    response.complete();
    final hints = await Future.wait([first, second]);
    expect(requests, 2);
    expect(hints.first.description, '同一首歌');
    expect(identical(hints.first, hints.last), isTrue);
    expect(hints.first.complete, isFalse);

    await BilibiliSdk.fetchVideoHints(bvid);
    expect(requests, 4);
  });

  test('part hints and direct lookup share public video metadata', () async {
    const bvid = 'BV1CrossPart';
    final response = Completer<void>();
    final requests = <String, int>{};
    BilibiliSdk.requestWith = (url, {cookies}) async {
      final path = Uri.parse(url).path;
      requests.update(path, (count) => count + 1, ifAbsent: () => 1);
      await response.future;
      return jsonEncode({
        'code': 0,
        'data': switch (path) {
          '/x/web-interface/view' => {
              'bvid': bvid,
              'title': 'Direct match',
              'desc': 'Shared description',
            },
          '/x/web-interface/view/detail/tag' => [],
          _ => {},
        },
      });
    };
    addTearDown(() => BilibiliSdk.requestWith = null);

    final first = BilibiliSdk.fetchVideoHints(bvid, cid: 1);
    final second = BilibiliSdk.fetchVideoHints(bvid, cid: 2);
    final direct = BilibiliSdk.fetchVideoInfo(bvid);
    response.complete();

    for (final result in await Future.wait([first, second])) {
      expect(result.description, 'Shared description');
      expect(result.complete, isTrue);
    }
    expect((await direct).single.title, 'Direct match');
    expect(requests, {
      '/x/web-interface/view': 1,
      '/x/web-interface/view/detail/tag': 1,
      '/x/player/wbi/v2': 2,
    });
  });

  group('video ids in a search', () {
    test('a BV number is found alone, in a link and in share text', () {
      expect(BilibiliSdk.extractBvOrAvId('BV1xx411c7mD'), 'BV1xx411c7mD');
      expect(BilibiliSdk.extractBvOrAvId('bv1xx411c7mD'), 'BV1xx411c7mD');
      expect(
        BilibiliSdk.extractBvOrAvId(
            'https://www.bilibili.com/video/BV1xx411c7mD?p=2'),
        'BV1xx411c7mD',
      );
      expect(
        BilibiliSdk.extractBvOrAvId('【周深】大鱼 https://b23.tv/BV1xx411c7mD'),
        'BV1xx411c7mD',
      );
    });

    test('an av number is found alone and in a link', () {
      expect(BilibiliSdk.extractBvOrAvId('av170001'), '170001');
      expect(
        BilibiliSdk.extractBvOrAvId('https://www.bilibili.com/video/av170001/'),
        '170001',
      );
    });

    test('words that merely contain "bv" or "av" are not ids', () {
      for (final query in [
        'subversiveness',
        'obviousnessxyz',
        'wav24bit 无损',
        'nav2 导航',
        'Java8 教程',
        'BV2xx411c7mD', // every BV number starts BV1
        'BV1xx411c7mDextra',
      ]) {
        expect(BilibiliSdk.extractBvOrAvId(query), isNull, reason: query);
      }
    });

    test('a video found by id needs no second page', () async {
      BilibiliSdk.requestWith = (url, {cookies}) async {
        final uri = Uri.parse(url);
        expect(uri.path, '/x/web-interface/view');
        expect(uri.queryParameters['bvid'], 'BV1xx411c7mD');
        return jsonEncode({
          'code': 0,
          'data': {'bvid': 'BV1xx411c7mD', 'title': 'Direct match'},
        });
      };
      addTearDown(() => BilibiliSdk.requestWith = null);

      final result = await BilibiliSdk.startSearch('BV1xx411c7mD');
      expect(result.tracks.single.title, 'Direct match');
      expect(result.next, isNull);
    });

    test('an AV-like keyword pages using the first search’s filter', () async {
      const query = 'AV1 编码';
      var allowMusicResults = false;
      final requests = <({int page, bool musicOnly})>[];
      BilibiliSdk.requestWith = (url, {cookies}) async {
        final uri = Uri.parse(url);
        if (uri.path.endsWith('/view')) return '{"code":-404}';
        expect(uri.path, endsWith('/search/type'));
        final page = int.parse(uri.queryParameters['page']!);
        final musicOnly = uri.queryParameters.containsKey('tids');
        requests.add((page: page, musicOnly: musicOnly));
        return jsonEncode({
          'code': 0,
          'data': {
            'result': [
              if (!musicOnly || allowMusicResults)
                {'bvid': 'test-$page', 'title': 'Match $page'},
            ],
          },
        });
      };
      addTearDown(() => BilibiliSdk.requestWith = null);

      final first = await BilibiliSdk.startSearch(query);
      expect(first.tracks.single.title, 'Match 1');
      allowMusicResults = true;
      await BilibiliSdk.search(query);
      expect((await first.next!(2)).tracks.single.title, 'Match 2');
      expect(requests, [
        (page: 1, musicOnly: true),
        (page: 1, musicOnly: false),
        (page: 1, musicOnly: true),
        (page: 2, musicOnly: false),
      ]);
    });
  });

  group('keyword search fallback', () {
    test('superseded pagination does not start another endpoint request',
        () async {
      var cancelled = false;
      final pageStarted = Completer<void>();
      final pageResponse = Completer<String>();
      final pages = <int>[];
      BilibiliSdk.requestWith = (url, {cookies}) async {
        final uri = Uri.parse(url);
        final page = int.parse(uri.queryParameters['page']!);
        pages.add(page);
        expect(uri.path, endsWith('/wbi/search/type'));
        if (page == 1) {
          return jsonEncode({
            'code': 0,
            'data': {
              'result': [
                {'bvid': 'first-result', 'title': 'First result'},
              ],
            },
          });
        }
        pageStarted.complete();
        return pageResponse.future;
      };
      addTearDown(() => BilibiliSdk.requestWith = null);
      final first = await BilibiliSdk.startSearch('superseded',
          isCancelled: () => cancelled);
      final pending = first.next!(2);
      await pageStarted.future;
      cancelled = true;
      pageResponse.complete('{"code":-500}');
      expect((await pending).tracks, isEmpty);
      expect(pages, [1, 2]);
    });

    test('general search supplies and pages music when video APIs fail',
        () async {
      final paths = <String>[];
      BilibiliSdk.requestWith = (url, {cookies}) async {
        final uri = Uri.parse(url);
        paths.add(uri.path);
        expect(uri.queryParameters['keyword'], 'Taylor Swift');
        if (uri.path.endsWith('/wbi/search/type')) return '{"code":-352}';
        if (uri.path.endsWith('/search/type')) return null;
        expect(cookies, isNull);
        expect(uri.queryParameters['tids'], '3');
        final page = int.parse(uri.queryParameters['page']!);
        return jsonEncode({
          'code': 0,
          'data': {
            'page': page,
            'numPages': 50,
            'pageinfo': {
              'video': {'pages': 2},
            },
            'result': [
              {
                'result_type': 'media_ft',
                'data': [
                  {'bvid': 'other-content'}
                ],
              },
              {
                'result_type': 'video',
                'data': [
                  {
                    'bvid': 'page-$page',
                    'title': '<em>Taylor Swift</em> &amp; band',
                    'duration': '3:45',
                  },
                ],
              },
            ],
          },
        });
      };
      addTearDown(() => BilibiliSdk.requestWith = null);

      final result = await BilibiliSdk.startSearch('Taylor Swift');
      expect(result.tracks.single.title, 'Taylor Swift & band');
      expect(result.tracks.single.duration, 225);
      expect(result.tracks.single.bvid, 'page-1');
      final second = await result.next!(2);
      expect(second.tracks.single.bvid, 'page-2');
      expect(second.hasMore, isFalse);
      expect(paths, [
        '/x/web-interface/wbi/search/type',
        '/x/web-interface/search/type',
        '/x/web-interface/wbi/search/type',
        '/x/web-interface/search/type',
        '/x/web-interface/search/all/v2',
        '/x/web-interface/search/all/v2',
      ]);
    });

    test('general search can finish while the video endpoint is stalled',
        () async {
      final stalled = Completer<String?>();
      final requestStarted = Completer<void>();
      BilibiliSdk.requestWith = (url, {cookies}) async {
        final uri = Uri.parse(url);
        if (uri.path.endsWith('/search/type')) {
          if (!requestStarted.isCompleted) requestStarted.complete();
          return stalled.future;
        }
        return '{"code":0,"data":{"result":[{"result_type":"video",'
            '"data":[{"bvid":"general","title":"Found first"}]}]}}';
      };
      addTearDown(() {
        stalled.complete(null);
        BilibiliSdk.requestWith = null;
      });
      final result = await BilibiliSdk.startSearch('slow video endpoint');
      expect(requestStarted.isCompleted, isTrue);
      expect(stalled.isCompleted, isFalse);
      expect(result.tracks.single.title, 'Found first');
    });

    test('general search stops if the server repeats the first page', () async {
      BilibiliSdk.requestWith = (url, {cookies}) async {
        if (!Uri.parse(url).path.endsWith('/search/all/v2')) return null;
        return '{"code":0,"data":{"page":1,"numPages":2,'
            '"result":[{"result_type":"video","data":[{"bvid":"first"}]}]}}';
      };
      addTearDown(() => BilibiliSdk.requestWith = null);
      final result = await BilibiliSdk.startSearch('repeated first page');
      final second = await result.next!(2);
      expect(second.tracks, isEmpty);
      expect(second.hasMore, isFalse);
    });

    test('pagination switches endpoints when a later video page is refused',
        () async {
      final requests = <String>[];
      BilibiliSdk.requestWith = (url, {cookies}) async {
        final uri = Uri.parse(url);
        final page = int.parse(uri.queryParameters['page']!);
        expect(uri.queryParameters['tids'], '3');
        final general = uri.path.endsWith('/search/all/v2');
        requests.add('${general ? 'general' : 'video'}:$page');
        if (!general && page > 1) return '{"code":-412}';
        final videos = [
          {'bvid': 'song-$page', 'title': 'Song $page'},
        ];
        return jsonEncode({
          'code': 0,
          'data': {
            'page': page,
            'numPages': 3,
            'result': general
                ? [
                    {'result_type': 'video', 'data': videos}
                  ]
                : videos,
          },
        });
      };
      addTearDown(() => BilibiliSdk.requestWith = null);

      final result = await BilibiliSdk.startSearch('available first page');
      expect(result.tracks.single.title, 'Song 1');
      final second = await result.next!(2);
      expect(second.tracks.single.title, 'Song 2');
      final third = await result.next!(3);
      expect(third.tracks.single.title, 'Song 3');
      expect(third.hasMore, isFalse);
      expect(requests,
          ['video:1', 'video:2', 'video:2', 'general:2', 'general:3']);
    });

    test('unexpected and challenged responses never count as empty', () async {
      BilibiliSdk.requestWith = (url, {cookies}) async =>
          switch (Uri.parse(url).path) {
            '/x/web-interface/wbi/search/type' => '<html>Unavailable</html>',
            '/x/web-interface/search/type' => '{"code":0,"data":{}}',
            _ => '{"code":0,"data":{"v_voucher":"challenge","result":[]}}',
          };
      addTearDown(() => BilibiliSdk.requestWith = null);
      await expectLater(
          BilibiliSdk.search('music'), throwsA(isA<BiliApiException>()));
    });
  });

  group('risk control', () {
    test('the refusal codes are recognised', () {
      expect(BilibiliSdk.isRiskControlled('{"code":-352}'), isTrue);
      expect(
          BilibiliSdk.isRiskControlled('{"code": 412, "data": null}'), isTrue);
    });

    test('code 0 with a captcha voucher and no results is a refusal', () {
      expect(
        BilibiliSdk.isRiskControlled('{"code":0,"data":{"v_voucher":"abc"}}'),
        isTrue,
      );
    });

    test('an ordinary answer, an empty one and non-JSON are not', () {
      expect(
        BilibiliSdk.isRiskControlled('{"code":0,"data":{"result":[]}}'),
        isFalse,
      );
      expect(BilibiliSdk.isRiskControlled('{"code":0,"data":{}}'), isFalse);
      expect(BilibiliSdk.isRiskControlled('<html>'), isFalse);
      expect(BilibiliSdk.isRiskControlled(null), isFalse);
    });
  });

  group('recognised music', () {
    test('artists come as one string, split on its separators', () {
      final live = BilibiliSdk.parseRecognisedMusic(
          {'music_title': '如烟 (Live)', 'origin_artist': '五月天,周深'});
      expect(live.title, '如烟 (Live)');
      expect(live.artists, ['五月天', '周深']);

      expect(
        BilibiliSdk.parseRecognisedMusic({'origin_artist': '宋雨琦/五月天'}).artists,
        ['宋雨琦', '五月天'],
      );
    });

    test('an answer without them is no music', () {
      final none = BilibiliSdk.parseRecognisedMusic({'mv_bvid': 'x'});
      expect(none.title, isEmpty);
      expect(none.artists, isEmpty);
    });

    test('the detail page names the same music, for the part it is in', () {
      // As x/web-interface/view/detail answers (the 周深《人间》 stream).
      final detail = {
        'Tags': [
          {
            'tag_name': '发现《人间》',
            'tag_type': 'bgm',
            'music_id': 'MA406539462055598770',
            'jump_url': 'https://music.bilibili.com/h5/music-detail'
                '?music_id=MA406539462055598770&cid=32725075549&aid=1',
          },
          {'tag_name': '周深', 'tag_type': 'old_channel', 'music_id': ''},
        ],
      };
      expect(BilibiliSdk.recognisedMusicIdIn(detail, 32725075549),
          'MA406539462055598770');
      // Another part of the video: not its music.
      expect(BilibiliSdk.recognisedMusicIdIn(detail, 7), isEmpty);
      // No music recognised, and an answer that says nothing either way.
      expect(BilibiliSdk.recognisedMusicIdIn({'Tags': []}, 7), isEmpty);
      expect(BilibiliSdk.recognisedMusicIdIn({}, 7), isNull);
    });
  });

  group('WBI signature', () {
    test('what is sent is what was signed', () async {
      final signed = await WbiSigner.signParams({
        'keyword': "Hello! (Don't) *stop*",
        'page': 1,
      });

      // The characters the signature skips are not sent either.
      expect(signed['keyword'], 'Hello Dont stop');

      // Recompute the signature from the parameters as a caller sends them.
      final sent = Map.of(signed)..remove('w_rid');
      final query = (sent.keys.toList()..sort())
          .map((k) => '${Uri.encodeComponent(k)}='
              '${Uri.encodeComponent(sent[k].toString())}')
          .join('&');
      // Offline, the signer uses its built-in keys.
      const img = '7057082772594611a917024e0f065363';
      const sub = '0a6e0388df634f1ca668482436d4001c';
      final mixin = WbiSigner.mixinKeyEncTab
          .map((n) => (img + sub)[n])
          .join()
          .substring(0, 32);
      expect(
          signed['w_rid'], md5.convert(utf8.encode(query + mixin)).toString());
    });

    test('a keyword without those characters is sent unchanged', () async {
      final signed = await WbiSigner.signParams({'keyword': '周杰伦 晴天'});
      expect(signed['keyword'], '周杰伦 晴天');
    });
  });
}

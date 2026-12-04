import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bilibeats/models/subtitles.dart';
import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/models/video_hints.dart';
import 'package:bilibeats/services/accompaniment.dart';
import 'package:bilibeats/services/bili_account.dart';
import 'package:bilibeats/services/bili_favorites.dart';
import 'package:bilibeats/services/bilibili_sdk.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:bilibeats/services/download_favorites.dart';
import 'package:bilibeats/services/lyrics_engine.dart';
import 'package:bilibeats/services/prefs.dart';
import 'package:bilibeats/services/song_judge.dart';
import 'package:bilibeats/services/song_reader.dart';
import 'package:bilibeats/services/track_naming.dart';
import 'package:bilibeats/services/wbi_signer.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';

Uint8List _buildMinimalModernModel({
  int hidden = 4,
  int layers = 0,
  int heads = 2,
  int head = 4,
  int vocabSize = 10,
  int? overrideHeaderLength,
  bool omitTensorBytes = false,
  bool emptyShape = false,
  int songBias2Bits = 0x4500, // 5.0
  int outBias1Bits = 0x4500, // 5.0
}) {
  final blob = BytesBuilder(copy: false);
  final tensors = <Map<String, Object>>[];

  void addTensor(String name, List<int> shape, [List<int>? fp16Override]) {
    final offset = blob.length;
    final count = shape.isEmpty ? 0 : shape.fold<int>(1, (a, b) => a * b);
    if (!omitTensorBytes) {
      final bytes = ByteData(count * 2);
      for (var i = 0; i < count; i++) {
        final bits = fp16Override != null && i < fp16Override.length
            ? fp16Override[i]
            : 0;
        bytes.setUint16(i * 2, bits, Endian.little);
      }
      blob.add(bytes.buffer.asUint8List());
      while (blob.length % 4 != 0) {
        blob.addByte(0);
      }
    }
    tensors.add({'name': name, 'shape': shape, 'offset': offset});
  }

  final ones = List<int>.filled(hidden, 0x3C00); // 1.0 in fp16
  addTensor('bert.embeddings.tok_embeddings.weight', [vocabSize, hidden]);
  addTensor('seg.weight', [6, hidden]);
  addTensor('dur.weight', [10, hidden]);
  addTensor('feat.weight', [hidden, 13]);
  addTensor('feat.bias', [hidden]);
  addTensor('bert.embeddings.norm.weight', [hidden], ones);
  addTensor('bert.final_norm.weight', [hidden], ones);
  addTensor('song.weight', [3, head]);
  addTensor('song.bias', const [3], [0, 0, songBias2Bits]);
  addTensor('width.weight', const [41, 16]);
  addTensor('proj.0.weight', [head, 3 * head + 16]);
  addTensor('cross.norm1.weight', [head], ones);
  addTensor('cross.self_attn.in_proj_weight', [3 * head, head]);
  addTensor('cross.self_attn.in_proj_bias', [3 * head]);
  addTensor('cross.self_attn.out_proj.weight', [head, head]);
  addTensor('cross.norm2.weight', [head], ones);
  addTensor('cross.linear1.weight', [2 * head, head]);
  addTensor('cross.linear2.weight', [head, 2 * head]);
  addTensor('out.weight', [3, head]);
  addTensor(
    'out.bias',
    emptyShape ? const <int>[] : const [3],
    emptyShape ? null : [0, outBias1Bits, 0],
  );

  final headerBytes = utf8.encode(jsonEncode({
    'arch': 'modernbert',
    'hidden': hidden,
    'layers': layers,
    'heads': heads,
    'head': head,
    'tensors': tensors,
  }));
  final paddedHeader = Uint8List.fromList([
    ...headerBytes,
    ...List<int>.filled((4 - (headerBytes.length + 4) % 4) % 4, 0x20),
  ]);
  final lenBytes = ByteData(4)
    ..setUint32(0, overrideHeaderLength ?? paddedHeader.length, Endian.little);
  return Uint8List.fromList([
    ...lenBytes.buffer.asUint8List(),
    ...paddedHeader,
    ...blob.takeBytes(),
  ]);
}

String _minimalVocab({int cls = 0, int sep = 1, int unk = 2}) => jsonEncode({
      'tokens': const [
        '<cls>',
        '<sep>',
        '<unk>',
        '▁',
        '周',
        '深',
        '《',
        '大',
        '鱼',
        '》'
      ],
      'merges': const <List<String>>[],
      'cls': cls,
      'sep': sep,
      'unk': unk,
    });

void main() {
  late Directory docs;
  const accountA = BiliAccount(
      cookies: 'SESSDATA=tokenA; bili_jct=csrfA', mid: 101, name: 'A');
  const accountB = BiliAccount(
      cookies: 'SESSDATA=tokenB; bili_jct=csrfB', mid: 202, name: 'B');

  setUpAll(() async {
    docs = await stubDocs('sdk_and_model_fixes');
    useHermeticHttp();
  });

  tearDown(() {
    BilibiliSdk.requestWith = null;
    BilibiliSdk.postWith = null;
    WbiSigner.resetForTest();
  });

  group('WbiSigner', () {
    test('rejects short WBI keys and non-Map payloads without caching',
        () async {
      WbiSigner.resetForTest();
      WbiSigner.navWith = () async => jsonEncode({
            'code': 0,
            'data': {
              'wbi_img': {
                'img_url': 'https://i0.hdslb.com/bfs/wbi/short.png',
                'sub_url': 'https://i0.hdslb.com/bfs/wbi/tiny.png',
              },
            },
          });

      final signed = await WbiSigner.signParams({'keyword': '大鱼'});
      final sent = Map.of(signed)..remove('w_rid');
      final query = (sent.keys.toList()..sort())
          .map((k) =>
              '${Uri.encodeComponent(k)}=${Uri.encodeComponent(sent[k].toString())}')
          .join('&');
      const fallbackImg = '7057082772594611a917024e0f065363';
      const fallbackSub = '0a6e0388df634f1ca668482436d4001c';
      final fallbackMixin = WbiSigner.mixinKeyEncTab
          .map((n) => (fallbackImg + fallbackSub)[n])
          .join()
          .substring(0, 32);
      expect(signed['w_rid'],
          md5.convert(utf8.encode(query + fallbackMixin)).toString());

      WbiSigner.resetForTest();
      WbiSigner.navWith = () async => jsonEncode({
            'code': 0,
            'data': {'wbi_img': <Object>[]},
          });
      final signedBadType = await WbiSigner.signParams({'keyword': '晴天'});
      expect(signedBadType['w_rid'], isNotEmpty);

      WbiSigner.resetForTest();
      const liveImg = '11111111111111111111111111111111';
      const liveSub = '22222222222222222222222222222222';
      WbiSigner.navWith = () async => jsonEncode({
            'code': 0,
            'data': {
              'wbi_img': {
                'img_url': 'https://i0.hdslb.com/bfs/wbi/$liveImg.png',
                'sub_url': 'https://i0.hdslb.com/bfs/wbi/$liveSub.png',
              },
            },
          });
      final signedLive = await WbiSigner.signParams({'keyword': '晴天'});
      final sentLive = Map.of(signedLive)..remove('w_rid');
      final queryLive = (sentLive.keys.toList()..sort())
          .map((k) =>
              '${Uri.encodeComponent(k)}=${Uri.encodeComponent(sentLive[k].toString())}')
          .join('&');
      final liveMixin = WbiSigner.mixinKeyEncTab
          .map((n) => (liveImg + liveSub)[n])
          .join()
          .substring(0, 32);
      expect(signedLive['w_rid'],
          md5.convert(utf8.encode(queryLive + liveMixin)).toString());
    });
  });

  group('BilibiliSdk', () {
    test('fetchAudioStream falls back anonymously when cookie expires (-101)',
        () async {
      await BiliAccountStore.save(accountA);
      final cookiesSeen = <String?>[];
      BilibiliSdk.requestWith = (url, {cookies}) async {
        cookiesSeen.add(cookies);
        if (cookies != null && cookies.isNotEmpty) {
          return jsonEncode({'code': -101, 'message': '账号未登录'});
        }
        return jsonEncode({
          'code': 0,
          'data': {
            'dash': {
              'audio': [
                {'id': 30232, 'baseUrl': 'https://example.com/public.m4s'}
              ],
            },
          },
        });
      };

      final stream = await BilibiliSdk.fetchAudioStream('BV1PUB', 123);
      expect(stream?['url'], 'https://example.com/public.m4s');
      expect(stream?.containsKey('unavailable'), isFalse);
      expect(cookiesSeen, [accountA.cookies, null]);
      expect(BiliAccountStore.current.value, isNull);
      expect(BiliAccountStore.expired, isTrue);

      // An anonymous -101 (no stale cookie to blame) still reports unavailable.
      BilibiliSdk.requestWith = (url, {cookies}) async =>
          jsonEncode({'code': -101, 'message': '账号未登录'});
      final anonRefused = await BilibiliSdk.fetchAudioStream('BV1VIP', 123);
      expect(anonRefused, {'unavailable': '账号未登录'});
    });

    test(
        'fetchVideoInfo throws BiliApiException on risk control / transient codes',
        () async {
      for (final body in [
        '{"code":-412,"message":"请求被拦截"}',
        '{"code":-352,"message":"风控"}',
        '{"code":412}',
        '{"code":-503}',
        '{"code":0,"data":{"v_voucher":"voucher_123"}}',
      ]) {
        BilibiliSdk.requestWith = (url, {cookies}) async => body;
        await expectLater(
          BilibiliSdk.fetchVideoInfo('BV1xx411c7mD'),
          throwsA(isA<BiliApiException>()),
          reason: body,
        );
      }

      for (final code in [-404, -400, 62002, 62004, 62012]) {
        BilibiliSdk.requestWith =
            (url, {cookies}) async => jsonEncode({'code': code});
        expect(await BilibiliSdk.fetchVideoInfo('BV1xx411c7mD'), isEmpty,
            reason: 'code $code');
      }

      BilibiliSdk.requestWith = (url, {cookies}) async => jsonEncode({
            'code': 0,
            'data': {
              'bvid': 'BV1PART',
              'title': '合集标题',
              'pic': 'https://i0.hdslb.com/p.jpg',
              'owner': {'name': 'UP'},
              'duration': 200,
              'pages': [
                {'cid': 1, 'page': 1, 'part': '   ', 'duration': 100},
                {'cid': 2, 'page': 2, 'part': '第二首', 'duration': 100},
              ],
            },
          });
      final parts = await BilibiliSdk.fetchVideoInfo('BV1PART');
      expect(parts, hasLength(2));
      expect(parts[0].title, '合集标题');
      expect(parts[0].isNamed, isFalse);
      expect(parts[1].title, '合集标题 - P2: 第二首');
    });

    test('related throws BiliApiException when code != 0', () async {
      BilibiliSdk.requestWith =
          (url, {cookies}) async => jsonEncode({'code': -503});
      await expectLater(
        BilibiliSdk.related('BV1xx411c7mD'),
        throwsA(isA<BiliApiException>()),
      );
    });

    test(
        'favoritePage handles empty null medias and FavoriteScan caps stalled empty loops',
        () async {
      await BiliAccountStore.save(accountA);
      BilibiliSdk.requestWith = (url, {cookies}) async => jsonEncode({
            'code': 0,
            'data': {'medias': null, 'has_more': false},
          });
      final emptyPage = await BilibiliSdk.favoritePage(1, 1);
      expect(emptyPage.tracks, isEmpty);
      expect(emptyPage.hasMore, isFalse);

      var calls = 0;
      BilibiliSdk.requestWith = (url, {cookies}) async {
        calls++;
        return jsonEncode({
          'code': 0,
          'data': {
            'medias': [
              {'type': 2, 'bvid': 'BV1gone', 'attr': 9, 'title': '已失效视频'}
            ],
            'has_more': true,
          },
        });
      };
      final scan = FavoriteScan(1, accountA);
      await expectLater(scan.read(), throwsA(isA<BiliApiException>()));
      expect(scan.complete, isFalse);
      expect(calls, lessThanOrEqualTo(10));
    });

    test(
        'direct video search returns no continuation and unescapeHtml ignores surrogates',
        () async {
      BilibiliSdk.requestWith = (url, {cookies}) async {
        if (url.contains('/x/web-interface/view')) {
          return jsonEncode({
            'code': 0,
            'data': {
              'bvid': 'BV1abc123XYZ',
              'cid': 101,
              'title': 'Direct Song',
              'owner': {'name': 'UP'},
              'pic': '',
              'duration': 180,
            },
          });
        }
        return null;
      };
      final result = await BilibiliSdk.startSearch('BV1abc123XYZ');
      expect(result.tracks, hasLength(1));
      expect(result.next, isNull);

      expect(
        BilibiliSdk.unescapeHtml('&#55296;&#xDFFF;&#x5927;&#38;&amp;'),
        '&#55296;&#xDFFF;大&&',
      );
    });
  });

  group('BiliAccountStore', () {
    test('cookieValue skips empty entries', () {
      expect(
        BiliAccount.cookieValue(
            'SESSDATA=; SESSDATA=xyz; bili_jct=', 'SESSDATA'),
        'xyz',
      );
      expect(
          BiliAccount.cookieValue('SESSDATA= ; foo=bar', 'SESSDATA'), isNull);
    });

    test('save and expire are serialized with monotonic revisions', () async {
      await BiliAccountStore.save(accountA);
      final saveFuture = BiliAccountStore.save(accountB);
      final expireFuture = BiliAccountStore.expire(accountA);
      await Future.wait([saveFuture, expireFuture]);

      expect(BiliAccountStore.current.value, same(accountB));
      expect(BiliAccountStore.expired, isFalse);

      final onDisk =
          await File('${docs.path}/bilibeat_private/bilibeat_account.json')
              .readAsString();
      expect(onDisk, contains('tokenB'));
      expect(onDisk, isNot(contains('"expired":true')));
    });
  });

  group('DownloadFavorites', () {
    test(
        'recovers when stored folder is deleted remotely and skips unavailable videos',
        () async {
      await BiliAccountStore.save(accountA);
      await Prefs.set('downloadFavoriteFolder:${accountA.mid}', 999);

      const validTrack = Track(
        id: 'BV1valid1_p1',
        bvid: 'BV1valid1',
        cid: 1,
        title: 'valid',
        rawTitle: 'valid',
        uploader: 'up',
        coverUrl: '',
        duration: 100,
      );
      const goneTrack = Track(
        id: 'BV1gone_p1',
        bvid: 'BV1gone',
        cid: 2,
        title: 'gone',
        rawTitle: 'gone',
        uploader: 'up',
        coverUrl: '',
        duration: 100,
      );
      await DatabaseService.saveDownloadedTrack(validTrack);
      await DatabaseService.saveDownloadedTrack(goneTrack);

      var created = false;
      final addedRids = <String>[];
      BilibiliSdk.requestWith = (url, {cookies}) async {
        if (url.contains('list-all')) {
          return jsonEncode({
            'code': 0,
            'data': {
              'list': created
                  ? [
                      {
                        'id': 456,
                        'title': DownloadFavorites.folderName,
                        'media_count': 0,
                      }
                    ]
                  : const <Object>[],
            },
          });
        }
        if (url.contains('bvid=BV1gone')) {
          return jsonEncode({'code': -404, 'message': '啥都木有'});
        }
        if (url.contains('bvid=BV1valid1')) {
          return jsonEncode({
            'code': 0,
            'data': {'aid': 888},
          });
        }
        return null;
      };
      BilibiliSdk.postWith = (url, fields, sentAccount) async {
        if (url.endsWith('/folder/add')) {
          created = true;
          return jsonEncode({
            'code': 0,
            'data': {'id': 456},
          });
        }
        if (url.endsWith('/resource/deal')) {
          addedRids.add(fields['rid']!);
          return jsonEncode({'code': 0});
        }
        return jsonEncode({'code': 0});
      };

      expect(await DownloadFavorites.enable(accountA), 456);
      await DownloadFavorites.sync(accountA);
      expect(addedRids, ['888']);

      await DownloadFavorites.disable(accountA);
      expect(await DownloadFavorites.enabled(accountA), isFalse);
      await expectLater(
        DownloadFavorites.enable(accountB),
        throwsA(isA<BiliApiException>()),
      );
    });
  });

  group('SongReader & SongJudge', () {
    test('SongReader.load rejects malformed buffers and validates bounds', () {
      expect(
        () => SongReader.load(Uint8List(2), _minimalVocab(), ''),
        throwsFormatException,
      );
      expect(
        () => SongReader.load(
          _buildMinimalModernModel(overrideHeaderLength: 999999),
          _minimalVocab(),
          '',
        ),
        throwsFormatException,
      );
      expect(
        () => SongReader.load(
          _buildMinimalModernModel(hidden: 0),
          _minimalVocab(),
          '',
        ),
        throwsFormatException,
      );
      expect(
        () => SongReader.load(
          _buildMinimalModernModel(hidden: 6, heads: 4),
          _minimalVocab(),
          '',
        ),
        throwsFormatException,
      );
      expect(
        () => SongReader.load(
          _buildMinimalModernModel(emptyShape: true),
          _minimalVocab(),
          '',
        ),
        throwsFormatException,
      );
      expect(
        () => SongReader.load(
          _buildMinimalModernModel(omitTensorBytes: true),
          _minimalVocab(),
          '',
        ),
        throwsFormatException,
      );

      final badRowReader = SongReader.load(
        _buildMinimalModernModel(),
        _minimalVocab(cls: 99),
        '周深\r\n邓紫棋\r\n',
      );
      expect(
        () => badRowReader.read(title: '周深《大鱼》', uploader: 'UP'),
        throwsRangeError,
      );
    });

    test(
        '_bpe treats tab/newline/cr as space instead of SEP and trims uploader',
        () {
      final reader = SongReader.load(
        _buildMinimalModernModel(),
        _minimalVocab(),
        '周深\r\n邓紫棋\r\n',
      );
      final tokens = reader.bpeTokensForTest('周深\t《大鱼》\n\r');
      // sep=1 appears only once at the end, never mid-title.
      expect(tokens.where((id) => id == 1), hasLength(1));
      expect(tokens.last, 1);
      // <cls>, ▁, 周, 深, ▁(\t), 《, 大, 鱼, 》, ▁(\n), ▁(\r), <sep>
      expect(tokens, [0, 3, 4, 5, 3, 6, 7, 8, 9, 3, 3, 1]);

      final reading = reader.read(
        title: '《大鱼》',
        uploader: '  某UP  ',
      );
      expect(reading.performers, ['某UP']);
      expect(reading.confidence.isFinite, isTrue);

      final nanReader = SongReader.load(
        _buildMinimalModernModel(songBias2Bits: 0x7E00),
        _minimalVocab(),
        '',
      );
      final nanReading = nanReader.read(title: '《大鱼》', uploader: 'UP');
      expect(nanReading.song, isNull);
      expect(nanReading.confidence, 0);
      expect(nanReading.pNone.isFinite, isTrue);
    });

    test(
        'SongJudge rejects NaN confidence, blank titles, and tightened song matches',
        () {
      SongReading makeReading(String? song, List<String> performers,
              {double confidence = 0.99}) =>
          SongReading(
            pNone: song == null ? 0.99 : 0.01,
            pOwn: 0.01,
            song: song,
            performers: performers,
            own: false,
            names: const {},
            confidence: confidence,
          );

      const dayu = SongIdentity(title: '大鱼', artist: '周深', exact: true);
      expect(
        SongJudge.decide(
          catalogue: null,
          reading: makeReading('大鱼', ['周深'], confidence: double.nan),
        ),
        isNull,
      );
      expect(
        SongJudge.decide(
          catalogue: dayu,
          reading: makeReading('大鱼', ['周深'], confidence: double.nan),
        ),
        isNull,
      );
      expect(
        SongJudge.decide(
          catalogue: null,
          reading: makeReading('   ', ['周深']),
        ),
        isNull,
      );

      final trimmed = SongJudge.decide(
        catalogue: null,
        reading: makeReading('  大鱼  ', ['  周深  ']),
      );
      expect(trimmed?.title, '大鱼');
      expect(trimmed?.artist, '周深');

      // Tightened song matching: partial non-delimited title does not match.
      const guangnian =
          SongIdentity(title: '光年之外', artist: 'G.E.M.邓紫棋', exact: true);
      expect(
        SongJudge.decide(
          catalogue: guangnian,
          reading: makeReading('光年', ['邓紫棋'], confidence: 0.5),
        ),
        isNull,
      );
      // Delimited suffix (Live) still matches, and G.E.M.邓紫棋 still matches 邓紫棋.
      const dayuLive =
          SongIdentity(title: '大鱼 (Live)', artist: '周深', exact: true);
      expect(
        SongJudge.decide(
          catalogue: dayuLive,
          reading: makeReading('大鱼', ['周深'], confidence: 0.5),
        ),
        same(dayuLive),
      );
      expect(
        SongJudge.decide(
          catalogue: guangnian,
          reading: makeReading('光年之外', ['邓紫棋']),
        ),
        same(guangnian),
      );
    });
  });

  group('Accompaniment & TrackNaming', () {
    test('Accompaniment.songOf strips 消音 and 去人声 suffixes', () {
      expect(Accompaniment.songOf('大鱼 (消音版)'), '大鱼');
      expect(Accompaniment.songOf('大鱼（去人声）'), '大鱼');
      expect(Accompaniment.songOf('大鱼 (无人声版)'), '大鱼');
      expect(Accompaniment.songOf('大鱼 (无伴奏)'), '大鱼 (无伴奏)');
    });

    test(
        'TrackNaming keeps legacy UP-credited track with found==null eligible for future matchers',
        () async {
      await BiliAccountStore.logOut();
      TrackNaming.enabled = true;
      TrackNaming.readWith = null;
      TrackNaming.subtitlesFor = (bvid, {cid = 0}) async => null;
      TrackNaming.hintsFor =
          (bvid, {cid = 0}) async => const VideoHints(owner: 'the uploader');
      TrackNaming.identifyWith = LyricsEngine.identify;
      LyricsEngine.httpCache = (url, fetch) async => '{"result":{"songs":[]}}';
      addTearDown(() {
        LyricsEngine.httpCache = null;
        TrackNaming.hintsFor = BilibiliSdk.fetchVideoHints;
        TrackNaming.identifyWith = LyricsEngine.identify;
        TrackNaming.subtitlesFor = BilibiliSdk.fetchSubtitles;
      });

      const legacyTrack = Track(
        id: 'BV1legacy_p1',
        bvid: 'BV1legacy',
        cid: 1,
        title: '某个歌名',
        rawTitle: '【翻唱】某个歌名',
        uploader: 'the uploader',
        coverUrl: '',
        duration: 200,
        named: true,
      );
      await DatabaseService.saveDownloadedTrack(legacyTrack);
      await TrackNaming.nameNow(legacyTrack);

      final updated = await DatabaseService.downloadedTrack(legacyTrack.id);
      expect(updated?.matcher, TrackNaming.matcher);
      expect(updated?.matcher, isNot(0));
    });

    test('TrackNaming keeps settled false when _heardIn fails due to network',
        () async {
      await BiliAccountStore.save(accountA);
      TrackNaming.enabled = true;
      TrackNaming.hintsFor =
          (bvid, {cid = 0}) async => const VideoHints(owner: 'the uploader');
      TrackNaming.identifyWith = LyricsEngine.identify;
      TrackNaming.readWith = ({
        required title,
        required uploader,
        tags = const [],
        musicTitle = '',
        musicArtists = const [],
        durationSeconds = 0,
      }) async =>
          const SongReading(
            pNone: 0.9,
            pOwn: 0.05,
            song: null,
            performers: [],
            own: false,
            names: {},
          );
      TrackNaming.subtitlesFor = (bvid, {cid = 0}) async => const Subtitles(
            language: 'ai-zh',
            ai: true,
            lines: [SubtitleLine(from: 0, to: 3, text: '海浪无声将夜幕深深淹没')],
          );
      TrackNaming.lyricsFor = (title, {artist, max = 3}) async => null;
      LyricsEngine.httpCache = (url, fetch) async {
        if (url.contains('api/search/get') && url.contains('type=100')) {
          return jsonEncode({
            'result': {
              'artists': [
                {'name': '周深', 'mvSize': 10}
              ],
            },
          });
        }
        if (url.contains('api/search/get') && url.contains('type=1')) {
          return jsonEncode({
            'result': {
              'songs': [
                {
                  'id': 1,
                  'name': '大鱼',
                  'artists': [
                    {'name': '周深'}
                  ],
                  'duration': 200000,
                }
              ],
            },
          });
        }
        return jsonEncode({'songs': const <Object>[]});
      };
      addTearDown(() {
        LyricsEngine.httpCache = null;
        TrackNaming.hintsFor = BilibiliSdk.fetchVideoHints;
        TrackNaming.readWith = null;
        TrackNaming.subtitlesFor = BilibiliSdk.fetchSubtitles;
        TrackNaming.lyricsFor = LyricsEngine.lyricsForTitle;
      });

      const track = Track(
        id: 'BV1offlineHeard_p1',
        bvid: 'BV1offlineHeard',
        cid: 1,
        title: '周深《大鱼》',
        rawTitle: '周深《大鱼》',
        uploader: 'the uploader',
        coverUrl: '',
        duration: 200,
      );
      await DatabaseService.saveDownloadedTrack(track);
      await Prefs.set('unnamedBy', null);
      await TrackNaming.nameNow(track);

      final gaveUp = await Prefs.get('unnamedBy');
      expect(gaveUp is Map ? gaveUp[track.id] : null, isNull);

      // Logged in + subtitlesFor returning null also avoids giving up.
      TrackNaming.subtitlesFor = (bvid, {cid = 0}) async => null;
      const track2 = Track(
        id: 'BV1offlineSub_p1',
        bvid: 'BV1offlineSub',
        cid: 1,
        title: '周深《大鱼》',
        rawTitle: '周深《大鱼》',
        uploader: 'the uploader',
        coverUrl: '',
        duration: 200,
      );
      await DatabaseService.saveDownloadedTrack(track2);
      await TrackNaming.nameNow(track2);
      final gaveUpAfterSub = await Prefs.get('unnamedBy');
      expect(gaveUpAfterSub is Map ? gaveUpAfterSub[track2.id] : null, isNull);
    });
  });
}

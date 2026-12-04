import 'dart:convert';
import 'dart:io';

import 'package:bilibeats/models/lyrics.dart';
import 'package:bilibeats/models/subtitles.dart';
import 'package:bilibeats/models/video_hints.dart';
import 'package:bilibeats/services/lyric_library.dart';
import 'package:bilibeats/services/lyrics_engine.dart';
import 'package:bilibeats/services/lyrics_store.dart';
import 'package:bilibeats/services/subtitle_match.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useHermeticHttp();

  tearDown(() {
    LyricsEngine.httpCache = null;
    LyricsEngine.singerLookup = null;
    LyricsEngine.knownArtists = const [];
    LyricLibrary.transport = null;
    LyricLibrary.forget();
  });

  List<int> packKrc(String text) {
    const key = [
      0x40, 0x47, 0x61, 0x77, 0x5e, 0x32, 0x74, 0x47, //
      0x51, 0x36, 0x31, 0x2d, 0xce, 0xd2, 0x6e, 0x69,
    ];
    final deflated = zlib.encode(utf8.encode(text));
    return [
      ...'krc1'.codeUnits,
      for (var i = 0; i < deflated.length; i++) deflated[i] ^ key[i % 16],
    ];
  }

  group('LyricsStore fixes', () {
    late Directory docsDir;
    const channel = MethodChannel('plugins.flutter.io/path_provider');

    setUpAll(() async {
      docsDir = await Directory.systemTemp.createTemp('bilibeat_lyrics_fixes_');
    });

    tearDownAll(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      if (await docsDir.exists()) {
        await docsDir.delete(recursive: true);
      }
    });

    test('docs directory lookup failure does not set aside or poison _loading',
        () async {
      var allowDocs = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getApplicationDocumentsDirectory') {
          if (!allowDocs) {
            throw PlatformException(code: 'UNAVAILABLE', message: 'no docs');
          }
          return docsDir.path;
        }
        return null;
      });

      final file = File('${docsDir.path}/bilibeat_lyrics.json');
      await file.writeAsString(jsonEncode({
        'schema_version': 1,
        'data': {
          'fix-store-recovered': {
            'source': 'user',
            'songTitle': 'Recovered',
            'artistName': 'Artist',
            'lines': [
              {'time': 1.0, 'text': 'hello'}
            ],
            'pinned': true,
          },
        },
      }));

      expect(await LyricsStore.get('fix-store-recovered'), isNull);
      expect(
        await File('${docsDir.path}/bilibeat_lyrics.json.unreadable').exists(),
        isFalse,
      );

      allowDocs = true;
      final recovered = await LyricsStore.get('fix-store-recovered');
      expect(recovered?.pinned, isTrue);
      expect(recovered?.title, 'Recovered');
    });

    test('superseded pin awaits the newer persist before resolving', () async {
      const id = 'fix-store-supersede';
      const first = Lyrics(
        source: 'user',
        title: 'first-pick',
        lines: [LyricLine(time: 1, text: 'one')],
      );
      const second = Lyrics(
        source: 'user',
        title: 'second-pick',
        lines: [LyricLine(time: 1, text: 'two')],
      );

      final save1 = LyricsStore.pin(id, first);
      final save2 = LyricsStore.pin(id, second);
      await save1;

      final onDisk =
          await File('${docsDir.path}/bilibeat_lyrics.json').readAsString();
      expect(onDisk, contains('second-pick'));
      await save2;
      expect((await LyricsStore.get(id))?.title, 'second-pick');
    });
  });

  group('KRC parsing and decoding', () {
    test('parseKrc keeps exact plain-to-words alignment with boundary spaces',
        () {
      const krc =
          '[1000,500]<0,100,0>  <100,150,0>  Hello<250,250,0> world  <500,0,0>  \n';
      final lines = LyricLibrary.parseKrc(LyricLibrary.decodeKrc(packKrc(krc)));
      expect(lines, hasLength(1));
      final line = lines.single;
      expect(line.text, 'Hello world');
      expect(line.words!.map((w) => w.text).join(), line.text);
      expect(line.words!.map((w) => w.text), ['Hello', ' world']);
    });

    test('parseKrc matches translations by index before stably sorting by time',
        () {
      final lang = jsonEncode({
        'content': [
          {
            'type': 1,
            'lyricContent': [
              ['第二句'],
              ['第一句'],
              [123],
              [null],
            ],
          },
        ],
      });
      final rawB64 = base64.encode(utf8.encode(lang)).replaceAll('=', '');
      final spacedB64 = '${rawB64.substring(0, 6)}\n${rawB64.substring(6)}';
      final krc = '[language:$spacedB64]\n'
          '[20000,500]<0,500,0>second\n'
          '[5000,500]<0,500,0>first\n'
          '[25000,500]<0,500,0>third\n'
          '[30000,500]<0,500,0>fourth\n';

      final lines = LyricLibrary.parseKrc(krc);
      expect(lines.map((l) => l.text), ['first', 'second', 'third', 'fourth']);
      expect(lines[0].translation, '第一句');
      expect(lines[1].translation, '第二句');
      expect(lines[2].translation, isNull);
      expect(lines[3].translation, isNull);
    });

    test('decodeKrc rejects invalid magic bytes', () {
      expect(LyricLibrary.decodeKrc('bad112345'.codeUnits), isEmpty);
    });
  });

  group('QQ and Kugou library fixes', () {
    test('QQ lyrics decode JSONP wrapper and HTML/XML entities before parseLrc',
        () async {
      final beforeFailures = LyricLibrary.failures;
      LyricLibrary.transport = (url, body, fetch) async {
        return 'MusicJsonCallback(${jsonEncode({
              'retcode': 0,
              'lyric':
                  '[00:01.00]I&apos;m &quot;here&quot; &amp; &lt;ok&gt;&#10;'
                      '[00:05.00]It&#39;s &#x27;fine&#x27;',
              'trans': '[00:01.00]&#25105;&#22312;&#36825;&#37324;&#10;'
                  '[00:05.00]&#27809;&#20107;',
            })});';
      };

      const song = LibrarySong(
        source: 'qq',
        title: 'Entity Song',
        artists: ['Singer'],
        seconds: 200,
        key: 'mid-entity',
      );
      final found =
          await LyricLibrary.lyrics(song, parseLrc: LyricsEngine.parseAny);
      expect(found, isNotNull);
      expect(found!.lines.map((l) => l.text), [
        'I\'m "here" & <ok>',
        "It's 'fine'",
      ]);
      expect(found.lines.map((l) => l.translation), ['我在这里', '没事']);
      expect(LyricLibrary.failures, beforeFailures);
    });

    test('QQ retcode != 0 and Kugou invalid status/candidates record failures',
        () async {
      var failures = LyricLibrary.failures;
      LyricLibrary.transport = (url, body, fetch) async {
        if (url.contains('c.y.qq.com')) {
          return jsonEncode({'retcode': -1901, 'lyric': ''});
        }
        return null;
      };
      const qqSong = LibrarySong(
        source: 'qq',
        title: 'Fail',
        artists: ['Singer'],
        seconds: 180,
        key: 'mid-fail',
      );
      expect(
        await LyricLibrary.lyrics(qqSong, parseLrc: LyricsEngine.parseAny),
        isNull,
      );
      expect(LyricLibrary.failures, greaterThan(failures));

      failures = LyricLibrary.failures;
      var kugouStatus = 0;
      LyricLibrary.transport = (url, body, fetch) async {
        if (url.contains('/search/song')) {
          return jsonEncode({
            'status': kugouStatus,
            'data': {
              'info': [
                {
                  'songname': 'Song',
                  'singername': 'Singer',
                  'duration': 200,
                  'hash': 'h1',
                },
              ],
            },
          });
        }
        if (url.contains('krcs.kugou.com')) {
          return jsonEncode({
            'status': 200,
            'candidates': [
              {'id': '', 'accesskey': ''},
            ],
          });
        }
        return null;
      };

      expect(await LyricLibrary.search('kugou', 'fix-kugou-retry'), isNull);
      expect(LyricLibrary.failures, greaterThan(failures));

      // status != 1 must not memoize [] in _searchMemo.
      kugouStatus = 1;
      final songs = await LyricLibrary.search('kugou', 'fix-kugou-retry');
      expect(songs, hasLength(1));

      failures = LyricLibrary.failures;
      expect(
        await LyricLibrary.lyrics(songs!.first,
            parseLrc: LyricsEngine.parseAny),
        isNull,
      );
      expect(LyricLibrary.failures, greaterThan(failures));
    });

    test(
        'withTranslation skips untimed lines and advances ti across close lines',
        () {
      const untimed = [
        LyricLine(time: 0, text: 'line 1'),
        LyricLine(time: 0, text: 'line 2'),
      ];
      const trans = [LyricLine(time: 0.1, text: '译1')];
      expect(
        LyricLibrary.withTranslation(untimed, trans)
            .every((l) => l.translation == null),
        isTrue,
      );

      const timed = [
        LyricLine(time: 10.0, text: 'first'),
        LyricLine(time: 10.2, text: 'second'),
        LyricLine(time: 10.35, text: 'third'),
      ];
      const pairedTrans = [
        LyricLine(time: 10.0, text: '第一'),
        LyricLine(time: 10.2, text: '//'),
        LyricLine(time: 10.35, text: '第三'),
      ];
      final merged = LyricLibrary.withTranslation(timed, pairedTrans);
      expect(merged[0].translation, '第一');
      expect(merged[1].translation, isNull);
      expect(merged[2].translation, '第三');
    });
  });

  group('NetEase, LRCLIB, and autoFetchLyricsChecked fixes', () {
    test('NetEase code != 200 records failure and avoids memoizing misses',
        () async {
      var artistCode = 406;
      LyricsEngine.httpCache = (url, fetch) async {
        if (url.contains('type=100')) {
          return jsonEncode({
            'code': artistCode,
            'result': {
              'artists': [
                {'name': '独特歌手丙', 'mvSize': 0},
              ],
            },
          });
        }
        if (url.contains('type=1')) {
          return jsonEncode({
            'code': 200,
            'result': {
              'songs': [
                {
                  'id': 9102,
                  'name': '独特新曲丁',
                  'artists': [
                    {'name': '原唱甲'}
                  ],
                  'duration': 210000,
                },
              ],
            },
          });
        }
        if (url.contains('cloudsearch')) {
          return jsonEncode({
            'code': 200,
            'result': {
              'songs': [
                {
                  'id': 9102,
                  'name': '独特新曲丁',
                  'originCoverType': 1,
                  'ar': [
                    {'name': '原唱甲'}
                  ],
                },
              ],
            },
          });
        }
        return jsonEncode({'code': 200, 'songs': <Object>[]});
      };

      final before = LyricsEngine.httpFailures;
      expect(
        await LyricsEngine.identify('【独特歌手丙】《独特新曲丁》翻唱', uploader: '某甲'),
        isNull,
      );
      expect(LyricsEngine.httpFailures, greaterThan(before));

      // Retry succeeds once NetEase returns code 200 (meaning neither [] in
      // _artistsMemo nor null in _identityMemo was cached on API failure).
      artistCode = 200;
      final recovered =
          await LyricsEngine.identify('【独特歌手丙】《独特新曲丁》翻唱', uploader: '某甲');
      expect(recovered, isNotNull);
      expect(recovered!.title, '独特新曲丁');
      expect(recovered.artist, '独特歌手丙');
    });

    test('fetchFromNetEase matches title (not artist) and checks per-artist',
        () async {
      LyricsEngine.httpCache = (url, fetch) async {
        if (url.contains('api/search/get')) {
          return jsonEncode({
            'code': 200,
            'result': {
              'songs': [
                {
                  'id': 1,
                  'name': '周杰伦',
                  'artists': [
                    {'name': '致敬者'}
                  ],
                },
                {
                  'id': 2,
                  'name': '岁月',
                  'artists': [
                    {'name': '其他歌手'}
                  ],
                },
                {
                  'id': 3,
                  'name': '岁月',
                  'artists': [
                    {'name': '黄绮珊'},
                    {'name': '周深'},
                  ],
                },
              ],
            },
          });
        }
        if (url.contains('id=2')) {
          return jsonEncode({
            'code': 200,
            'lrc': {'lyric': '[00:10.00]other\n[00:15.00]version'},
          });
        }
        if (url.contains('id=3')) {
          return jsonEncode({
            'code': 200,
            'lrc': {'lyric': '[00:10.00]duet\n[00:15.00]version'},
            'tlyric': {'lyric': '[00:10.00]合唱\n[00:15.00]版本'},
          });
        }
        return jsonEncode({'code': 200});
      };

      // Should not match song named "周杰伦" when asking for "晴天".
      expect(
        await LyricsEngine.fetchFromNetEase('晴天', artist: '周杰伦'),
        isNull,
      );

      // Should match song #3 because "周深" is matched individually.
      final duet = await LyricsEngine.fetchFromNetEase('岁月', artist: '周深');
      expect(duet, isNotNull);
      expect(duet!.lines.first.text, 'duet');
      expect(duet.lines.first.translation, '合唱');
    });

    test(
        'fetchFromLRCLIB handles empty syncedLyrics and skips bare LRC headers',
        () async {
      LyricsEngine.httpCache = (url, fetch) async {
        if (url.contains('lrclib')) {
          return jsonEncode([
            {
              'trackName': 'TestSong',
              'artistName': 'Artist',
              'syncedLyrics': '[ar:Artist]\n[ti:TestSong]\n[00:01.00]',
              'plainLyrics': '',
            },
            {
              'trackName': 'TestSong',
              'artistName': 'Artist',
              'syncedLyrics': '',
              'plainLyrics': 'First plain line\nSecond plain line',
            },
          ]);
        }
        return null;
      };

      final lyrics = await LyricsEngine.fetchFromLRCLIB(
        'TestSong',
        artist: 'Artist',
      );
      expect(lyrics, isNotNull);
      expect(lyrics!.lines.map((l) => l.text), [
        'First plain line',
        'Second plain line',
      ]);

      final before = LyricsEngine.httpFailures;
      LyricsEngine.httpCache = (url, fetch) async => '<html>502</html>';
      expect(await LyricsEngine.fetchFromLRCLIB('TestSong'), isNull);
      expect(LyricsEngine.httpFailures, greaterThan(before));
    });

    test(
        'autoFetchLyricsChecked isolates Zone failures across concurrent calls',
        () async {
      LyricLibrary.transport = (url, body, fetch) async {
        if (url.contains('kugou')) {
          return jsonEncode({
            'status': 1,
            'data': {'info': <Object>[]},
          });
        }
        if (url.contains('musicu.fcg')) {
          return jsonEncode({
            'req': {
              'code': 0,
              'data': {
                'body': {
                  'song': {'list': <Object>[]},
                },
              },
            },
          });
        }
        return null;
      };
      LyricsEngine.httpCache = (url, fetch) async {
        if (url.contains('FailSong')) {
          if (url.contains('music.163.com')) {
            return jsonEncode({'code': 500});
          }
          if (url.contains('lrclib')) {
            return 'not-json';
          }
        }
        if (url.contains('music.163.com')) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return jsonEncode({
            'code': 200,
            'result': {'songs': <Object>[]},
          });
        }
        if (url.contains('lrclib')) {
          return '[]';
        }
        return null;
      };

      final results = await Future.wait([
        LyricsEngine.autoFetchLyricsChecked(
          'CleanArtist - CleanSong',
          song: 'CleanSong',
          artist: 'CleanArtist',
        ),
        LyricsEngine.autoFetchLyricsChecked(
          'FailArtist - FailSong',
          song: 'FailSong',
          artist: 'FailArtist',
        ),
      ]);

      expect(results[0].lyrics.isEmpty, isTrue);
      expect(results[0].complete, isTrue);
      expect(results[1].lyrics.isEmpty, isTrue);
      expect(results[1].complete, isFalse);
    });
  });

  group('identify, parseLrc, HTML unescaping, and library split fixes', () {
    test('identify does not let rejected non-isolated candidate blacklist 《》',
        () async {
      LyricsEngine.httpCache = (url, fetch) async {
        if (url.contains('type=100')) {
          return jsonEncode({
            'code': 200,
            'result': {'artists': <Object>[]},
          });
        }
        if (url.contains('type=1')) {
          return jsonEncode({
            'code': 200,
            'result': {
              'songs': [
                {
                  'id': 77701,
                  'name': '孤山',
                  'artists': [
                    {'name': '甲歌手'}
                  ],
                  'duration': 240000,
                },
              ],
            },
          });
        }
        return jsonEncode({'code': 200});
      };

      // "节目名" runs before "孤山" and returns song #77701 ("孤山"), which fails
      // corroboration on candidate "节目名" and must NOT blacklist #77701.
      final found = await LyricsEngine.identify(
        '《节目名》 《孤山》',
        uploader: '某UP主',
      );
      expect(found, isNotNull);
      expect(found!.title, '孤山');
      expect(found.artist, '某UP主');
    });

    test('identify upgrades non-apart hit to 《》 hit when musicTitle is set',
        () async {
      LyricsEngine.httpCache = (url, fetch) async {
        if (url.contains('type=100')) {
          return jsonEncode({
            'code': 200,
            'result': {'artists': <Object>[]},
          });
        }
        if (url.contains('type=1')) {
          return jsonEncode({
            'code': 200,
            'result': {
              'songs': [
                {
                  'id': 77702,
                  'name': '寒烟',
                  'artists': [
                    {'name': '乙歌手'}
                  ],
                  'duration': 240000,
                },
              ],
            },
          });
        }
        return jsonEncode({'code': 200});
      };

      final found = await LyricsEngine.identify(
        '《某节目》 《寒烟》',
        uploader: '某UP主',
        durationSeconds: 240,
        hints: const VideoHints(musicTitle: '插曲', musicArtists: ['其他人']),
      );
      expect(found, isNotNull);
      expect(found!.title, '寒烟');
    });

    test('identify does not truncate multi-word right side in settledSong',
        () async {
      LyricsEngine.httpCache = (url, fetch) async {
        if (url.contains('type=100')) {
          final isArtist = url.contains(Uri.encodeComponent('周深'));
          return jsonEncode({
            'code': 200,
            'result': {
              'artists': isArtist
                  ? [
                      {'name': '周深', 'mvSize': 10}
                    ]
                  : <Object>[],
            },
          });
        }
        if (url.contains('type=1')) {
          return jsonEncode({
            'code': 200,
            'result': {
              'songs': [
                {
                  'id': 88801,
                  'name': 'Bloody Stream',
                  'artists': [
                    {'name': '周深'}
                  ],
                  'duration': 250000,
                },
              ],
            },
          });
        }
        return jsonEncode({'code': 200, 'songs': <Object>[]});
      };

      final found = await LyricsEngine.identify(
        '周深 - Bloody Stream',
        durationSeconds: 250,
      );
      expect(found, isNotNull);
      expect(found!.title, 'Bloody Stream');
      expect(found.artist, '周深');
    });

    test('parseLrc handles 4+ decimal digits, resets pairIndex, folds blocks',
        () {
      final hiRes = LyricsEngine.parseLrc('[00:12.3456]hi-res');
      expect(hiRes.single.time, 12.345);

      final separated = LyricsEngine.parseLrc(
          '[00:10.00]First\n[00:10.00]\n[00:10.00]Second');
      expect(separated.map((l) => l.text), ['First', 'Second']);
      expect(separated.every((l) => l.translation == null), isTrue);

      final blocked = LyricsEngine.parseLrc(
        '[00:10.00]Hello\n[00:15.00]World\n[00:10.00]你好\n[00:15.00]世界',
      );
      expect(blocked.map((l) => l.text), ['Hello', 'World']);
      expect(blocked.map((l) => l.translation), ['你好', '世界']);
    });

    test('unescapeHtml and cleanTitle preserve < / > and decode entities once',
        () {
      expect(
        LyricsEngine.unescapeHtml('&amp;apos; &apos; &nbsp; &#x27; &#39;'),
        '&apos; \'   \' \'',
      );
      final cleaned = LyricsEngine.cleanTitle('【周深】《A < B > C》');
      expect(cleaned['artist'], '周深');
      expect(cleaned['songTitle'], 'A < B > C');
      final inline =
          LyricsEngine.cleanTitle('<em>周深</em> - Love<3>You <b>Forever</b>');
      expect(inline['artist'], '周深');
      expect(inline['songTitle'], 'Love<3>You Forever');
    });

    test('fetchFromLibrary requires exact match for 1-char split artists',
        () async {
      LyricLibrary.transport = (url, body, fetch) async {
        if (url.contains('/search/song')) {
          return jsonEncode({
            'status': 1,
            'data': {
              'info': [
                {
                  'songname': 'Solo',
                  'singername': 'Alan',
                  'duration': 200,
                  'hash': 'h_alan',
                },
              ],
            },
          });
        }
        return null;
      };

      expect(
        await LyricsEngine.fetchFromLibrary('kugou', 'Solo', artist: 'A & 周深'),
        isNull,
      );
      expect(
        await LyricsEngine.fetchFromLibrary('kugou', 'Solo', artist: 'A'),
        isNull,
      );

      LyricLibrary.forget();
      LyricLibrary.transport = (url, body, fetch) async {
        if (url.contains('/search/song')) {
          return jsonEncode({
            'status': 1,
            'data': {
              'info': [
                {
                  'songname': 'Solo',
                  'singername': 'A',
                  'duration': 200,
                  'hash': 'h_exact',
                },
              ],
            },
          });
        }
        if (url.contains('krcs.kugou.com')) {
          return jsonEncode({
            'status': 200,
            'candidates': [
              {'id': '1', 'accesskey': 'k'},
            ],
          });
        }
        if (url.contains('lyrics.kugou.com')) {
          return jsonEncode({
            'status': 200,
            'content': base64.encode(packKrc('[1000,500]<0,500,0>exact\n')),
          });
        }
        return null;
      };

      expect(
        await LyricsEngine.fetchFromLibrary('kugou', 'Solo', artist: 'A & 周深'),
        isNull,
      );
      final exact =
          await LyricsEngine.fetchFromLibrary('kugou', 'Solo', artist: 'A');
      expect(exact?.lines.single.text, 'exact');
    });
  });

  group('SubtitleMatcher fixes', () {
    test('_commonShift tie-break prefers shift covering both endpoints', () {
      const lyrics = [
        LyricLine(time: 8.0, text: '第一句海浪无声'),
        LyricLine(time: 12.5, text: '第二句漫过天空'),
        LyricLine(time: 15.4, text: '第三句大鱼游过'),
        LyricLine(time: 20.0, text: '第四句凝望轮廓'),
        LyricLine(time: 24.0, text: '第五句海天一色'),
        LyricLine(time: 28.0, text: '第六句风起雨落'),
        LyricLine(time: 32.0, text: '第七句苍茫烟波'),
        LyricLine(time: 34.5, text: '第八句已经辽阔'),
      ];
      const subs = Subtitles(
        language: 'ai-zh',
        ai: true,
        lines: [
          SubtitleLine(from: 10.0, to: 13.0, text: '第一句海浪无声'), // shift 2.0
          SubtitleLine(from: 14.0, to: 17.0, text: '第二句漫过天空'), // shift 1.5
          SubtitleLine(from: 18.0, to: 21.0, text: '第三句大鱼游过'), // shift 2.6
          SubtitleLine(from: 22.0, to: 25.0, text: '第四句凝望轮廓'), // shift 2.0
          SubtitleLine(from: 26.0, to: 29.0, text: '第五句海天一色'), // shift 2.0
          SubtitleLine(from: 30.0, to: 33.0, text: '第六句风起雨落'), // shift 2.0
          SubtitleLine(from: 34.0, to: 37.0, text: '第七句苍茫烟波'), // shift 2.0
          SubtitleLine(from: 38.0, to: 41.0, text: '第八句已经辽阔'), // shift 3.5
        ],
      );

      final match = SubtitleMatcher.compare(subs, lyrics);
      expect(match.offset, isNotNull);
      expect(match.offset, closeTo(2.0, 0.01));
    });

    test('looksSung excludes 2-char lines from denominator', () {
      final subs = Subtitles(
        language: 'ai-zh',
        ai: true,
        lines: [
          const SubtitleLine(from: 1, to: 2, text: '海浪无声夜幕'),
          const SubtitleLine(from: 3, to: 4, text: '漫过天空尽头'),
          const SubtitleLine(from: 5, to: 6, text: '大鱼梦境游过'),
          const SubtitleLine(from: 7, to: 8, text: '凝望沉睡轮廓'),
          const SubtitleLine(from: 9, to: 10, text: '海天一色雨落'),
          const SubtitleLine(from: 11, to: 12, text: '吹散苍茫烟波'),
          const SubtitleLine(from: 13, to: 14, text: '海浪无声夜幕'),
          const SubtitleLine(from: 15, to: 16, text: '漫过天空尽头'),
          for (var i = 0; i < 20; i++)
            SubtitleLine(
              from: 20.0 + i,
              to: 20.5 + i,
              text: '${String.fromCharCode(0x4e00 + i)}啊',
            ),
        ],
      );
      expect(SubtitleMatcher.looksSung(subs), isTrue);
    });

    test('asLyrics filters blank lines and sorts stably by time', () {
      const subs = Subtitles(
        language: 'zh-CN',
        ai: false,
        lines: [
          SubtitleLine(from: 5.0, to: 7.0, text: 'second-a'),
          SubtitleLine(from: 1.0, to: 2.0, text: '   '),
          SubtitleLine(from: 5.0, to: 8.0, text: 'second-b'),
          SubtitleLine(from: -1.0, to: 1.0, text: ' first '),
        ],
      );
      final lines = SubtitleMatcher.asLyrics(subs);
      expect(lines.map((l) => l.text), ['first', 'second-a', 'second-b']);
      expect(lines.map((l) => l.time), [0.0, 5.0, 5.0]);
    });
  });
}

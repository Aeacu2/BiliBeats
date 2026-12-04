import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';

import '../models/lyrics.dart';
import 'bili_http.dart';
import 'lyrics_engine.dart';

/// A recording as a music service lists it.
@immutable
class LibrarySong {
  /// `kugou` or `qq`.
  final String source;
  final String title;
  final List<String> artists;
  final int seconds;
  final String album;

  /// What the service's lyric request wants: Kugou's file hash, QQ's mid.
  final String key;

  const LibrarySong({
    required this.source,
    required this.title,
    required this.artists,
    required this.seconds,
    required this.key,
    this.album = '',
  });

  @override
  String toString() => 'LibrarySong($source, $title, $artists, ${seconds}s)';
}

/// Kugou and QQ Music: what they list under a search, and their lyrics.
///
/// Two more catalogues beside NetEase. They list recordings NetEase has no
/// rights to, Kugou times its lyrics word by word, and a song two of them
/// list under the same singer is more surely that singer's than one
/// catalogue's word for it.
class LyricLibrary {
  LyricLibrary._();

  static final HttpClient _client = biliHttpClient();
  static const Duration _timeout = Duration(seconds: 10);

  /// Requests that got no usable answer (see LyricsEngine.httpFailures).
  static int failures = 0;

  /// Stands in for the network in tests and in tools that replay a labelled
  /// set: given the request and the real fetch, it may answer itself.
  @visibleForTesting
  static Future<String?> Function(
      String url, String? body, Future<String?> Function() fetch)? transport;

  static void _recordFailure() {
    failures++;
    LyricsEngine.recordZoneFailure();
  }

  static Future<String?> _request(String url,
      {String? body, Map<String, String> headers = const {}}) async {
    final via = transport;
    if (via == null) return _fetch(url, body: body, headers: headers);
    var fetchFailed = false;
    try {
      final res = await via(url, body, () async {
        final answer = await _fetch(url, body: body, headers: headers);
        if (answer == null) fetchFailed = true;
        return answer;
      });
      if (res == null && !fetchFailed) {
        _recordFailure();
      }
      return res;
    } catch (e) {
      debugPrint('Library transport error: $e');
      _recordFailure();
      return null;
    }
  }

  static Future<String?> _fetch(String url,
      {String? body, required Map<String, String> headers}) async {
    try {
      final uri = Uri.parse(url);
      final req = await openHttpRequest(
          body == null ? _client.getUrl(uri) : _client.postUrl(uri), _timeout);
      req.headers.set('User-Agent', kBiliUserAgent);
      headers.forEach(req.headers.set);
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.add(utf8.encode(body));
      }
      final res = await closeHttpRequest(req, _timeout);
      if (res.statusCode == HttpStatus.ok) {
        return await readHttpBody(res, _timeout);
      }
      await discardHttpBody(res);
    } catch (e) {
      debugPrint('Library HTTP error: $e');
    }
    _recordFailure();
    return null;
  }

  static final Map<String, List<LibrarySong>> _searchMemo = {};

  @visibleForTesting
  static void forget() => _searchMemo.clear();

  /// What [source] lists for [query], best first; null when it could not be
  /// asked (which is not "it lists nothing").
  static Future<List<LibrarySong>?> search(String source, String query) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final memoKey = '$source\n$q';
    final known = _searchMemo[memoKey];
    if (known != null) return known;
    final found = source == 'qq' ? await _searchQq(q) : await _searchKugou(q);
    if (found != null) {
      if (_searchMemo.length > 400) _searchMemo.clear();
      _searchMemo[memoKey] = found;
    }
    return found;
  }

  static Future<List<LibrarySong>?> _searchKugou(String q) async {
    final body = await _request(
        'https://mobiles.kugou.com/api/v3/search/song?format=json&page=1'
        '&pagesize=20&showtype=1&keyword=${Uri.encodeQueryComponent(q)}');
    if (body == null) return null;
    try {
      final json = jsonDecode(body);
      if (json is! Map || json['status'] != 1) {
        _recordFailure();
        return null;
      }
      final data = json['data'];
      if (data == null) return const [];
      if (data is! Map) {
        _recordFailure();
        return null;
      }
      final info = data['info'];
      if (info == null) return const [];
      if (info is! List) {
        _recordFailure();
        return null;
      }
      return [
        for (final s in info.whereType<Map>())
          if (s['hash'] is String && (s['hash'] as String).isNotEmpty)
            LibrarySong(
              source: 'kugou',
              title: (s['songname'] is String ? s['songname'] as String : '')
                  .trim(),
              artists: _names(
                  s['singername'] is String ? s['singername'] as String : ''),
              seconds:
                  s['duration'] is num ? (s['duration'] as num).toInt() : 0,
              album: s['album_name'] is String ? s['album_name'] as String : '',
              key: s['hash'] as String,
            ),
      ];
    } catch (e) {
      debugPrint('Kugou search unreadable: $e');
      _recordFailure();
      return null;
    }
  }

  static Future<List<LibrarySong>?> _searchQq(String q) async {
    final body = await _request(
      'https://u.y.qq.com/cgi-bin/musicu.fcg',
      headers: const {'Referer': 'https://y.qq.com/'},
      body: jsonEncode({
        'comm': {'ct': '19', 'cv': '1859', 'uin': '0'},
        'req': {
          'method': 'DoSearchForQQMusicDesktop',
          'module': 'music.search.SearchCgiService',
          'param': {
            'grp': 1,
            'num_per_page': 15,
            'page_num': 1,
            'query': q,
            'search_type': 0,
          },
        },
      }),
    );
    if (body == null) return null;
    try {
      final decoded = jsonDecode(body);
      final req = decoded is Map ? decoded['req'] : null;
      if (req is! Map || req['code'] != 0) {
        _recordFailure();
        return null;
      }
      final data = req['data'];
      final reqBody = data is Map ? data['body'] : null;
      final songObj = reqBody is Map ? reqBody['song'] : null;
      final list = songObj is Map ? songObj['list'] : null;
      if (list is! List) return const [];
      LibrarySong? song(Map s) {
        final mid = s['mid'];
        if (mid is! String || mid.isEmpty) return null;
        final rawTitle = s['title'] is String
            ? s['title'] as String
            : (s['name'] is String ? s['name'] as String : '');
        final album = s['album'];
        final albumName = album is Map && album['name'] is String
            ? album['name'] as String
            : '';
        return LibrarySong(
          source: 'qq',
          title: rawTitle.trim(),
          artists: [
            for (final a
                in (s['singer'] is List ? s['singer'] as List : const [])
                    .whereType<Map>())
              if (a['name'] is String && (a['name'] as String).isNotEmpty)
                a['name'] as String,
          ],
          seconds: s['interval'] is num ? (s['interval'] as num).toInt() : 0,
          album: albumName,
          key: mid,
        );
      }

      return [
        for (final s in list.whereType<Map>())
          ...[
            // Other recordings of the same song (live, remastered) are folded
            // under the first: the one sought is often among them.
            song(s),
            for (final g in (s['grp'] is List ? s['grp'] as List : const [])
                .whereType<Map>())
              song(g),
          ].whereType<LibrarySong>(),
      ];
    } catch (e) {
      debugPrint('QQ search unreadable: $e');
      _recordFailure();
      return null;
    }
  }

  static List<String> _names(String joined) => [
        for (final name in joined.split(RegExp(r'[、,，/&]')))
          if (name.trim().isNotEmpty) name.trim(),
      ];

  // ---------------------------------------------------------------------------
  // Lyrics
  // ---------------------------------------------------------------------------

  /// [song]'s lyrics, or null when the service has none (or did not answer).
  /// [parseLrc] is the engine's reader for line-timed text.
  static Future<Lyrics?> lyrics(
    LibrarySong song, {
    required List<LyricLine> Function(String text) parseLrc,
  }) async {
    final lines = song.source == 'qq'
        ? await _qqLines(song, parseLrc)
        : await _kugouLines(song);
    if (lines == null || lines.isEmpty) return null;
    return Lyrics(
      source: song.source,
      title: song.title,
      artist: song.artists.join(', '),
      lines: lines,
    );
  }

  static dynamic _decodeJsonOrJsonp(String body) {
    final trimmed = body.trim();
    if (!trimmed.startsWith('{') && !trimmed.startsWith('[')) {
      final m = RegExp(r'^[A-Za-z_$][\w$]*\s*\(([\s\S]*)\)\s*;?$')
          .firstMatch(trimmed);
      if (m != null) {
        return jsonDecode(m.group(1)!);
      }
    }
    return jsonDecode(trimmed);
  }

  static Future<List<LyricLine>?> _kugouLines(LibrarySong song) async {
    final found = await _request(
        'https://krcs.kugou.com/search?ver=1&man=yes&client=mobi&keyword='
        '&duration=${song.seconds * 1000}'
        '&hash=${Uri.encodeQueryComponent(song.key)}&album_audio_id=');
    if (found == null) return null;
    try {
      final foundJson = jsonDecode(found);
      if (foundJson is! Map ||
          (foundJson['status'] != null &&
              foundJson['status'] != 200 &&
              foundJson['status'] != 1)) {
        _recordFailure();
        return null;
      }
      final candidates = foundJson['candidates'];
      if (candidates == null) {
        if (foundJson['status'] == 200 || foundJson['status'] == 1) {
          return const [];
        }
        _recordFailure();
        return null;
      }
      if (candidates is! List) {
        _recordFailure();
        return null;
      }
      if (candidates.isEmpty) return const [];
      String? pickId;
      String? pickKey;
      for (final c in candidates.whereType<Map>()) {
        final id = c['id'];
        final key = c['accesskey'];
        final validId =
            (id is String && id.isNotEmpty) || (id is int && id > 0);
        final validKey = key is String && key.isNotEmpty;
        if (validId && validKey) {
          pickId = '$id';
          pickKey = key;
          break;
        }
      }
      if (pickId == null || pickKey == null) {
        _recordFailure();
        return null;
      }
      final file = await _request('https://lyrics.kugou.com/download?ver=1'
          '&client=pc&id=${Uri.encodeQueryComponent(pickId)}'
          '&accesskey=${Uri.encodeQueryComponent(pickKey)}'
          '&fmt=krc&charset=utf8');
      if (file == null) return null;
      final fileJson = jsonDecode(file);
      if (fileJson is! Map ||
          (fileJson['status'] != null &&
              fileJson['status'] != 200 &&
              fileJson['status'] != 1)) {
        _recordFailure();
        return null;
      }
      final content = fileJson['content'];
      if (content == null) return const [];
      if (content is! String) {
        _recordFailure();
        return null;
      }
      if (content.isEmpty) return const [];
      return await compute(
          _parsePackedKrc, content.replaceAll(RegExp(r'\s+'), ''));
    } catch (e) {
      debugPrint('Kugou lyrics unreadable: $e');
      _recordFailure();
      return null;
    }
  }

  static Future<List<LyricLine>?> _qqLines(
      LibrarySong song, List<LyricLine> Function(String text) parseLrc) async {
    final body = await _request(
      'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg'
      '?songmid=${Uri.encodeQueryComponent(song.key)}'
      '&format=json&nobase64=1&g_tk=5381',
      headers: const {'Referer': 'https://y.qq.com/'},
    );
    if (body == null) return null;
    try {
      final json = _decodeJsonOrJsonp(body);
      if (json is! Map || (json['retcode'] != null && json['retcode'] != 0)) {
        _recordFailure();
        return null;
      }
      final rawLyric = json['lyric'];
      final rawTrans = json['trans'];
      if ((rawLyric != null && rawLyric is! String) ||
          (rawTrans != null && rawTrans is! String)) {
        _recordFailure();
        return null;
      }
      final lines = parseLrc(
          rawLyric is String ? LyricsEngine.unescapeHtml(rawLyric) : '');
      final trans = parseLrc(
          rawTrans is String ? LyricsEngine.unescapeHtml(rawTrans) : '');
      return withTranslation(lines, trans);
    } catch (e) {
      debugPrint('QQ lyrics unreadable: $e');
      _recordFailure();
      return null;
    }
  }

  /// Pairs each line with the translated line timed with it.
  static List<LyricLine> withTranslation(
      List<LyricLine> lines, List<LyricLine> trans) {
    if (trans.isEmpty || lines.isEmpty || lines.last.time <= 0) return lines;
    final out = List<LyricLine>.of(lines);
    var ti = 0;
    for (var i = 0; i < out.length; i++) {
      final line = out[i];
      while (ti < trans.length && trans[ti].time <= line.time - 0.5) {
        ti++;
      }
      // Pick the closest translation within the window, and use it once.
      while (ti + 1 < trans.length &&
          (trans[ti + 1].time - line.time).abs() <
              (trans[ti].time - line.time).abs()) {
        ti++;
      }
      if (ti < trans.length && (trans[ti].time - line.time).abs() < 0.5) {
        final text = trans[ti++].text.trim();
        if (text.isEmpty || text == '//') continue;
        out[i] = LyricLine(
          time: line.time,
          text: line.text,
          translation: text,
          words: line.words,
        );
      }
    }
    return out;
  }

  static const List<int> _krcKey = [
    0x40, 0x47, 0x61, 0x77, 0x5e, 0x32, 0x74, 0x47, //
    0x51, 0x36, 0x31, 0x2d, 0xce, 0xd2, 0x6e, 0x69,
  ];

  static const int _maxKrcBytes = 4 << 20;

  static List<LyricLine> _parsePackedKrc(String content) =>
      parseKrc(decodeKrc(base64.decode(base64.normalize(content))));

  /// A `.krc` file as text: four bytes of magic, then the rest XORed with a
  /// fixed key and deflated.
  @visibleForTesting
  static String decodeKrc(List<int> file) {
    if (file.length > _maxKrcBytes) {
      throw const FormatException('Invalid KRC file');
    }
    if (file.length < 5 ||
        file[0] != 0x6b ||
        file[1] != 0x72 ||
        file[2] != 0x63 ||
        file[3] != 0x31) {
      return '';
    }
    final plain = Uint8List(file.length - 4);
    for (var i = 0; i < plain.length; i++) {
      plain[i] = file[i + 4] ^ _krcKey[i % _krcKey.length];
    }
    final bounded = _KrcSink(_maxKrcBytes);
    final decoder = zlib.decoder.startChunkedConversion(bounded);
    decoder.add(plain);
    decoder.close();
    return utf8.decode(bounded.bytes.takeBytes(), allowMalformed: true);
  }

  static final RegExp _krcLine = RegExp(r'^\[(\d+),(\d+)\](.*)$');
  static final RegExp _krcWord = RegExp(r'<(\d+),(\d+),\d+>([^<]*)');
  static final RegExp _krcLanguage =
      RegExp(r'^\[language:([^\]]*)\]', multiLine: true);

  /// Kugou's format: `[line start,length]<word offset,length,0>word…`, in
  /// milliseconds, with translations packed in a `[language:…]` tag.
  static List<LyricLine> parseKrc(String text) {
    final normalized = text.replaceFirst('\uFEFF', '');
    List? translated;
    for (final language in _krcLanguage.allMatches(normalized)) {
      translated = _krcTranslation(language.group(1)!) ?? translated;
    }
    final lines = <LyricLine>[];
    for (final raw in const LineSplitter().convert(normalized)) {
      final line = raw.replaceFirst('\uFEFF', '').trimRight();
      final timed = _krcLine.firstMatch(line);
      if (timed == null) continue;
      final start = int.parse(timed.group(1)!);
      final rawWords = timed.group(3)!;
      final words = [
        for (final w in _krcWord.allMatches(rawWords))
          if (w.group(3)!.isNotEmpty)
            LyricWord(
              start: (start + int.parse(w.group(1)!)) / 1000,
              end: (start + int.parse(w.group(1)!) + int.parse(w.group(2)!)) /
                  1000,
              text: w.group(3)!,
            ),
      ];
      // Trim boundary spaces from the boundary words themselves so
      // `words.map((w) => w.text).join() == plain` holds for KaraokeText.
      while (words.isNotEmpty) {
        final trimmed = words.first.text.trimLeft();
        if (trimmed.isEmpty) {
          words.removeAt(0);
        } else {
          if (trimmed != words.first.text) {
            words[0] = LyricWord(
              start: words.first.start,
              end: words.first.end,
              text: trimmed,
            );
          }
          break;
        }
      }
      while (words.isNotEmpty) {
        final lastIdx = words.length - 1;
        final trimmed = words[lastIdx].text.trimRight();
        if (trimmed.isEmpty) {
          words.removeLast();
        } else {
          if (trimmed != words[lastIdx].text) {
            words[lastIdx] = LyricWord(
              start: words[lastIdx].start,
              end: words[lastIdx].end,
              text: trimmed,
            );
          }
          break;
        }
      }
      final plain = words.isEmpty
          ? (_krcWord.hasMatch(rawWords) ? '' : rawWords.trim())
          : words.map((w) => w.text).join();
      // Kept even when empty: translations are matched by line number.
      lines.add(LyricLine(
        time: start / 1000,
        text: plain,
        words: words.isEmpty ? null : words,
      ));
    }
    final out = <({LyricLine line, int index})>[];
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.text.isEmpty) continue;
      String? translation;
      if (translated != null && i < translated.length) {
        final row = translated[i];
        final t = row is List && row.isNotEmpty && row.first is String
            ? (row.first as String).trim()
            : '';
        if (t.isNotEmpty && t != '//') translation = t;
      }
      out.add((
        index: i,
        line: translation == null
            ? line
            : LyricLine(
                time: line.time,
                text: line.text,
                translation: translation,
                words: line.words,
              ),
      ));
    }
    out.sort((a, b) {
      final time = a.line.time.compareTo(b.line.time);
      return time == 0 ? a.index.compareTo(b.index) : time;
    });
    return [for (final entry in out) entry.line];
  }

  /// The translated lines (type 1; type 0 is a romanisation) of a KRC
  /// `language` tag, one row per lyric line.
  static List? _krcTranslation(String tag) {
    try {
      final normalized = base64.normalize(tag.replaceAll(RegExp(r'\s+'), ''));
      final json = jsonDecode(utf8.decode(base64.decode(normalized)));
      if (json is! Map) return null;
      final content = json['content'];
      if (content is! List) return null;
      for (final part in content) {
        if (part is Map && part['type'] == 1 && part['lyricContent'] is List) {
          return part['lyricContent'] as List;
        }
      }
    } catch (_) {
      // No translation is not an error.
    }
    return null;
  }
}

class _KrcSink implements Sink<List<int>> {
  _KrcSink(this.limit);

  final int limit;
  final BytesBuilder bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> chunk) {
    if (bytes.length + chunk.length > limit) {
      throw const FormatException('KRC lyrics expand beyond the size limit');
    }
    bytes.add(chunk);
  }

  @override
  void close() {}
}

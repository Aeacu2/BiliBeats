import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../models/subtitles.dart';
import '../models/track.dart';
import '../models/video_hints.dart';
import 'bili_account.dart';
import 'bili_http.dart';
import 'fingerprint_service.dart';
import 'wbi_signer.dart';

/// Thrown when every applicable Bilibili request for an operation failed at
/// the transport/API level. Callers distinguish this from a successful empty
/// result (`[]` = no matches): a throw means "couldn't load", never "missing".
class BiliApiException implements Exception {
  final String message;
  final int? code;
  const BiliApiException(this.message, {this.code});
  @override
  String toString() => 'BiliApiException: $message';
}

typedef BiliSearchPage = ({List<Track> tracks, bool hasMore});
typedef BiliSearchContinuation = Future<BiliSearchPage> Function(int page);
typedef BiliSearchResult = ({List<Track> tracks, BiliSearchContinuation? next});
typedef _FetchSearchPage = Future<BiliSearchPage> Function(
    bool musicOnly, int page);

class BilibiliSdk {
  static int audioQualityRank(int id) => switch (id) {
        30251 => 500,
        30250 => 400,
        30280 => 300,
        30200 => 250,
        30232 => 200,
        30216 => 100,
        _ => 0,
      };
  static const String _baseUrl = 'https://api.bilibili.com';
  static const Duration _requestTimeout = Duration(seconds: 10);

  /// 音乐 partition. Covers 原创音乐 / 翻唱 / 演奏 / VOCALOID / 音乐现场 / MV /
  /// 音乐综合 — everything a music player has any business showing.
  static const int _musicZoneId = 3;
  static final HttpClient _httpClient = biliHttpClient(
      connectionTimeout: const Duration(seconds: 15),
      maxConnectionsPerHost: 10);

  static final RegExp _htmlTagRegex = RegExp(r'<[^>]+>');

  static final RegExp _htmlEntity =
      RegExp(r'&(amp|lt|gt|quot|apos|nbsp|#\d{1,7}|#x[0-9a-fA-F]{1,6});');

  /// The search API answers in HTML: `&amp;`, `&quot;`, `&#39;`.
  @visibleForTesting
  static String unescapeHtml(String text) {
    if (!text.contains('&')) return text;
    return text.replaceAllMapped(_htmlEntity, (m) {
      final name = m.group(1)!;
      switch (name) {
        case 'amp':
          return '&';
        case 'lt':
          return '<';
        case 'gt':
          return '>';
        case 'quot':
          return '"';
        case 'apos':
          return "'";
        case 'nbsp':
          return ' ';
      }
      final code = name.startsWith('#x')
          ? int.tryParse(name.substring(2), radix: 16)
          : int.tryParse(name.substring(1));
      if (code == null ||
          code <= 0 ||
          code > 0x10FFFF ||
          (code >= 0xD800 && code <= 0xDFFF)) {
        return m.group(0)!;
      }
      return String.fromCharCode(code);
    });
  }

  @visibleForTesting
  static Future<String?> Function(String url, {String? cookies})? requestWith;

  @visibleForTesting
  static Future<String?> Function(
      String url, Map<String, String> fields, BiliAccount account)? postWith;

  static Future<Map> _postFavorite(
      String path, Map<String, String> fields, BiliAccount account) async {
    final revision = BiliAccountStore.revision;
    if (!_isCurrentAccount(account, revision)) {
      throw const BiliApiException('账号已更改');
    }
    final csrf = BiliAccount.cookieValue(account.cookies, 'bili_jct');
    if (csrf == null || csrf.isEmpty) {
      throw const BiliApiException('登录信息不完整，请重新登录');
    }
    final data = {...fields, 'csrf': csrf};
    String? body;
    try {
      if (postWith case final override?) {
        body = await override('$_baseUrl$path', data, account);
      } else {
        final request = await openHttpRequest(
            _httpClient.postUrl(Uri.parse('$_baseUrl$path')), _requestTimeout);
        if (!_isCurrentAccount(account, revision)) {
          request.done.ignore();
          request.abort();
          throw const BiliApiException('账号已更改');
        }
        request.followRedirects = false;
        request.headers.set('Referer', 'https://www.bilibili.com/');
        request.headers.set('User-Agent', kBiliUserAgent);
        request.headers.set('Cookie', account.cookies);
        request.headers.contentType = ContentType(
            'application', 'x-www-form-urlencoded',
            charset: 'utf-8');
        request.write(Uri(queryParameters: data).query);
        final response = await closeHttpRequest(request, _requestTimeout);
        if (response.statusCode == HttpStatus.ok) {
          body = await readHttpBody(response, _requestTimeout);
        } else {
          await discardHttpBody(response);
        }
      }
      final result = body == null ? null : jsonDecode(body);
      if (result is Map && result['code'] == -101) {
        try {
          await BiliAccountStore.expire(account, ifRevision: revision);
        } catch (e) {
          debugPrint('Failed to persist expired account state: $e');
        }
      }
      if (result is! Map || result['code'] != 0) {
        final code = result is Map && result['code'] is int
            ? result['code'] as int
            : null;
        throw BiliApiException(
          result is Map
              ? '收藏夹操作失败：${result['message'] ?? result['code']}'
              : '收藏夹操作失败，请重试',
          code: code,
        );
      }
      return result;
    } on BiliApiException {
      rethrow;
    } catch (_) {
      throw const BiliApiException('收藏夹操作失败，请重试');
    }
  }

  static Future<String?> _httpGet(String rawUrl, {String? cookies}) async {
    final account = BiliAccountStore.current.value;
    final accountRevision = BiliAccountStore.revision;
    final body = await _request(rawUrl, cookies: cookies);
    if (body != null &&
        account != null &&
        cookies?.contains(account.cookies) == true &&
        // Decoded here only when it can be the answer: callers decode the
        // body again, and favourites or history pages are large.
        body.contains('-101')) {
      try {
        final response = jsonDecode(body);
        if (response is Map && response['code'] == -101) {
          try {
            await BiliAccountStore.expire(account, ifRevision: accountRevision);
          } catch (e) {
            debugPrint('Failed to persist expired account state: $e');
          }
        }
      } on FormatException catch (_) {
        // A non-JSON response is not evidence that the login expired.
      }
    }
    return body;
  }

  static Future<String?> _request(String rawUrl,
      {String? cookies, void Function(String)? onResponseCookies}) async {
    try {
      final override = requestWith;
      if (override != null) return await override(rawUrl, cookies: cookies);
      final req = await openHttpRequest(
          _httpClient.getUrl(Uri.parse(rawUrl)), _requestTimeout);
      req.headers.set('Referer', 'https://www.bilibili.com');
      req.headers.set('User-Agent', kBiliUserAgent);
      if (cookies != null && cookies.isNotEmpty) {
        // Never forward cookies across redirects.
        req.followRedirects = false;
        req.headers.set('Cookie', cookies);
      }
      final res = await closeHttpRequest(req, _requestTimeout);
      if (res.statusCode == HttpStatus.ok) {
        onResponseCookies
            ?.call(res.cookies.map((c) => '${c.name}=${c.value}').join('; '));
        return await readHttpBody(res, _requestTimeout);
      } else {
        await discardHttpBody(res);
        debugPrint('Bilibili HTTP ${res.statusCode}');
      }
    } catch (e) {
      debugPrint('Bilibili HTTP fetch error: $e');
    }
    return null;
  }

  /// A BV number standing on its own: every one starts `BV1` and is twelve
  /// characters. Without the boundaries any word holding "bv" plus ten
  /// letters ("subversiveness") read as a video id.
  static final RegExp _bvId = RegExp(
    r'(?<![A-Za-z0-9])BV(1[A-Za-z0-9]{9})(?![A-Za-z0-9])',
    caseSensitive: false,
  );

  /// An av number standing on its own ("av170001", not "wav24bit").
  static final RegExp _avId = RegExp(
    r'(?<![A-Za-z0-9])av(\d+)(?![A-Za-z0-9])',
    caseSensitive: false,
  );

  // Extract BV or AV ID from input query
  static String? extractBvOrAvId(String input) {
    // Upper-case prefix; the rest of a BV number is case-sensitive.
    final bvMatch = _bvId.firstMatch(input);
    if (bvMatch != null) return 'BV${bvMatch.group(1)}';

    // The API's `aid` parameter expects bare digits, not the "av" prefix.
    return _avId.firstMatch(input)?.group(1);
  }

  static final RegExp _shareLink = RegExp(
      r'(?:https?://)?(?:www\.)?(?:b23\.tv|bili2233\.cn|acg\.tv)/[^\s]+',
      caseSensitive: false);
  static final RegExp _anyLink =
      RegExp(r'https?://[^\s]+', caseSensitive: false);
  static final RegExp _httpPrefix = RegExp(r'^https?://', caseSensitive: false);
  static final RegExp _trailingPunctuation = RegExp(r'[\)\]】」』）.,;!]+$');

  /// Resolve Bilibili short links (b23.tv / bili2233.cn / acg.tv) that do not
  /// contain a BV directly. Returns the resolved URL or extracted id, or null.
  static Future<String?> _resolveShortLink(String input) async {
    // Find first URL in the input (share text often is `【标题】 https://b23.tv/xxx`)
    // Also handle bare domain without scheme: `b23.tv/xxx`
    final urlMatch = _shareLink.firstMatch(input) ?? _anyLink.firstMatch(input);
    if (urlMatch == null) return null;
    var urlStr = urlMatch.group(0)!;
    if (!_httpPrefix.hasMatch(urlStr)) urlStr = 'https://$urlStr';
    // Strip trailing punctuation that is not part of URL
    urlStr = urlStr.replaceAll(_trailingPunctuation, '');
    final lowerUrl = urlStr.toLowerCase();
    if (!lowerUrl.contains('b23.tv') &&
        !lowerUrl.contains('bili2233.cn') &&
        !lowerUrl.contains('acg.tv')) {
      return null;
    }
    try {
      final parsed = Uri.parse(urlStr);
      final uri =
          parsed.scheme == 'http' ? parsed.replace(scheme: 'https') : parsed;
      // The share host itself, over TLS — not any address that happens to
      // contain its name.
      const hosts = ['b23.tv', 'bili2233.cn', 'acg.tv'];
      if (uri.scheme != 'https' ||
          !hosts.any((h) => uri.host == h || uri.host.endsWith('.$h'))) {
        return null;
      }
      // The redirect itself names the video: read it rather than follow it
      // to a whole page. Each hop is followed by hand, and only to the
      // share hosts or bilibili.com: the link came from pasted text.
      bool trusted(Uri u) =>
          u.scheme == 'https' &&
          (u.host == 'bilibili.com' ||
              u.host.endsWith('.bilibili.com') ||
              hosts.any((h) => u.host == h || u.host.endsWith('.$h')));
      var at = uri;
      const timeout = Duration(seconds: 5);
      for (var hop = 0; hop < 5; hop++) {
        final req = await openHttpRequest(_httpClient.getUrl(at), timeout);
        req.followRedirects = false;
        req.headers.set('User-Agent', kBiliUserAgent);
        req.headers.set('Referer', 'https://www.bilibili.com/');
        final res = await closeHttpRequest(req, timeout);
        final target = res.headers.value(HttpHeaders.locationHeader);
        if (target != null) {
          await discardHttpBody(res);
          final id = extractBvOrAvId(target);
          if (id != null) return id;
          if (!res.isRedirect) return null;
          final next = at.resolve(target);
          if (!trusted(next)) return null;
          at = next;
          continue;
        }
        // Some short links answer 200 with a page naming the video.
        if (res.statusCode != HttpStatus.ok) {
          await discardHttpBody(res);
          return null;
        }
        final body = await readHttpBody(res, timeout);
        final bvInBody = _bvId.firstMatch(body);
        return bvInBody == null ? null : 'BV${bvInBody.group(1)}';
      }
    } catch (e) {
      debugPrint('Resolve short link failed: $e');
    }
    return null;
  }

  static final Map<(String, String, String), Future<String?>> _viewsInFlight =
      {};

  /// A video lookup can serve several simultaneous callers, including
  /// downloads and automatic naming for the same video.
  static Future<String?> _viewBody(String path, String paramKey, String id) {
    final key = (path, paramKey, id);
    return _viewsInFlight.putIfAbsent(
      key,
      () => _fetchViewBody(path, paramKey, id).whenComplete(() {
        _viewsInFlight.remove(key);
      }),
    );
  }

  /// The plain endpoint is tried first, with the signed endpoint as fallback.
  static Future<String?> _fetchViewBody(
      String path, String paramKey, String id) async {
    final plain = await _httpGet('$_baseUrl/x/web-interface/$path'
        '?$paramKey=${Uri.encodeQueryComponent(id)}');
    if (plain != null && !isRiskControlled(plain)) return plain;
    try {
      final cookies = await FingerprintService.getCookieString();
      final signed = await WbiSigner.signParams({
        paramKey: id,
        ...FingerprintService.getDmImgParams(),
      });
      final query = signed.entries
          .map((e) => '${e.key}=${Uri.encodeComponent(e.value.toString())}')
          .join('&');
      return await _httpGet(
        '$_baseUrl/x/web-interface/wbi/$path?$query',
        cookies: cookies,
      );
    } catch (e) {
      debugPrint('Signed $path request failed: $e');
      return null;
    }
  }

  /// Music zones whose name says the video is a rendition. Bilibili no
  /// longer sends zone names, only these ids.
  static const Map<int, String> _renditionZones = {31: '翻唱', 59: '演奏'};

  static const Set<int> _unavailableVideoCodes = {
    -404,
    -400,
    62002,
    62004,
    62012,
  };

  // Fetch Video Info by BV or AV ID.
  //
  // Contract: transport/API failure throws [BiliApiException]; an
  // invalid or unavailable video resolves to [] (a successful "no match").
  static Future<List<Track>> fetchVideoInfo(String idInput) async {
    final id = extractBvOrAvId(idInput) ?? idInput.trim();
    final paramKey = id.toLowerCase().startsWith('bv') ? 'bvid' : 'aid';
    final body = await _viewBody('view', paramKey, id);
    if (body == null) {
      throw const BiliApiException('video info request failed');
    }
    if (isRiskControlled(body)) {
      throw const BiliApiException('video info refused by risk control');
    }
    final dynamic json;
    try {
      json = jsonDecode(body);
    } catch (e) {
      throw BiliApiException('video info parse failed: $e');
    }
    try {
      return _tracksOfView(json);
    } on BiliApiException {
      rethrow;
    } catch (e) {
      // An answer in a shape this build does not know is a failed lookup,
      // not a crash and not "no such video".
      throw BiliApiException('video info in an unexpected shape: $e');
    }
  }

  static List<Track> _tracksOfView(dynamic json) {
    if (json is! Map) throw const FormatException('not an object');
    final code = json['code'];
    if (code == 0 && json['data'] != null) {
      final data = json['data'];
      if (data is Map && data['v_voucher'] != null) {
        throw const BiliApiException('video info refused by risk control');
      }
      final bvid = data['bvid'] as String;
      final title = data['title'] as String;
      final pic = secureUrl(data['pic'] as String? ?? '');
      final owner = data['owner'] ?? {};
      final uploader = owner['name'] as String? ?? '未知UP主';
      final totalDuration = data['duration'] as int? ?? 0;
      final pages = data['pages'] as List? ?? [];

      if (pages.isEmpty) {
        return [
          Track(
            id: '${bvid}_p1',
            bvid: bvid,
            cid: data['cid'] as int? ?? 0,
            title: title,
            rawTitle: title,
            uploader: uploader,
            coverUrl: pic,
            duration: totalDuration,
          )
        ];
      }

      return pages.map((p) {
        final cid = p['cid'] as int;
        final pageNo = p['page'] as int;
        final partTitle = (p['part'] as String? ?? title).trim();
        final pageDuration = p['duration'] as int? ?? totalDuration;

        return Track(
          id: '${bvid}_p$pageNo',
          bvid: bvid,
          cid: cid,
          title: pages.length > 1 && partTitle.isNotEmpty
              ? '$title - P$pageNo: $partTitle'
              : title,
          rawTitle: title,
          uploader: uploader,
          coverUrl: pic,
          duration: pageDuration,
        );
      }).toList();
    }
    if (code is int && _unavailableVideoCodes.contains(code)) {
      return [];
    }
    throw BiliApiException(
      'video info answered code $code',
      code: code is int ? code : null,
    );
  }

  static final Map<String, VideoHints> _hintsMemo = {};
  static final Map<String, Future<VideoHints>> _hintsInFlight = {};

  /// The tags, description, zone and uploader of [bvid], and the music
  /// Bilibili recognised in the part [cid] — evidence for naming the song
  /// when the title alone does not settle it. Never throws: offline (or
  /// refused) is [VideoHints.none], and is asked again next time.
  static Future<VideoHints> fetchVideoHints(String bvid, {int cid = 0}) async {
    if (bvid.isEmpty) return VideoHints.none;
    final memoKey = '$bvid/$cid';
    final cached = _hintsMemo[memoKey];
    if (cached != null) return cached;
    return _hintsInFlight.putIfAbsent(
      memoKey,
      () => _fetchVideoHints(bvid, cid, memoKey).whenComplete(() {
        _hintsInFlight.remove(memoKey);
      }),
    );
  }

  static Future<VideoHints> _fetchVideoHints(
      String bvid, int cid, String memoKey) async {
    final bodies = await Future.wait([
      _viewBody('view', 'bvid', bvid),
      _viewBody('view/detail/tag', 'bvid', bvid),
    ]);
    final view = _dataOf(bodies[0]);
    final tags = _dataOf(bodies[1]);
    if (view is! Map && tags is! List) return VideoHints.none;

    // A track that came from a search carries no cid; it is the first part.
    final part = cid != 0
        ? cid
        : view is Map && view['cid'] is int
            ? view['cid'] as int
            : 0;
    final music = part == 0 ? null : await _recognisedMusic(bvid, part);

    final hints = VideoHints(
      tags: [
        // Topic tags name a campaign (音乐分享官), not the video's content.
        if (tags is List)
          for (final t in tags)
            if (t is Map && t['tag_type'] != 'topic' && t['tag_name'] is String)
              (t['tag_name'] as String).trim(),
      ],
      description: view is Map ? '${view['desc'] ?? ''}'.trim() : '',
      zone: view is Map
          ? '${view['tname'] ?? ''} ${view['tname_v2'] ?? ''} '
                  '${_renditionZones[view['tid']] ?? ''}'
              .trim()
          : '',
      owner: view is Map && view['owner'] is Map
          ? '${view['owner']['name'] ?? ''}'.trim()
          : '',
      musicTitle: music?.title ?? '',
      musicArtists: music?.artists ?? const [],
      cover: view is Map && view['pic'] is String
          ? secureUrl(view['pic'] as String)
          : '',
      complete: view is Map && tags is List && music != null,
    );
    // Half an answer (one request failed) is used but not kept.
    if (hints.complete) {
      if (_hintsMemo.length >= 300) _hintsMemo.remove(_hintsMemo.keys.first);
      _hintsMemo[memoKey] = hints;
    }
    return hints;
  }

  // ---------------------------------------------------------------------------
  // Subtitles
  // ---------------------------------------------------------------------------

  static final Map<String, Subtitles?> _subtitlesMemo = {};
  static final Map<String, Future<Subtitles?>> _subtitlesInFlight = {};
  static int? _subtitleRevision;

  /// The subtitles of one part of [bvid]: the uploader's own when there are
  /// any, else Bilibili's speech recognition; Chinese first. Null when the
  /// part has none, or when they could not be fetched (not remembered, so
  /// asked again next time). Never throws.
  ///
  /// Asked without an account: Bilibili may then list subtitles without
  /// their address, which is the same as having none.
  static Future<Subtitles?> fetchSubtitles(String bvid, {int cid = 0}) async {
    if (bvid.isEmpty) return null;
    // Bilibili gives subtitles to logged-in viewers only.
    await BiliAccountStore.ensureLoaded();
    final account = BiliAccountStore.current.value;
    final revision = BiliAccountStore.revision;
    if (revision != _subtitleRevision) {
      _subtitlesMemo.clear();
      _subtitlesInFlight.clear();
      _subtitleRevision = revision;
    }
    if (account == null) return null;
    final key = '$bvid/$cid';
    if (_subtitlesMemo.containsKey(key)) return _subtitlesMemo[key];
    return _subtitlesInFlight.putIfAbsent(
      key,
      () => _fetchSubtitles(bvid, cid, key, account, revision).whenComplete(() {
        if (revision == _subtitleRevision) _subtitlesInFlight.remove(key);
      }),
    );
  }

  static Future<Subtitles?> _fetchSubtitles(String bvid, int cid, String key,
      BiliAccount account, int revision) async {
    try {
      var part = cid;
      if (part == 0) {
        final view = _dataOf(await _viewBody('view', 'bvid', bvid));
        if (view is Map && view['cid'] is int) part = view['cid'] as int;
      }
      if (part == 0 || revision != BiliAccountStore.revision) return null;
      final list = await _playerSubtitles(bvid, part, account, revision);
      if (list == null || revision != BiliAccountStore.revision) return null;
      final chosen = pickSubtitle(list);
      Subtitles? found;
      if (chosen != null) {
        var url = '${chosen['subtitle_url']}';
        url = secureUrl(url);
        final body = await _httpGet(url);
        if (body == null) return null;
        found = parseSubtitleBody(
          body,
          language: '${chosen['lan'] ?? ''}',
          ai: isAiSubtitle(chosen),
        );
      }
      if (revision != BiliAccountStore.revision) return null;
      if (_subtitlesMemo.length >= 200) {
        _subtitlesMemo.remove(_subtitlesMemo.keys.first);
      }
      return _subtitlesMemo[key] = found;
    } catch (e) {
      debugPrint('Subtitles of $bvid failed: $e');
      return null;
    }
  }

  /// The player's subtitle list for one part; null when it could not be
  /// asked.
  static Future<List<Map>?> _playerSubtitles(
      String bvid, int cid, BiliAccount account, int revision) async {
    final cookies = await _withAccount(account);
    Future<String?> signed() async {
      try {
        final params = await WbiSigner.signParams({
          'bvid': bvid,
          'cid': cid,
          ...FingerprintService.getDmImgParams(),
        });
        if (revision != BiliAccountStore.revision) return null;
        final query = params.entries
            .map((e) => '${e.key}=${Uri.encodeComponent(e.value.toString())}')
            .join('&');
        return await _httpGet('$_baseUrl/x/player/wbi/v2?$query',
            cookies: cookies);
      } catch (e) {
        debugPrint('Signed player request failed: $e');
        return null;
      }
    }

    var data = _dataOf(await signed());
    if (revision != BiliAccountStore.revision) return null;
    data ??= _dataOf(await _httpGet('$_baseUrl/x/player/v2?bvid=$bvid&cid=$cid',
        cookies: cookies));
    if (data is! Map) return null;
    final subtitle = data['subtitle'];
    final list = subtitle is Map ? subtitle['subtitles'] : null;
    return list is List ? list.whereType<Map>().toList() : const [];
  }

  static bool isAiSubtitle(Map entry) =>
      entry['type'] == 1 || '${entry['lan'] ?? ''}'.startsWith('ai-');

  /// Which of a part's subtitles to read: the uploader's over the machine's,
  /// Chinese over other languages; only ones that can actually be fetched.
  @visibleForTesting
  static Map? pickSubtitle(List<Map> list) {
    final usable = [
      for (final s in list)
        if ('${s['subtitle_url'] ?? ''}'.trim().isNotEmpty) s,
    ];
    if (usable.isEmpty) return null;
    int rank(Map s) {
      final lan = '${s['lan'] ?? ''}'.toLowerCase();
      final chinese = lan.contains('zh') ? 0 : 1;
      return (isAiSubtitle(s) ? 2 : 0) + chinese;
    }

    usable.sort((a, b) => rank(a).compareTo(rank(b)));
    return usable.first;
  }

  /// A subtitle file (`{"body": [{"from", "to", "content"}]}`), in order.
  @visibleForTesting
  static Subtitles? parseSubtitleBody(String body,
      {required String language, required bool ai}) {
    try {
      final json = jsonDecode(body);
      final raw = json is Map ? json['body'] : null;
      if (raw is! List) return null;
      final lines = <SubtitleLine>[];
      for (final item in raw) {
        if (item is! Map) continue;
        final from = item['from'], to = item['to'];
        final text = '${item['content'] ?? ''}'.trim();
        if (from is! num || to is! num || text.isEmpty) continue;
        lines.add(
            SubtitleLine(from: from.toDouble(), to: to.toDouble(), text: text));
      }
      lines.sort((a, b) => a.from.compareTo(b.from));
      return Subtitles(language: language, ai: ai, lines: lines);
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // The listener's account (subtitles, favourites, history)
  // ---------------------------------------------------------------------------

  static bool _isCurrentAccount(BiliAccount? account, int revision) =>
      revision == BiliAccountStore.revision &&
      identical(BiliAccountStore.current.value, account);

  /// The device fingerprint and the session captured by the caller.
  static Future<String> _withAccount(BiliAccount? account) async {
    final device = await FingerprintService.getCookieString();
    final session = account?.cookies;
    return [
      if (device.isNotEmpty) device,
      if (session != null && session.isNotEmpty) session,
    ].join('; ');
  }

  static Future<String?> _accountGet(
      String url, BiliAccount? account, int revision) async {
    if (!_isCurrentAccount(account, revision)) return null;
    final cookies = await _withAccount(account);
    if (!_isCurrentAccount(account, revision)) return null;
    final body = await _httpGet(url, cookies: cookies);
    return _isCurrentAccount(account, revision) ? body : null;
  }

  /// Who [cookies] log in as; null when they do not (expired, logged out)
  /// or Bilibili could not be asked.
  static Future<BiliAccount?> accountFor(String cookies) async {
    final device = await FingerprintService.getCookieString();
    final body = await _httpGet('$_baseUrl/x/web-interface/nav',
        cookies: [if (device.isNotEmpty) device, cookies].join('; '));
    return parseNav(body, cookies);
  }

  @visibleForTesting
  static BiliAccount? parseNav(String? body, String cookies) {
    if (body == null) return null;
    try {
      final json = jsonDecode(body);
      final data = json is Map ? json['data'] : null;
      if (data is! Map || data['isLogin'] != true || data['mid'] is! int) {
        return null;
      }
      return BiliAccount(
        cookies: cookies,
        mid: data['mid'] as int,
        name: '${data['uname'] ?? ''}',
        face: secureUrl('${data['face'] ?? ''}'),
      );
    } catch (_) {
      return null;
    }
  }

  static const String _passport = 'https://passport.bilibili.com';

  /// Starts a QR login: the address to show as a code, and the key to poll
  /// with. Null when Bilibili could not be asked.
  static Future<({String url, String key})?> qrLoginStart() async {
    final data = _dataOf(
        await _httpGet('$_passport/x/passport-login/web/qrcode/generate'));
    if (data is! Map) return null;
    final url = data['url'], key = data['qrcode_key'];
    if (url is! String || key is! String || url.isEmpty) return null;
    return (url: url, key: key);
  }

  /// Where a QR login stands: waiting, scanned, expired, or done with the
  /// session's cookies. Null when Bilibili could not be asked.
  static Future<QrLogin?> qrLoginPoll(String key) async {
    var cookies = '';
    final body = await _request(
        '$_passport/x/passport-login/web/qrcode/poll'
        '?qrcode_key=${Uri.encodeQueryComponent(key)}',
        onResponseCookies: (value) => cookies = value);
    return parseQrPoll(_dataOf(body), responseCookies: cookies);
  }

  @visibleForTesting
  static QrLogin? parseQrPoll(Object? data, {String responseCookies = ''}) {
    if (data is! Map) return null;
    switch (data['code']) {
      case 86101:
        return const QrLogin(QrLoginState.waiting);
      case 86090:
        return const QrLogin(QrLoginState.scanned);
      case 86038:
        return const QrLogin(QrLoginState.expired);
      case 0:
        // The cookies come back as the query of a cross-domain address, as
        // written in a cookie (still percent-encoded).
        final url = '${data['url'] ?? ''}';
        final query =
            url.contains('?') ? url.substring(url.indexOf('?') + 1) : '';
        final cookies = BiliAccount.sessionCookies(
            '$responseCookies; ${query.replaceAll('&', ';')}');
        if (!BiliAccount.hasSession(cookies)) {
          return const QrLogin(QrLoginState.failed);
        }
        return QrLogin(QrLoginState.done, cookies);
    }
    return null;
  }

  /// The account's favourites folders: id, name and how many videos.
  static Future<int> createFavoriteFolder(
      BiliAccount account, String title) async {
    final response = await _postFavorite(
        '/x/v3/fav/folder/add', {'title': title, 'privacy': '1'}, account);
    final data = response['data'];
    if (data is! Map || data['id'] is! int) {
      throw const BiliApiException('收藏夹创建结果不完整');
    }
    return data['id'] as int;
  }

  static Future<void> addVideoToFavorite(
      BiliAccount account, int folderId, String bvid) async {
    await _changeVideoFavorite(account, folderId, bvid, add: true);
  }

  static Future<void> removeVideoFromFavorite(
      BiliAccount account, int folderId, String bvid) async {
    await _changeVideoFavorite(account, folderId, bvid, add: false);
  }

  static Future<void> _changeVideoFavorite(
      BiliAccount account, int folderId, String bvid,
      {required bool add}) async {
    final body = await _viewBody('view', 'bvid', bvid);
    final view = _dataOf(body);
    if (view is! Map || view['aid'] is! int) {
      int? code;
      if (body != null) {
        try {
          final decoded = jsonDecode(body);
          if (decoded is Map && decoded['code'] is int) {
            code = decoded['code'] as int;
          }
        } catch (_) {}
      }
      throw BiliApiException('无法读取视频信息', code: code);
    }
    await _postFavorite(
        '/x/v3/fav/resource/deal',
        {
          'rid': '${view['aid']}',
          'type': '2',
          'add_media_ids': add ? '$folderId' : '',
          'del_media_ids': add ? '' : '$folderId',
        },
        account);
  }

  static Future<List<({int id, String title, int count})>?> favoriteFolders(
      BiliAccount account) async {
    final data = _dataOf(await _accountGet(
        '$_baseUrl/x/v3/fav/folder/created/list-all?up_mid=${account.mid}',
        account,
        BiliAccountStore.revision));
    if (data is! Map) return data == null ? null : const [];
    final list = data['list'];
    if (list is! List) return const [];
    return [
      for (final f in list)
        if (f is Map && f['id'] is int)
          (
            id: f['id'] as int,
            title: unescapeHtml('${f['title'] ?? ''}'),
            count: f['media_count'] is int ? f['media_count'] as int : 0,
          ),
    ];
  }

  /// One complete favourites page. A failed later page is never mistaken
  /// for the end of a folder; callers can retry from the same page.
  static Future<({List<Track> tracks, bool hasMore})> favoritePage(
      int folderId, int page,
      {BiliAccount? account}) async {
    await BiliAccountStore.ensureLoaded();
    account ??= BiliAccountStore.current.value;
    return _favoritePage(folderId, page, account, BiliAccountStore.revision);
  }

  static Future<({List<Track> tracks, bool hasMore})> _favoritePage(
      int folderId, int page, BiliAccount? account, int revision) async {
    final data = _dataOf(await _accountGet(
        '$_baseUrl/x/v3/fav/resource/list'
        '?media_id=$folderId&pn=$page&ps=20&platform=web',
        account,
        revision));
    if (!_isCurrentAccount(account, revision)) {
      throw const BiliApiException('账号已更改，请重新打开收藏夹');
    }
    if (data is! Map) {
      throw const BiliApiException('收藏夹读取失败，请重试');
    }
    final medias = data['medias'];
    final hasMore = data['has_more'] == true;
    if (medias == null && !hasMore) {
      return (tracks: const <Track>[], hasMore: false);
    }
    if (medias is! List) {
      throw const BiliApiException('收藏夹读取失败，请重试');
    }
    if (medias.isEmpty && hasMore) {
      throw const BiliApiException('收藏夹返回不完整，请重试');
    }
    return (tracks: parseFavoritePage(data), hasMore: hasMore);
  }

  static Future<List<Track>?> favoriteTracks(int folderId, {int? max}) async {
    await BiliAccountStore.ensureLoaded();
    final account = BiliAccountStore.current.value;
    final revision = BiliAccountStore.revision;
    final out = <Track>[];
    final seen = <String>{};
    const maxPages = 250;
    const maxEmptyPages = 10;
    var emptyPages = 0;
    try {
      for (var page = 1; max == null || out.length < max; page++) {
        if (page > maxPages) {
          throw const BiliApiException('收藏夹页数过多，请重试');
        }
        final result = await _favoritePage(folderId, page, account, revision);
        final before = out.length;
        for (final track in result.tracks) {
          if (seen.add(track.id)) out.add(track);
        }
        if (result.hasMore && out.length == before) {
          if (result.tracks.isNotEmpty) {
            throw const BiliApiException('收藏夹分页重复，请重试');
          }
          if (++emptyPages >= maxEmptyPages) {
            throw const BiliApiException('收藏夹连续空页过多，请重试');
          }
        } else {
          emptyPages = 0;
        }
        if (!result.hasMore) break;
      }
      return max == null ? out : out.take(max).toList();
    } on BiliApiException catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static List<Track> parseFavoritePage(Map data) {
    final medias = data['medias'];
    if (medias is! List) return const [];
    return [
      for (final m in medias)
        if (m is Map &&
            m['type'] == 2 && // a video (not audio or a collection)
            m['bvid'] is String &&
            (m['bvid'] as String).isNotEmpty &&
            // 已失效视频: deleted, nothing to download.
            m['attr'] != 9 &&
            m['attr'] != 1 &&
            m['title'] != '已失效视频')
          Track(
            id: '${m['bvid']}_p1',
            bvid: m['bvid'] as String,
            cid: m['ugc'] is Map && m['ugc']['first_cid'] is int
                ? m['ugc']['first_cid'] as int
                : 0,
            title: unescapeHtml('${m['title'] ?? ''}'),
            rawTitle: unescapeHtml('${m['title'] ?? ''}'),
            uploader: m['upper'] is Map ? '${m['upper']['name'] ?? ''}' : '',
            coverUrl: secureUrl('${m['cover'] ?? ''}'),
            duration: m['duration'] is int ? m['duration'] as int : 0,
          ),
    ];
  }

  /// Music zone names Bilibili gives in a watch history (both the old
  /// partitions and the 2025 ones).
  static final RegExp _musicZoneName =
      RegExp(r'音乐|翻唱|演奏|VOCALOID|UTAU|MV|电音|说唱');

  /// Songs the account has watched lately, newest first: videos from the
  /// music zones only. Null when it could not be fetched (or nobody is
  /// logged in).
  static Future<List<Track>?> watchHistory(
      {int max = 30, int maxPages = 4, BiliAccount? account}) async {
    if (max <= 0 || maxPages <= 0) return const [];
    final requestedRevision = BiliAccountStore.revision;
    await BiliAccountStore.ensureLoaded();
    final revision =
        account == null ? BiliAccountStore.revision : requestedRevision;
    account ??= BiliAccountStore.current.value;
    if (account == null || !_isCurrentAccount(account, revision)) return null;
    final cookies = await _withAccount(account);
    if (!_isCurrentAccount(account, revision)) return null;
    final out = <Track>[];
    final seen = <String>{};
    final cursors = <String>{};
    var cursor = '';
    for (var page = 0; page < maxPages && out.length < max; page++) {
      final data = _dataOf(await _httpGet(
          '$_baseUrl/x/web-interface/history/cursor?ps=30&type=archive$cursor',
          cookies: cookies));
      if (!_isCurrentAccount(account, revision)) return null;
      if (data is! Map) return page == 0 ? null : out;
      for (final track in parseHistory(data)) {
        if (seen.add(track.id)) out.add(track);
      }
      final list = data['list'];
      final next = data['cursor'];
      if (list is! List || list.isEmpty || next is! Map || next['max'] == 0) {
        break;
      }
      if (next['max'] is! num || next['view_at'] is! num) break;
      cursor = '&max=${next['max']}&view_at=${next['view_at']}'
          '&business=${Uri.encodeQueryComponent('${next['business'] ?? 'archive'}')}';
      if (!cursors.add(cursor)) break;
    }
    return out.take(max).toList();
  }

  /// Ignore accidental starts. -1 means completed; older responses may
  /// omit progress, in which case the history remains a weak taste signal.
  static bool _engagedHistory(Map item) {
    final progress = item['progress'];
    if (progress is! num || progress == -1) return true;
    if (progress <= 0) return false;
    final duration = item['duration'];
    return progress >= 30 ||
        (duration is num && duration > 0 && progress / duration >= 0.5);
  }

  @visibleForTesting
  static List<Track> parseHistory(Map data) {
    final list = data['list'];
    if (list is! List) return const [];
    return [
      for (final item in list)
        if (item is Map &&
            item['history'] is Map &&
            item['history']['bvid'] is String &&
            (item['history']['bvid'] as String).isNotEmpty &&
            _engagedHistory(item) &&
            _musicZoneName.hasMatch('${item['tag_name'] ?? ''}') &&
            !RegExp(r'教学|乐评|盘点').hasMatch('${item['tag_name']}'))
          Track(
            id: '${item['history']['bvid']}_p${item['history']['page'] is int && (item['history']['page'] as int) > 0 ? item['history']['page'] : 1}',
            bvid: item['history']['bvid'] as String,
            cid: item['history']['cid'] is int
                ? item['history']['cid'] as int
                : 0,
            title: unescapeHtml('${item['title'] ?? ''}'),
            rawTitle: unescapeHtml('${item['title'] ?? ''}'),
            uploader: '${item['author_name'] ?? ''}',
            coverUrl: secureUrl('${item['cover'] ?? ''}'),
            duration: item['duration'] is int ? item['duration'] as int : 0,
          ),
    ];
  }

  /// The `data` of a code-0 answer, or null.
  static Object? _dataOf(String? body) {
    if (body == null) return null;
    try {
      final json = jsonDecode(body);
      return json is Map && json['code'] == 0 ? json['data'] : null;
    } catch (_) {
      return null;
    }
  }

  /// The song Bilibili's own recognition found in one part of a video — the
  /// "发现《…》" card under its player. An empty title when it found none;
  /// null when it could not be asked.
  static Future<({String title, List<String> artists})?> _recognisedMusic(
      String bvid, int cid) async {
    const nothing = (title: '', artists: <String>[]);
    try {
      final cookies = await FingerprintService.getCookieString();
      final signed = await WbiSigner.signParams({'bvid': bvid, 'cid': cid});
      final query = signed.entries
          .map((e) => '${e.key}=${Uri.encodeComponent(e.value.toString())}')
          .join('&');
      final player = _dataOf(await _httpGet(
        '$_baseUrl/x/player/wbi/v2?$query',
        cookies: cookies,
      ));
      Object? id;
      if (player is Map) {
        final card = player['bgm_info'];
        id = card is Map ? card['music_id'] : null;
      } else {
        // The signed player request is the first thing risk control
        // refuses. The video's detail page lists the same card among its
        // tags, and answers when the player does not.
        final detail = _dataOf(await _viewBody('view/detail', 'bvid', bvid));
        if (detail is! Map) return null;
        id = recognisedMusicIdIn(detail, cid);
        if (id == null) return null;
      }
      if (id is! String || id.isEmpty) return nothing;

      final detail = _dataOf(await _httpGet(
        '$_baseUrl/x/copyright-music-publicity/bgm/detail'
        '?music_id=${Uri.encodeQueryComponent(id)}',
        cookies: cookies,
      ));
      if (detail is! Map) return null;
      return parseRecognisedMusic(detail);
    } catch (e) {
      debugPrint('Recognised music lookup failed: $e');
      return null;
    }
  }

  /// The id of the music a `view/detail` answer lists for the part [cid]:
  /// empty when it lists none for that part, null when the answer is not
  /// in a shape to tell.
  @visibleForTesting
  static String? recognisedMusicIdIn(Map detail, int cid) {
    final tags = detail['Tags'];
    if (tags is! List) return null;
    for (final t in tags) {
      if (t is! Map || t['tag_type'] != 'bgm') continue;
      final id = t['music_id'];
      if (id is! String || id.isEmpty) continue;
      // The card belongs to one part; its link says which.
      final part =
          RegExp(r'[?&]cid=(\d+)').firstMatch('${t['jump_url'] ?? ''}');
      if (part == null || part.group(1) == '$cid') return id;
    }
    return '';
  }

  /// Reads a `bgm/detail` answer: the title, and the artists it lists as
  /// one string ("五月天,周深", "宋雨琦/五月天").
  @visibleForTesting
  static ({String title, List<String> artists}) parseRecognisedMusic(
      Map detail) {
    final title = detail['music_title'];
    final artists = detail['origin_artist'];
    return (
      title: title is String ? title.trim() : '',
      artists: [
        if (artists is String)
          for (final name in artists.split(RegExp(r'[,，/／、]')))
            if (name.trim().isNotEmpty) name.trim(),
      ],
    );
  }

  /// The preferred audio stream and its loudness measurement, when available.
  static Future<Map<String, String>?> fetchAudioStream(
      String bvid, int cid) async {
    await for (final source in audioStreamSources(bvid, cid)) {
      return source;
    }
    return null;
  }

  /// Audio offers from Bilibili's playback endpoints. Advance to the next
  /// offer only after the caller has exhausted the current CDN links.
  static Stream<Map<String, String>> audioStreamSources(String bvid, int cid,
      {bool Function()? isCancelled}) async* {
    try {
      var part = const <String, String>{};
      if (cid == 0) {
        final first = await _resolveFirstAudioPart(bvid);
        if (first == null) return;
        cid = first.cid;
        part = first.metadata;
      }
      if (isCancelled?.call() ?? false) return;

      // Request the supported DASH feature flags, including Hi-Res audio.
      // The additional 4096 bit makes Bilibili reject the whole request
      // with -400, rather than returning a higher-quality stream.
      final rawParams = {
        'bvid': bvid,
        'cid': cid,
        'fnval': 4048,
        'fnver': 0,
        'fourk': 1,
        // Asks for the `volume` block (EBU R128 measurements).
        'voice_balance': 1,
      };

      var cookies = await BiliAccountStore.cookies();
      var offeredAudio = false;
      for (final fnval in [4048, 16]) {
        for (final signedRequest in [true, false]) {
          if (isCancelled?.call() ?? false) return;
          final params = {...rawParams, 'fnval': fnval};
          final query =
              signedRequest ? await WbiSigner.signParams(params) : params;
          final queryStr = query.entries
              .map((e) => '${e.key}=${Uri.encodeComponent(e.value.toString())}')
              .join('&');
          final endpoint = signedRequest ? 'wbi/playurl' : 'playurl';
          final url = '$_baseUrl/x/player/$endpoint?$queryStr';
          var json = _jsonObject(await _httpGet(url, cookies: cookies));
          if (json?['code'] == -101 && cookies != null) {
            // _httpGet expires the matching login. Try the same public
            // endpoint again anonymously and leave later attempts anonymous.
            cookies = null;
            json = _jsonObject(await _httpGet(url));
          }
          final stream = parseAudioStream(json);
          if (stream != null) {
            offeredAudio = true;
            yield {...stream, ...part};
            continue;
          }
          if (json?['code'] == -400) continue;
          final refusal = unavailableReason(json);
          if (refusal != null) {
            if (!offeredAudio) yield {'unavailable': refusal};
            return;
          }
        }
      }
    } catch (e) {
      debugPrint('Failed to fetch audio stream: $e');
    }
  }

  static Future<({int cid, Map<String, String> metadata})?>
      _resolveFirstAudioPart(String bvid) async {
    try {
      final tracks = await fetchVideoInfo(bvid);
      if (tracks.isNotEmpty && tracks.first.cid > 0) {
        final first = tracks.first;
        return (
          cid: first.cid,
          metadata: {
            if (tracks.length > 1) ...{
              'partTitle': first.title,
              'partDuration': '${first.duration}',
            },
          },
        );
      }
    } on BiliApiException catch (e) {
      debugPrint('Video detail failed, trying the page list: $e');
    }

    final url =
        Uri.https('api.bilibili.com', '/x/player/pagelist', {'bvid': bvid});
    final pages = _dataOf(await _httpGet(url.toString()));
    if (pages is! List) return null;
    for (final item in pages) {
      if (item is! Map || _readInt(item['page']) != 1) continue;
      final cid = _readInt(item['cid']);
      if (cid == null || cid <= 0) continue;
      final title = item['part'];
      final duration = _readInt(item['duration']);
      return (
        cid: cid,
        metadata: {
          if (pages.length > 1 && title is String && title.trim().isNotEmpty)
            'partName': title.trim(),
          if (duration != null && duration > 0) 'partDuration': '$duration',
        },
      );
    }
    return null;
  }

  static Map? _jsonObject(String? body) {
    if (body == null) return null;
    try {
      final value = jsonDecode(body);
      return value is Map ? value : null;
    } on FormatException {
      return null;
    }
  }

  /// Bilibili's codes for "too many requests" and its own trouble: worth
  /// asking again in a while, unlike every other refusal.
  static const Set<int> _transientCodes = {
    -352,
    -401,
    -412,
    412,
    -500,
    -503,
    -509,
    -799,
  };

  /// Why Bilibili will not give this video's audio to anyone (deleted,
  /// hidden, members only, another region), when that is what it said;
  /// null for a request that merely failed.
  @visibleForTesting
  static String? unavailableReason(dynamic json) {
    if (json is! Map) return null;
    final code = json['code'];
    if (code is! int || code == 0 || _transientCodes.contains(code)) {
      return null;
    }
    final message = json['message'];
    return message is String && message.isNotEmpty && message != '$code'
        ? message
        : '视频无法播放';
  }

  /// Reads a `playurl` answer: the stream to download, and Bilibili's
  /// loudness measurement when it sent one. Null when it names no stream.
  @visibleForTesting
  static Map<String, String>? parseAudioStream(dynamic json) {
    final preferred = _parsePreferredAudioStream(json);
    if (preferred == null || json is! Map || json['data'] is! Map) {
      return preferred;
    }
    final data = json['data'] as Map;
    final dash = data['dash'];
    final alternatives = <Map<String, String>>[];
    final seen = <String>{preferred['url']!};

    void add(Map<String, dynamic> candidate) {
      final stream = _parsePreferredAudioStream({'code': 0, 'data': candidate});
      if (stream != null && seen.add(stream['url']!)) alternatives.add(stream);
    }

    if (dash is Map) {
      for (final key in ['flac', 'dolby']) {
        if (dash[key] != null) {
          add({
            'dash': {key: dash[key]}
          });
        }
      }
      if (dash['audio'] is List) {
        for (final audio in dash['audio'] as List) {
          add({
            'dash': {
              'audio': [audio]
            }
          });
        }
      }
    }
    if (data['durl'] is List) add({'durl': data['durl']});
    alternatives.sort((a, b) =>
        audioQualityRank(int.tryParse(b['qualityId'] ?? '') ?? 0).compareTo(
            audioQualityRank(int.tryParse(a['qualityId'] ?? '') ?? 0)));
    if (alternatives.isNotEmpty) {
      preferred['alternateStreams'] = jsonEncode(alternatives);
    }
    return preferred;
  }

  static Map<String, String>? _parsePreferredAudioStream(dynamic json) {
    if (json is! Map || json['code'] != 0 || json['data'] is! Map) return null;
    final data = json['data'] as Map;
    final volume = data['volume'];
    final measured = volume is Map ? volume['measured_i'] : null;
    final loudness = <String, String>{
      if (measured is num && measured < 0) 'loudness': '$measured',
    };

    final dash = data['dash'] is Map ? data['dash'] as Map : null;

    // 1. Hi-Res Lossless (FLAC, 30251)
    if (dash != null) {
      final flac = _extractBestStream(
          dash['flac'] is Map ? dash['flac']['audio'] : null);
      if (flac != null) {
        return {
          'url': secureUrl(flac.url),
          if (flac.backups.isNotEmpty) 'backupUrls': jsonEncode(flac.backups),
          'quality': 'Hi-Res 无损',
          'qualityId': '${flac.id ?? 30251}',
          if (flac.bandwidth != null) 'bandwidth': '${flac.bandwidth}',
          ...loudness,
        };
      }

      // 2. Dolby Atmos (30250)
      final dolby = _extractBestStream(
          dash['dolby'] is Map ? dash['dolby']['audio'] : null);
      if (dolby != null) {
        return {
          'url': secureUrl(dolby.url),
          if (dolby.backups.isNotEmpty) 'backupUrls': jsonEncode(dolby.backups),
          'quality': '杜比全景声',
          'qualityId': '${dolby.id ?? 30250}',
          if (dolby.bandwidth != null) 'bandwidth': '${dolby.bandwidth}',
          ...loudness,
        };
      }
    }

    // 3. Best DASH audio track
    final bestDash = dash != null ? _extractBestStream(dash['audio']) : null;

    // If best DASH is 320k/高音质 (id 30280 or bandwidth >= 250000), prefer it over durl.
    if (bestDash != null &&
        (bestDash.id == 30280 || (bestDash.bandwidth ?? 0) >= 250000)) {
      return {
        'url': secureUrl(bestDash.url),
        if (bestDash.backups.isNotEmpty)
          'backupUrls': jsonEncode(bestDash.backups),
        'quality': '320k 高品质',
        'qualityId': '${bestDash.id ?? 30280}',
        if (bestDash.bandwidth != null) 'bandwidth': '${bestDash.bandwidth}',
        ...loudness,
      };
    }

    // 4. The plain stream (standard m4a/mp4 container) is preferred over standard DASH.
    final durl = data['durl'];
    if (durl is List && durl.isNotEmpty && durl.first is Map) {
      final url = (durl.first as Map)['url'];
      if (url is String && url.isNotEmpty) {
        final backups = _backupUrls(durl.first as Map, url);
        return {
          'url': secureUrl(url),
          if (backups.isNotEmpty) 'backupUrls': jsonEncode(backups),
          'quality': '高品质 AAC/M4A',
          'qualityId': '30200',
          ...loudness,
        };
      }
    }

    // 5. Standard DASH audio track (132k, 64k).
    if (bestDash != null) {
      final label =
          (bestDash.id == 30232 || (bestDash.bandwidth ?? 0) >= 100000)
              ? '132k 标准'
              : '64k 普通';
      return {
        'url': secureUrl(bestDash.url),
        if (bestDash.backups.isNotEmpty)
          'backupUrls': jsonEncode(bestDash.backups),
        'quality': label,
        'qualityId': '${bestDash.id ?? 30232}',
        if (bestDash.bandwidth != null) 'bandwidth': '${bestDash.bandwidth}',
        ...loudness,
      };
    }

    return null;
  }

  static _DashAudioStream? _extractBestStream(dynamic item) {
    if (item is List) {
      final streams =
          item.map(_extractAudioStream).whereType<_DashAudioStream>().toList();
      if (streams.isEmpty) return null;
      streams.sort((a, b) => (b.bandwidth ?? 0) - (a.bandwidth ?? 0));
      return streams.first;
    }
    return _extractAudioStream(item);
  }

  static _DashAudioStream? _extractAudioStream(dynamic item) {
    if (item is List && item.isNotEmpty) {
      return _extractAudioStream(item.first);
    }
    if (item is! Map) return null;
    String? url;
    for (final key in ['baseUrl', 'base_url']) {
      final v = item[key];
      if (v is String && v.isNotEmpty) {
        url = v;
        break;
      }
    }
    final backups = _backupUrls(item, url);
    if (url == null && backups.isNotEmpty) url = backups.removeAt(0);
    if (url == null || url.isEmpty) return null;
    final id = item['id'] is num ? (item['id'] as num).toInt() : null;
    final bw =
        item['bandwidth'] is num ? (item['bandwidth'] as num).toInt() : null;
    return _DashAudioStream(url: url, backups: backups, id: id, bandwidth: bw);
  }

  static List<String> _backupUrls(Map item, String? primary) {
    final seen = <String>{if (primary != null) secureUrl(primary)};
    return [
      for (final raw in [item['backupUrl'], item['backup_url']])
        if (raw is List)
          for (final value in raw)
            if (value is String &&
                value.isNotEmpty &&
                seen.add(secureUrl(value)))
              secureUrl(value),
    ];
  }

  /// Integrated loudness (LUFS) of one video part, or null when Bilibili has
  /// no measurement or the request failed.
  static Future<double?> fetchLoudness(String bvid, int cid) async {
    final info = await fetchAudioStream(bvid, cid);
    return double.tryParse(info?['loudness'] ?? '');
  }

  // Search Bilibili catalog for ANY query.
  //
  // Contract: a successful request with no matches resolves to []. Every
  // applicable request/fallback attempt failing throws [BiliApiException].
  static Future<List<Track>> search(String query) async =>
      (await startSearch(query)).tracks;

  /// Starts a search and keeps the selected filter with this caller's pages.
  /// A direct video already includes all of its parts in the first response.
  static Future<BiliSearchResult> startSearch(String query,
      {bool Function()? isCancelled}) async {
    query = query.trim();
    const emptyPage = (tracks: <Track>[], hasMore: false);
    const emptyResult = (tracks: <Track>[], next: null);
    bool cancelled() => isCancelled?.call() ?? false;
    if (query.isEmpty || cancelled()) return emptyResult;

    // A BV number or a link never goes through the keyword search: asking for
    // something by id means you want exactly it, whatever zone it lives in.
    // When there is no such video the text was not an id after all ("AV1
    // 编码"), and is searched for like any other.
    final directId = extractBvOrAvId(query);
    if (directId != null) {
      final direct = await fetchVideoInfo(directId);
      if (cancelled()) return emptyResult;
      if (direct.isNotEmpty) return (tracks: direct, next: null);
    }
    // Handle Bilibili short share links (b23.tv / bili2233.cn) that hide the BV
    // behind a redirect. The pasted share text is often `【标题】 https://b23.tv/xxx`
    if (_shareLink.hasMatch(query)) {
      try {
        final resolved =
            await _resolveShortLink(query).timeout(const Duration(seconds: 6));
        if (cancelled()) return emptyResult;
        if (resolved != null) {
          final viaResolved = await fetchVideoInfo(resolved);
          if (cancelled()) return emptyResult;
          if (viaResolved.isNotEmpty) return (tracks: viaResolved, next: null);
        }
      } catch (e) {
        debugPrint('Short link resolve error: $e');
      }
    }
    if (cancelled()) return emptyResult;

    // Give the music search a head start. General search does not need a
    // signature or a fingerprint, so it can answer while those are loading.
    final tryGeneral = Completer<void>();
    final delay = Timer(const Duration(milliseconds: 650), tryGeneral.complete);
    var finished = false;
    bool shouldStop() => finished || cancelled();
    Future<BiliSearchPage> fetchClassified(bool musicOnly, int page) =>
        _searchByType(
          query,
          musicOnly: musicOnly,
          page: page,
          shouldStop: () => cancelled() || (page == 1 && finished),
        );
    Future<BiliSearchPage> fetchGeneral(bool musicOnly, int page) async {
      if (cancelled()) return emptyPage;
      return _searchGeneral(query, musicOnly: musicOnly, page: page);
    }

    final classified =
        _searchCatalog(fetchClassified, fetchGeneral, shouldStop: shouldStop)
            .then((result) {
      if ((result == null || result.tracks.isEmpty) &&
          !tryGeneral.isCompleted) {
        delay.cancel();
        tryGeneral.complete();
      }
      return result;
    });
    final general = tryGeneral.future.then((_) =>
        _searchCatalog(fetchGeneral, fetchClassified, shouldStop: shouldStop));
    var confirmedEmpty = false;
    try {
      await for (final result in Stream.fromFutures([
        classified.timeout(const Duration(seconds: 9), onTimeout: () => null),
        general.timeout(const Duration(seconds: 9), onTimeout: () => null),
      ])) {
        if (result == null) continue;
        if (result.tracks.isNotEmpty) return result;
        confirmedEmpty = true;
      }
    } finally {
      finished = true;
      delay.cancel();
      if (!tryGeneral.isCompleted) tryGeneral.complete();
    }
    if (confirmedEmpty || cancelled()) return emptyResult;
    throw const BiliApiException('search unavailable');
  }

  /// Try the music filter before the full catalog, and keep that filter
  /// when following pages move to another endpoint.
  static Future<BiliSearchResult?> _searchCatalog(
    _FetchSearchPage fetch,
    _FetchSearchPage alternate, {
    required bool Function() shouldStop,
  }) async {
    for (final musicOnly in [true, false]) {
      if (shouldStop()) return null;
      try {
        final result = await fetch(musicOnly, 1);
        if (result.tracks.isNotEmpty || !musicOnly) {
          return (
            tracks: result.tracks,
            next: result.hasMore
                ? _continueSearch(fetch, alternate, musicOnly: musicOnly)
                : null,
          );
        }
      } on BiliApiException catch (e) {
        debugPrint('Search endpoint failed: $e');
      }
    }
    return null;
  }

  static BiliSearchContinuation _continueSearch(
      _FetchSearchPage primary, _FetchSearchPage fallback,
      {required bool musicOnly}) {
    return (page) async {
      const timeout = Duration(seconds: 5);
      try {
        return await primary(musicOnly, page).timeout(timeout);
      } catch (e) {
        if (e is! BiliApiException && e is! TimeoutException) rethrow;
      }
      final result = await fallback(musicOnly, page).timeout(timeout);
      (primary, fallback) = (fallback, primary);
      return result;
    };
  }

  static Future<BiliSearchPage> _searchGeneral(String query,
      {required bool musicOnly, required int page}) async {
    final url =
        Uri.https('api.bilibili.com', '/x/web-interface/search/all/v2', {
      'keyword': query,
      'page': page.toString(),
      if (musicOnly) 'tids': _musicZoneId.toString(),
    });
    final data = _searchData(await _httpGet(url.toString()));
    if (data == null) {
      throw const BiliApiException('general search unavailable');
    }
    if (data['result'] case final List groups) {
      final responsePage = _readInt(data['page']);
      // Some deployments answer page 1 regardless of the requested page.
      // Repeatedly handing them the same request would keep pagination open.
      if (page > 1 && responsePage != page) {
        return (tracks: const <Track>[], hasMore: false);
      }
      final videos = [
        for (final group in groups)
          if (group is Map &&
              group['result_type'] == 'video' &&
              group['data'] is List)
            ...group['data'] as List,
      ];
      final tracks = _searchTracks(videos);
      final pageInfo = data['pageinfo'];
      final videoInfo = pageInfo is Map ? pageInfo['video'] : null;
      final pageCount =
          _readInt(videoInfo is Map ? videoInfo['pages'] : null) ??
              _readInt(data['numPages']);
      return (
        tracks: tracks,
        hasMore: tracks.isNotEmpty &&
            responsePage == page &&
            (pageCount ?? 0) > page,
      );
    }
    if (_readInt(data['numResults']) == 0) {
      return (tracks: const <Track>[], hasMore: false);
    }
    throw const BiliApiException('general search response was incomplete');
  }

  static Future<BiliSearchPage> _searchByType(String query,
      {required bool musicOnly,
      required int page,
      required bool Function() shouldStop}) async {
    if (shouldStop()) return (tracks: const <Track>[], hasMore: false);
    final params = <String, String>{
      'search_type': 'video',
      'keyword': query,
      'page': page.toString(),
      'order': 'totalrank',
      if (musicOnly) 'tids': _musicZoneId.toString(),
    };
    final (cookies, signed) = await (
      FingerprintService.getCookieString(),
      WbiSigner.signParams({...params, ...FingerprintService.getDmImgParams()}),
    ).wait;
    final signedQuery = signed.entries
        .map((e) => '${e.key}=${Uri.encodeComponent(e.value.toString())}')
        .join('&');
    final primary =
        Uri.parse('$_baseUrl/x/web-interface/wbi/search/type?$signedQuery');
    final fallback =
        Uri.https('api.bilibili.com', '/x/web-interface/search/type', params);
    for (final url in [primary, fallback]) {
      if (shouldStop()) return (tracks: const <Track>[], hasMore: false);
      final data =
          _searchData(await _httpGet(url.toString(), cookies: cookies));
      final raw = data?['result'];
      final videos = raw is Map ? raw['video'] : raw;
      if (videos is List) {
        final responsePage = _readInt(data?['page']);
        if (responsePage != null && responsePage != page) continue;
        final tracks = _searchTracks(videos);
        final pages = _readInt(data?['numPages']);
        return (
          tracks: tracks,
          hasMore: tracks.isNotEmpty && (pages == null || page < pages),
        );
      }
      if (_readInt(data?['numResults']) == 0) {
        return (tracks: const <Track>[], hasMore: false);
      }
    }
    throw const BiliApiException('video search unavailable');
  }

  static int? _readInt(Object? value) => value is int
      ? value
      : value is String
          ? int.tryParse(value)
          : null;

  /// A refusal, challenge page or incomplete response cannot prove there
  /// were no matches.
  static Map? _searchData(String? body) {
    if (body == null) return null;
    try {
      final json = jsonDecode(body);
      if (json is Map && json['code'] == 0 && json['data'] is Map) {
        final data = json['data'] as Map;
        if (data['v_voucher'] == null) return data;
      }
    } on FormatException {
      // Some upstream failures return HTML.
    }
    return null;
  }

  static List<Track> _searchTracks(List videos) {
    final tracks = <Track>[];
    for (final item in videos) {
      if (item is! Map) continue;
      final bvid = item['bvid'];
      if (bvid is! String || bvid.isEmpty) continue;

      final rawTitle = item['title'];
      final cleanTitle = rawTitle is String
          ? unescapeHtml(rawTitle.replaceAll(_htmlTagRegex, ''))
          : '';
      final author = item['author'];
      final pic = item['pic'];

      int durationSec = 0;
      final durRaw = item['duration'];
      if (durRaw is String) {
        final parts =
            durRaw.split(':').map((e) => int.tryParse(e) ?? 0).toList();
        if (parts.length == 2) {
          durationSec = parts[0] * 60 + parts[1];
        } else if (parts.length == 3) {
          durationSec = parts[0] * 3600 + parts[1] * 60 + parts[2];
        }
      } else if (durRaw is int) {
        durationSec = durRaw;
      }

      // Search results are always the video's first part, and the search
      // API does not return a cid — hence the page-based id: keying on
      // cid would have produced `bvid_0` here and `bvid_<cid>` for the
      // same video opened by BV number, i.e. two entries for one song
      // with separate download state.
      tracks.add(Track(
        id: '${bvid}_p1',
        bvid: bvid,
        cid: item['cid'] is int ? item['cid'] as int : 0,
        title: cleanTitle,
        rawTitle: cleanTitle,
        uploader: author is String ? unescapeHtml(author) : 'UP主',
        coverUrl: pic is String ? secureUrl(pic) : '',
        duration: durationSec,
      ));
    }
    return tracks;
  }

  /// Music sub-zones whose videos are songs: original, cover, VOCALOID,
  /// performance, MV, live, general and electronic. Reviews, rankings and
  /// lessons (乐评盘点, 音乐教学) are about songs, not songs.
  static const Set<int> songZones = {28, 31, 30, 59, 193, 29, 130, 194};

  /// What Bilibili lists beside [bvid] (相关推荐): the videos people who
  /// watch it go on to watch. Only songs ([songZones]) are kept, with their
  /// play counts. Throws [BiliApiException] when it could not be asked.
  static Future<List<({Track track, int views})>> related(String bvid) async {
    final body = await _viewBody('archive/related', 'bvid', bvid);
    if (body == null || isRiskControlled(body)) {
      throw BiliApiException('related to $bvid: no answer');
    }
    final dynamic json;
    try {
      json = jsonDecode(body);
    } catch (e) {
      throw BiliApiException('related to $bvid: parse failed: $e');
    }
    if (json is! Map || json['code'] != 0) {
      final code = json is Map ? json['code'] : null;
      throw BiliApiException(
        'related to $bvid: answered code $code',
        code: code is int ? code : null,
      );
    }
    return parseRelated(body);
  }

  @visibleForTesting
  static List<({Track track, int views})> parseRelated(String body) {
    final data = _dataOf(body);
    if (data is! List) return const [];
    final out = <({Track track, int views})>[];
    for (final item in data) {
      if (item is! Map) continue;
      final bvid = item['bvid'];
      if (bvid is! String || bvid.isEmpty) continue;
      // A video without a zone id is let through (title and length are
      // still checked by the caller): should Bilibili stop sending the old
      // ids, recommendations thin out rather than vanish.
      final tid = item['tid'];
      if (tid is int && tid != 0 && !songZones.contains(tid)) continue;
      final title = unescapeHtml('${item['title'] ?? ''}').trim();
      final owner = item['owner'];
      final pic = secureUrl('${item['pic'] ?? ''}');
      final stat = item['stat'];
      out.add((
        track: Track(
          id: '${bvid}_p1',
          bvid: bvid,
          cid: item['cid'] is int ? item['cid'] as int : 0,
          title: title,
          rawTitle: title,
          uploader: owner is Map ? '${owner['name'] ?? ''}'.trim() : '',
          coverUrl: pic,
          duration: item['duration'] is int ? item['duration'] as int : 0,
        ),
        views: stat is Map && stat['view'] is int ? stat['view'] as int : 0,
      ));
    }
    return out;
  }

  /// True when the response is B站's risk-control rejection: code -352 or
  /// 412, or — the quiet form — code 0 with a `v_voucher` to solve a captcha
  /// with and no results. Either should trigger the fallback API.
  @visibleForTesting
  static bool isRiskControlled(String? body) {
    if (body == null) return false;
    // The usual answer, settled without decoding a large body that the
    // caller decodes anyway.
    if (body.startsWith('{"code":0,') && !body.contains('v_voucher')) {
      return false;
    }
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final code = decoded['code'];
        if (code == -352 || code == 412 || code == -412) return true;
        final data = decoded['data'];
        return data is Map && data['v_voucher'] != null;
      }
    } catch (_) {
      // Not JSON at all — not a clean rejection, treat as a normal response.
    }
    return false;
  }
}

enum QrLoginState { waiting, scanned, expired, done, failed }

/// One answer while a QR login is pending.
@immutable
class QrLogin {
  final QrLoginState state;

  /// The session, once [state] is done.
  final String? cookies;

  const QrLogin(this.state, [this.cookies]);
}

class _DashAudioStream {
  final String url;
  final List<String> backups;
  final int? id;
  final int? bandwidth;
  const _DashAudioStream(
      {required this.url, required this.backups, this.id, this.bandwidth});
}

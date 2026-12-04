import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'bili_http.dart';

class WbiSigner {
  static final HttpClient _client = biliHttpClient();

  @visibleForTesting
  static Future<String?> Function()? navWith;

  @visibleForTesting
  static void resetForTest() {
    _cachedImgKey = '';
    _cachedSubKey = '';
    _cacheTime = null;
    _retryAfter = null;
    _pending = null;
    navWith = null;
  }

  static final RegExp _stripChars = RegExp(r"[!'()*]");
  static final RegExp _key = RegExp(r'^[a-fA-F0-9]{32}$');

  static const List<int> mixinKeyEncTab = [
    46,
    47,
    18,
    2,
    53,
    8,
    23,
    32,
    15,
    50,
    10,
    31,
    58,
    3,
    45,
    35,
    27,
    43,
    5,
    49,
    33,
    9,
    42,
    19,
    29,
    28,
    14,
    39,
    12,
    38,
    41,
    13,
    37,
    48,
    7,
    16,
    24,
    55,
    40,
    61,
    26,
    17,
    0,
    1,
    60,
    51,
    30,
    4,
    22,
    25,
    54,
    21,
    56,
    59,
    6,
    63,
    57,
    62,
    11,
    36,
    20,
    34,
    44,
    52
  ];

  static String _cachedImgKey = '';
  static String _cachedSubKey = '';
  static DateTime? _cacheTime;

  /// When the live keys could not be fetched, they are not asked for again
  /// before this: every signed request would otherwise wait out the same
  /// dead connection first.
  static DateTime? _retryAfter;
  static const Duration _retryEvery = Duration(minutes: 2);

  static const Map<String, String> _fallbackKeys = {
    'imgKey': '7057082772594611a917024e0f065363',
    'subKey': '0a6e0388df634f1ca668482436d4001c',
  };

  static String _getMixinKey(String orig) {
    return mixinKeyEncTab.map((n) => orig[n]).join().substring(0, 32);
  }

  static Future<Map<String, dynamic>> signParams(
      Map<String, dynamic> params) async {
    final keys = await _getWbiKeys();
    final mixinKey = _getMixinKey(keys['imgKey']! + keys['subKey']!);
    final currTime = (DateTime.now().millisecondsSinceEpoch / 1000).round();

    final newParams = Map<String, dynamic>.from(params);
    newParams['wts'] = currTime;

    // The characters the signature leaves out are left out of the request
    // too: Bilibili signs what it receives, so a keyword sent as "Hello!"
    // but signed as "Hello" is refused (quietly — see
    // [BilibiliSdk.isRiskControlled]).
    for (final k in newParams.keys.toList()) {
      newParams[k] = newParams[k].toString().replaceAll(_stripChars, '');
    }

    final sortedKeys = newParams.keys.toList()..sort();
    final queryParts = <String>[];

    for (final k in sortedKeys) {
      final val = newParams[k] as String;
      queryParts.add('${Uri.encodeComponent(k)}=${Uri.encodeComponent(val)}');
    }

    final queryStr = queryParts.join('&');
    final wbiSign = md5.convert(utf8.encode(queryStr + mixinKey)).toString();

    newParams['w_rid'] = wbiSign;
    return newParams;
  }

  /// Signed requests made together on a cold start (a recommendation pass)
  /// share one fetch of the keys.
  static Future<Map<String, String>> _getWbiKeys() =>
      _pending ??= _fetchWbiKeys().whenComplete(() => _pending = null);
  static Future<Map<String, String>>? _pending;

  static Future<Map<String, String>> _fetchWbiKeys() async {
    // A stamp in the future (the clock was set back) is no stamp at all.
    final age =
        _cacheTime == null ? null : DateTime.now().difference(_cacheTime!);
    if (age != null && !age.isNegative && age.inHours < 12) {
      if (_cachedImgKey.isNotEmpty && _cachedSubKey.isNotEmpty) {
        return {'imgKey': _cachedImgKey, 'subKey': _cachedSubKey};
      }
    }

    final retryAfter = _retryAfter;
    if (retryAfter != null &&
        DateTime.now().isBefore(retryAfter) &&
        retryAfter.difference(DateTime.now()) <= _retryEvery) {
      if (_cachedImgKey.isNotEmpty && _cachedSubKey.isNotEmpty) {
        return {'imgKey': _cachedImgKey, 'subKey': _cachedSubKey};
      }
      return _fallbackKeys;
    }

    try {
      final String? body;
      final override = navWith;
      if (override != null) {
        body = await override();
      } else {
        const timeout = Duration(seconds: 10);
        final req = await openHttpRequest(
            _client.getUrl(
                Uri.parse('https://api.bilibili.com/x/web-interface/nav')),
            timeout);
        req.headers.set('User-Agent', kBiliUserAgent);
        req.headers.set('Referer', 'https://www.bilibili.com/');
        final res = await closeHttpRequest(req, timeout);
        if (res.statusCode != HttpStatus.ok) {
          await discardHttpBody(res);
          throw Exception('WBI HTTP ${res.statusCode}');
        }
        body = await readHttpBody(res, timeout);
      }
      if (body != null) {
        final json = jsonDecode(body);
        final data = json is Map ? json['data'] : null;
        final wbiImg = data is Map ? data['wbi_img'] : null;
        if (wbiImg is Map) {
          final imgUrl = wbiImg['img_url'];
          final subUrl = wbiImg['sub_url'];
          if (imgUrl is String && subUrl is String) {
            final imgKey = imgUrl.split('/').last.split('.').first;
            final subKey = subUrl.split('/').last.split('.').first;
            // An answer without usable 32-char hex keys is no answer.
            if (_key.hasMatch(imgKey) && _key.hasMatch(subKey)) {
              _cachedImgKey = imgKey;
              _cachedSubKey = subKey;
              _cacheTime = DateTime.now();
              _retryAfter = null;
              return {'imgKey': _cachedImgKey, 'subKey': _cachedSubKey};
            }
          }
        }
      }
    } catch (e) {
      debugPrint('Failed to fetch WBI keys: $e');
    }

    // Fallback static keys if network unavailable. B站 rotates these, so a
    // stale pair signs requests that the API rejects — make that degraded
    // state visible instead of silently serving bad signatures.
    debugPrint('WbiSigner: live WBI keys unavailable, using static fallback. '
        'Signed requests may be rejected until the live keys can be fetched.');
    _retryAfter = DateTime.now().add(_retryEvery);
    // Keys fetched earlier, however old, are likelier to be accepted than
    // the built-in pair.
    if (_cachedImgKey.isNotEmpty && _cachedSubKey.isNotEmpty) {
      return {'imgKey': _cachedImgKey, 'subKey': _cachedSubKey};
    }
    return _fallbackKeys;
  }
}

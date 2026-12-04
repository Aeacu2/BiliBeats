import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'store_files.dart';
import 'prefs.dart';

/// The listener's Bilibili account, when they have logged in.
@immutable
class BiliAccount {
  /// The login cookies as one `Cookie` header value (SESSDATA, bili_jct,
  /// DedeUserID…).
  final String cookies;
  final int mid;
  final String name;
  final String face;

  const BiliAccount({
    required this.cookies,
    required this.mid,
    required this.name,
    this.face = '',
  });

  Map<String, dynamic> toMap() =>
      {'cookies': cookies, 'mid': mid, 'name': name, 'face': face};

  static BiliAccount? fromMap(Object? map) {
    if (map is! Map) return null;
    final cookies = map['cookies'], mid = map['mid'];
    if (cookies is! String || !hasSession(cookies) || mid is! int) return null;
    return BiliAccount(
      cookies: cookies,
      mid: mid,
      name: '${map['name'] ?? ''}',
      face: '${map['face'] ?? ''}',
    );
  }

  /// Whether [cookies] carry a login session.
  static bool hasSession(String cookies) =>
      cookieValue(cookies, 'SESSDATA')?.isNotEmpty ?? false;

  /// One cookie's value from a `Cookie` header, as it is written there.
  static String? cookieValue(String cookies, String name) {
    for (final part in cookies.split(';')) {
      final at = part.indexOf('=');
      if (at <= 0) continue;
      if (part.substring(0, at).trim() == name) {
        final value = part.substring(at + 1).trim();
        if (value.isNotEmpty) return value;
      }
    }
    return null;
  }

  /// The login cookies only, from everything a browser holds for the site.
  static String sessionCookies(String all) => [
        for (final name in const [
          'SESSDATA',
          'bili_jct',
          'DedeUserID',
          'DedeUserID__ckMd5',
          'sid',
        ])
          if (cookieValue(all, name) case final value? when value.isNotEmpty)
            '$name=$value',
      ].join('; ');
}

/// Where the account lives: `bilibeat_account.json`, in the app's private
/// documents, never anywhere else. The cookies are sent only to Bilibili,
/// and only for what needs an account — subtitles, favourites, history.
class BiliAccountStore {
  BiliAccountStore._();

  /// In a folder of its own, which iOS leaves out of iCloud and computer
  /// backups (AppDelegate; Android backs up no app data at all): a backup
  /// is no place for a login. The file is rewritten whole on every save,
  /// which would drop a mark set on the file itself.
  static const String _file = 'bilibeat_private/bilibeat_account.json';

  /// Where versions up to 0.3.0 kept it.
  static const String _oldFile = 'bilibeat_account.json';

  static final ValueNotifier<BiliAccount?> current = ValueNotifier(null);
  static final ValueNotifier<int> changes = ValueNotifier(0);
  static bool expired = false;
  static Future<void>? _loading;
  static int _revision = 0;
  static int get revision => _revision;
  static Future<void>? _queue;

  // Apply the identity check, disk write and notification in request order.
  // In particular, a response from the old account can arrive while a new
  // sign-in is still saving its credentials.
  static Future<void> _serialize(Future<void> Function() operation) async {
    final prev = _queue;
    final completer = Completer<void>();
    _queue = completer.future;
    try {
      if (prev != null) {
        try {
          await prev;
        } catch (_) {}
      }
      await operation();
    } finally {
      if (identical(_queue, completer.future)) _queue = null;
      completer.complete();
    }
  }

  static void notifyChanged() => changes.value++;

  static Future<bool> historyEnabled() async {
    final account = current.value;
    if (account == null) return false;
    return await Prefs.get('biliHistoryRecommendations:${account.mid}') == true;
  }

  static Future<void> setHistoryEnabled(BiliAccount account, bool value) async {
    if (!identical(current.value, account)) return;
    await Prefs.set('biliHistoryRecommendations:${account.mid}', value);
    notifyChanged();
  }

  static Future<void> ensureLoaded() => _loading ??= _load();

  static Future<void> _load() async {
    try {
      await StoreFiles.documents();
    } catch (e) {
      debugPrint('Account not loaded: $e');
      _loading = null;
      return;
    }
    var target = _file;
    try {
      var text = await StoreFiles.readText(_file);
      if (text == null) {
        text = await StoreFiles.readText(_oldFile);
        if (text == null) return;
        target = _oldFile;
      }
      final payload = StoreFiles.unwrap(jsonDecode(text));
      if (target == _oldFile) await _moveOldFile(text);
      expired = payload is Map && payload['expired'] == true;
      current.value = BiliAccount.fromMap(payload);
      _revision++;
      notifyChanged();
    } on FormatException catch (e) {
      debugPrint('Account not loaded: $e');
      await StoreFiles.setAside(target);
    } on TypeError catch (e) {
      debugPrint('Account not loaded: $e');
      await StoreFiles.setAside(target);
    } catch (e) {
      debugPrint('Account not loaded: $e');
      await StoreFiles.setAside(target);
    }
  }

  /// Moves the file of an older version where backups do not reach. Left
  /// where it was if it cannot be written anew: losing the login would be
  /// worse.
  static Future<void> _moveOldFile(String text) async {
    try {
      final Object? decoded = StoreFiles.unwrap(jsonDecode(text));
      if (decoded == null) return;
      await StoreFiles.write(_file, decoded);
      await StoreFiles.delete(_oldFile);
    } catch (e) {
      debugPrint('Account file not moved: $e');
    }
  }

  /// The session's cookies, or null when nobody is logged in.
  static Future<String?> cookies() async {
    await ensureLoaded();
    return current.value?.cookies;
  }

  static Future<void> save(BiliAccount account) => _serialize(() async {
        await ensureLoaded();
        await StoreFiles.write(_file, account.toMap());
        _revision++;
        expired = false;
        current.value = account;
        notifyChanged();
      });

  static Future<void> logOut() => _serialize(() async {
        await ensureLoaded();
        await StoreFiles.write(_file, const <String, dynamic>{});
        _revision++;
        expired = false;
        current.value = null;
        notifyChanged();
      });

  /// An old request must never expire a newer login.
  static Future<void> expire(BiliAccount account, {int? ifRevision}) {
    final targetRevision = ifRevision ?? _revision;
    return _serialize(() async {
      await ensureLoaded();
      if (_revision != targetRevision || !identical(current.value, account)) {
        return;
      }
      _revision++;
      expired = true;
      current.value = null;
      notifyChanged();
      await StoreFiles.write(_file, const {'expired': true});
    });
  }
}

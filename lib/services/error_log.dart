import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Errors nothing caught, kept on the device for a bug report.
///
/// A release build prints nothing (see main.dart), so without this an
/// uncaught error in a sideloaded build left no trace at all. The log is in
/// the app's private storage and leaves it only when the listener copies it
/// (设置 → 复制错误日志).
class ErrorLog {
  ErrorLog._();

  static const String _file = 'bilibeat_errors.log';

  /// Past this the older half is dropped.
  static const int _maxBytes = 256 << 10;

  /// Whether anything has been logged, this launch or before.
  static final ValueNotifier<bool> hasEntries = ValueNotifier(false);

  static Future<void>? _writes;
  static String? _path;
  static bool _installed = false;

  static final RegExp _urlQuery = RegExp(
    r'''(https?://[^\s\)\]\>"'?]+)\?[^\s\)\]\>"'#]+''',
    caseSensitive: false,
  );
  static final RegExp _secretParam = RegExp(
    r'''\b(SESSDATA|bili_jct|DedeUserID(?:__ckMd5)?|access_key|refresh_token|token|auth_key)\s*=\s*[^;\s,\)\]\>"']+''',
    caseSensitive: false,
  );
  static final RegExp _authHeader = RegExp(
    r'\b(cookie|authorization|set-cookie)\s*:\s*[^\r\n]+',
    caseSensitive: false,
  );
  static final RegExp _unixUserDir = RegExp(
    r'''(/(?:Users|home)/)[^/\s'"\)\]:]+''',
  );
  static final RegExp _winUserDir = RegExp(
    r'''([A-Za-z]:\\Users\\)[^\\\s'"\)\]:]+''',
    caseSensitive: false,
  );

  static String _scrub(String text, {String? docsDir}) {
    var out = text;
    if (docsDir != null && docsDir.isNotEmpty) {
      out = out.replaceAll(docsDir, '<docs>');
    }
    out = out.replaceAllMapped(_unixUserDir, (m) => '${m[1]}<user>');
    out = out.replaceAllMapped(_winUserDir, (m) => '${m[1]}<user>');
    out = out.replaceAllMapped(_urlQuery, (m) => '${m[1]}?<redacted>');
    out = out.replaceAllMapped(_secretParam, (m) => '${m[1]}=<redacted>');
    out = out.replaceAllMapped(_authHeader, (m) => '${m[1]}: <redacted>');
    return out;
  }

  /// Routes uncaught errors here, and says whether a log is already there.
  static void install() {
    if (_installed) return;
    _installed = true;
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      previous?.call(details);
      record(details.exception, details.stack,
          context: details.context?.toDescription());
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      record(error, stack);
      // Logged: not a reason to end the app.
      return true;
    };
    unawaited(_append(null));
  }

  /// Notes [error]; never throws.
  static void record(Object error, StackTrace? stack, {String? context}) {
    debugPrint('Uncaught: $error\n$stack');
    final at = DateTime.now().toIso8601String();
    final frames = (stack?.toString() ?? '').split('\n').take(12).join('\n');
    unawaited(_append('[$at] ${context == null ? '' : '$context: '}$error\n'
        '$frames\n\n'));
  }

  /// The whole log, oldest first; empty when there is none.
  static Future<String> read() async {
    while (_writes != null) {
      await _writes;
    }
    try {
      final file = File(await _pathOf());
      return await file.exists() ? await file.readAsString() : '';
    } catch (_) {
      return '';
    }
  }

  static Future<void> clear() => _serialize(() async {
        try {
          final file = File(await _pathOf());
          if (await file.exists()) await file.delete();
          hasEntries.value = await file.exists() && await file.length() > 0;
        } catch (_) {}
      });

  /// Copies the current log, then removes only the copied entries. Errors
  /// recorded during [copy] wait in the write queue and are appended after it.
  static Future<void> copyAndClear(Future<void> Function(String) copy) =>
      _serialize(() async {
        final file = File(await _pathOf());
        if (!await file.exists()) return;
        await copy(await file.readAsString());
        await file.delete();
        hasEntries.value = false;
      });

  static Future<String> _pathOf() async =>
      _path ??= '${(await getApplicationDocumentsDirectory()).path}/$_file';

  static Future<void> _serialize(Future<void> Function() action) async {
    final prev = _writes;
    final completer = Completer<void>();
    _writes = completer.future;
    try {
      if (prev != null) await prev;
      await action();
    } finally {
      if (identical(_writes, completer.future)) _writes = null;
      completer.complete();
    }
  }

  /// One write at a time, in order. [entry] null only checks for a log.
  static Future<void> _append(String? entry) => _serialize(() async {
        try {
          final path = await _pathOf();
          final file = File(path);
          if (entry != null) {
            final scrubbed = _scrub(entry, docsDir: file.parent.path);
            await file.writeAsString(scrubbed,
                mode: FileMode.append, flush: true);
          }
          if (!await file.exists()) {
            hasEntries.value = false;
            return;
          }
          var length = await file.length();
          if (length > _maxBytes) {
            // From the first whole entry past the middle, or a bounded tail if
            // a single giant entry spans past it.
            final text = await file.readAsString();
            final cut = text.indexOf('\n[', text.length ~/ 2);
            final String trimmed;
            if (cut >= 0) {
              trimmed = text.substring(cut + 1);
            } else {
              const maxChars = _maxBytes ~/ 3;
              if (text.length <= maxChars) {
                trimmed = text;
              } else {
                var start = text.length - maxChars;
                if (text.codeUnitAt(start) >= 0xDC00 &&
                    text.codeUnitAt(start) <= 0xDFFF) {
                  start++;
                }
                trimmed = text.substring(start);
              }
            }
            await file.writeAsString(trimmed, flush: true);
            length = await file.length();
          }
          hasEntries.value = length > 0;
        } catch (_) {
          // A log that cannot be written is no reason for another error.
        }
      });
}

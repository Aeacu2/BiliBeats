import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'store_files.dart';

/// Where a song really starts and ends inside its video: the talk before
/// it and the 求三连 after it left out.
@immutable
class Trim {
  final Duration start;

  /// Null: to the end of the file.
  final Duration? end;

  const Trim({this.start = Duration.zero, this.end});

  bool get isEmpty => start <= Duration.zero && end == null;

  Map<String, dynamic> toMap() => {
        's': start.inMilliseconds,
        if (end != null) 'e': end!.inMilliseconds,
      };

  static Trim? fromMap(Object? map) {
    if (map is! Map) return null;
    final s = map['s'];
    final e = map['e'];
    if (s is! int) return null;
    if (e != null && e is! int) return null;
    if (s < 0) return null;
    final endMs = e is int ? e : null;
    if (endMs != null && endMs <= s) return null;
    final trim = Trim(
      start: Duration(milliseconds: s),
      end: endMs == null ? null : Duration(milliseconds: endMs),
    );
    return trim.isEmpty ? null : trim;
  }

  @override
  bool operator ==(Object other) =>
      other is Trim && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);
}

/// Every song's [Trim], by track id, in `bilibeat_trims.json`.
///
/// Read synchronously by the player ([of]); load it once at startup.
class TrimStore {
  TrimStore._();

  static const String _file = 'bilibeat_trims.json';

  static final Map<String, Trim> _trims = {};
  static final Set<String> _clearedBeforeLoad = {};
  static final Set<String> _clearedOnDisk = {};
  static Future<void>? _loading;
  static Future<void>? _writeChain;

  /// The file has been read (or found absent); until then a save could
  /// drop the trims in it.
  static bool _loaded = false;

  /// Bumped on every change, for anything showing a trim.
  static final ValueNotifier<int> changes = ValueNotifier(0);

  static Future<void> ensureLoaded() => _loading ??= _load();

  static Future<T> _serialized<T>(Future<T> Function() action) async {
    final previous = _writeChain;
    final completer = Completer<void>();
    _writeChain = completer.future;
    try {
      if (previous != null) await previous;
      return await action();
    } finally {
      if (identical(_writeChain, completer.future)) _writeChain = null;
      completer.complete();
    }
  }

  static Future<void> _load() async {
    final String? text;
    try {
      text = await StoreFiles.readText(_file);
    } catch (e) {
      // No documents directory (yet): nothing to read, nothing to set aside.
      debugPrint('TrimStore load skipped: $e');
      _loading = null;
      return;
    }
    _loaded = true;
    if (text == null) {
      _clearedBeforeLoad.clear();
      return;
    }
    try {
      final payload = StoreFiles.unwrap(jsonDecode(text));
      if (payload is! Map) {
        _clearedBeforeLoad.clear();
        return;
      }
      final loaded = {
        for (final e in payload.entries)
          if (Trim.fromMap(e.value) case final trim?) '${e.key}': trim,
      };
      for (final id in _clearedBeforeLoad) {
        if (loaded.containsKey(id)) _clearedOnDisk.add(id);
      }
      // Anything set or cleared while loading is newer than the file.
      final merged = {...loaded, ..._trims}
        ..removeWhere((id, _) => _clearedBeforeLoad.contains(id));
      _trims
        ..clear()
        ..addAll(merged);
      _clearedBeforeLoad.clear();
      if (_trims.isNotEmpty) changes.value++;
    } catch (e) {
      debugPrint('TrimStore load skipped: $e');
      _clearedBeforeLoad.clear();
      await StoreFiles.setAside(_file);
    }
  }

  static Trim? of(String trackId) => _trims[trackId];

  /// Sets (or, with null or an empty trim, clears) [trackId]'s trim.
  static Future<void> set(String trackId, Trim? trim) {
    final clearing = trim == null || trim.isEmpty;
    if (!_loaded && clearing) _clearedBeforeLoad.add(trackId);
    return _serialized(() async {
      await ensureLoaded();
      if (!_loaded) throw StateError('trims not loaded');
      final wasClearedOnDisk = _clearedOnDisk.remove(trackId);
      final previous = _trims[trackId];
      if (clearing) {
        if (previous == null && !wasClearedOnDisk) return;
      } else {
        if (previous == trim) return;
      }
      final next = Map<String, Trim>.of(_trims);
      if (clearing) {
        next.remove(trackId);
      } else {
        next[trackId] = trim;
      }
      try {
        await StoreFiles.write(
            _file, {for (final e in next.entries) e.key: e.value.toMap()});
      } catch (_) {
        if (wasClearedOnDisk) _clearedOnDisk.add(trackId);
        rethrow;
      }
      if (clearing) {
        _trims.remove(trackId);
      } else {
        _trims[trackId] = trim;
      }
      changes.value++;
    });
  }

  @visibleForTesting
  static void reset() {
    _trims.clear();
    _clearedBeforeLoad.clear();
    _clearedOnDisk.clear();
    _loading = null;
    _loaded = false;
    _writeChain = null;
  }
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/track.dart';
import 'audio_download_service.dart';
import 'database_service.dart';
import 'document_picker.dart';
import 'track_credit.dart';

/// The downloaded songs as files, in the system Files app (Android: a
/// read-only "BiliBeats" location served by `AudioFilesProvider`; macOS:
/// Finder; Windows: Explorer; Linux: file manager).
class AudioFolder {
  AudioFolder._();

  static const MethodChannel _channel = MethodChannel('bilibeats/files');

  static bool get supported =>
      !kIsWeb &&
      (Platform.isAndroid ||
          Platform.isMacOS ||
          Platform.isWindows ||
          Platform.isLinux);

  static bool get canSaveSongs =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  static bool _savingSong = false;

  // Lives as long as the app.
  // ignore: cancel_subscriptions
  static StreamSubscription<void>? _following;
  static Timer? _pending;

  /// Returns the absolute path where audio files are stored.
  static Future<String> get path => AudioDownloadService.audioFolder();

  /// Saves a copy of the offline file to a destination chosen by the listener.
  /// False means the picker was dismissed or could no longer be presented.
  static Future<bool> saveSong(
    Track track, {
    required bool Function() canPresent,
  }) async {
    if (!canSaveSongs || _savingSong) return false;
    _savingSong = true;
    try {
      if (!await AudioDownloadService.isDownloadedById(track.id)) {
        throw FileSystemException('Offline audio unavailable', track.id);
      }
      final path = await AudioDownloadService.audioPathForId(track.id);
      final file = File(path);
      // Local imports and restored files can have a different container from
      // the .m4a suffix used in the offline library.
      final (extension, mimeType) =
          track.isLocal ? await _audioType(file) : ('m4a', 'audio/mp4');
      final artist = track.isNamed ? TrackCredit.artistOf(track) : '';
      final stem =
          [track.title.trim(), if (artist.isNotEmpty) artist].join(' - ');
      final clean = stem.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
      // A UTF-8 name with up to 60 characters fits within 255 bytes.
      final base = String.fromCharCodes(clean.runes.take(60))
          .replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
      final name = '${base.isEmpty ? track.id : base}.$extension';
      if (!canPresent()) return false;
      if (Platform.isAndroid) {
        return await DocumentPicker.save(path, name: name, mimeType: mimeType);
      }

      // The iOS picker uses the source URL's basename as its suggested name.
      final root = await getTemporaryDirectory();
      final scratch = await root.createTemp('song_export_');
      try {
        final copy = await file.copy('${scratch.path}/$name');
        if (!canPresent()) return false;
        return await DocumentPicker.save(copy.path);
      } finally {
        try {
          await scratch.delete(recursive: true);
        } on FileSystemException catch (_) {}
      }
    } finally {
      _savingSong = false;
    }
  }

  static Future<(String, String)> _audioType(File file) async {
    final input = await file.open();
    late final Uint8List head;
    try {
      head = await input.read(12);
    } finally {
      await input.close();
    }
    bool at(int offset, String signature) =>
        head.length >= offset + signature.length &&
        String.fromCharCodes(head, offset, offset + signature.length) ==
            signature;

    if (at(4, 'ftyp')) return ('m4a', 'audio/mp4');
    if (at(0, 'fLaC')) return ('flac', 'audio/flac');
    if (at(0, 'OggS')) return ('ogg', 'audio/ogg');
    if (at(0, 'RIFF') && at(8, 'WAVE')) return ('wav', 'audio/wav');
    if (at(0, 'FORM') && (at(8, 'AIFF') || at(8, 'AIFC'))) {
      return ('aiff', 'audio/aiff');
    }
    if (at(0, '#!AMR-WB\n')) return ('awb', 'audio/amr-wb');
    if (at(0, '#!AMR\n')) return ('amr', 'audio/amr');
    if (head.length >= 2 && head[0] == 0xff) {
      if (head[1] & 0xf6 == 0xf0) return ('aac', 'audio/aac');
      if (head[1] & 0xe0 == 0xe0) return ('mp3', 'audio/mpeg');
    }
    if (at(0, 'ID3')) return ('mp3', 'audio/mpeg');
    return ('m4a', 'audio/mp4');
  }

  /// Keeps a Files app that shows the folder up to date: it lists it again
  /// after the library changes (a download, a deletion, a new name), at
  /// most once a second.
  static void followLibrary() {
    if (!supported || _following != null) return;
    if (!Platform.isAndroid) return;
    _following = DatabaseService.libraryUpdateStream.listen((_) {
      _pending?.cancel();
      _pending = Timer(const Duration(seconds: 1), () {
        unawaited(_channel.invokeMethod<void>('notifyAudioFiles').catchError(
            (Object e) => debugPrint('Audio folder notify failed: $e')));
      });
    });
  }

  /// Opens one song's file ([trackId]) in an app the listener picks (or
  /// reveals it in Finder / Explorer on desktop); false when the file is not
  /// there or no app would open it.
  static Future<bool> openSong(String trackId) async {
    if (!supported || !AudioDownloadService.isSafeKey(trackId)) return false;
    try {
      if (Platform.isAndroid) {
        return await _channel
                .invokeMethod<bool>('openAudioFile', {'id': trackId}) ??
            false;
      }

      final path = await AudioDownloadService.audioPathForId(trackId);
      final file = File(path);
      if (await file.exists()) {
        if (Platform.isMacOS) {
          return await _channel.invokeMethod<bool>(
                'openAudioFile',
                {'id': trackId, 'path': path},
              ) ??
              false;
        } else if (Platform.isWindows) {
          final res = await Process.run('explorer.exe', ['/select,', path]);
          return res.exitCode == 0 || res.exitCode == 1;
        } else if (Platform.isLinux) {
          final res = await Process.run('xdg-open', [file.parent.path]);
          return res.exitCode == 0;
        }
      }
      return await open();
    } catch (e) {
      debugPrint('Open audio file failed: $e');
      return false;
    }
  }

  /// Opens the folder; false when no app would show it.
  static Future<bool> open() async {
    if (!supported) return false;
    try {
      if (Platform.isAndroid) {
        return await _channel.invokeMethod<bool>('openAudioFolder') ?? false;
      }

      final folder = await AudioDownloadService.audioFolder();
      final dir = Directory(folder);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }

      if (Platform.isMacOS) {
        return await _channel.invokeMethod<bool>(
              'openAudioFolder',
              {'path': folder},
            ) ??
            false;
      } else if (Platform.isWindows) {
        final res = await Process.run('explorer.exe', [folder]);
        return res.exitCode == 0 || res.exitCode == 1;
      } else if (Platform.isLinux) {
        final res = await Process.run('xdg-open', [folder]);
        return res.exitCode == 0;
      }
      return false;
    } catch (e) {
      debugPrint('Open audio folder failed: $e');
      return false;
    }
  }
}

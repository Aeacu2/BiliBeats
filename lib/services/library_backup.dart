import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:path_provider/path_provider.dart';

import '../models/lyrics.dart';
import '../models/playlist.dart';
import '../models/track.dart';
import 'audio_download_service.dart';
import 'database_service.dart';
import 'lyrics_store.dart';
import 'store_files.dart';

typedef BackupContents = ({int songs, int playlists, int audio, int lyrics});

/// Portable library archives contain the library, verified offline audio,
/// picked artwork and pinned lyrics. Credentials and caches stay on-device.
class LibraryBackup {
  LibraryBackup._();

  static const _files = MethodChannel('bilibeats/backup');
  static final _localId = RegExp(r'^local_[0-9a-f]{20}$');
  static final _biliId = RegExp(r'^BV[A-Za-z0-9]+$');
  static final _part = RegExp(r'^[1-9][0-9]*$');
  static bool _restoring = false;

  static bool get supported =>
      Platform.isAndroid || Platform.isIOS || Platform.isMacOS;

  static bool _validTrack(Track track) {
    if (!AudioDownloadService.isSafeKey(track.id)) return false;
    if (track.isLocal) return track.bvid.isEmpty && _localId.hasMatch(track.id);
    if (!_biliId.hasMatch(track.bvid)) return false;
    final prefix = '${track.bvid}_p';
    return track.id == track.bvid ||
        (track.id.startsWith(prefix) &&
            _part.hasMatch(track.id.substring(prefix.length)));
  }

  static String _remoteCover(String value) {
    final uri = Uri.tryParse(value);
    return uri != null &&
            uri.scheme == 'https' &&
            uri.host.isNotEmpty &&
            uri.userInfo.isEmpty
        ? value
        : '';
  }

  static Future<T> _inScratch<T>(Future<T> Function(Directory) action) async {
    final root = await getTemporaryDirectory();
    final scratch = await root.createTemp('library_backup_');
    try {
      return await action(scratch);
    } finally {
      try {
        await scratch.delete(recursive: true);
      } on FileSystemException catch (_) {}
    }
  }

  /// Presents a system destination picker after the file is complete.
  static Future<bool> saveFile({required bool Function() canPresent}) =>
      _inScratch((scratch) async {
        final date = DateTime.now().toIso8601String().substring(0, 10);
        final file = File('${scratch.path}/BiliBeats-$date.bilibeats');
        await write(file);
        if (!canPresent()) return false;
        return await _files.invokeMethod<bool>('save', {'path': file.path}) ==
            true;
      });

  /// Validates the entire selected archive before asking to merge its data.
  static Future<bool> openFile(Future<bool> Function(BackupContents) confirm) =>
      _inScratch((scratch) async {
        final file = File('${scratch.path}/incoming.bilibeats');
        if (await _files.invokeMethod<bool>('open', {'path': file.path}) !=
            true) {
          return false;
        }
        return restore(file, scratch, confirm: confirm);
      });

  static Future<void> write(File destination) async {
    final downloaded = await DatabaseService.getDownloadedTracks();
    final playlists = await DatabaseService.getPlaylists();
    final pinned = await LyricsStore.pinnedSnapshot();
    final docs = await StoreFiles.documents();
    final sizes = await AudioDownloadService.storageBreakdown();
    final audioDir = await AudioDownloadService.audioFolder();
    final tracks = <String, Track>{};
    for (final track
        in downloaded.followedBy(playlists.expand((p) => p.tracks))) {
      if (!_validTrack(track)) {
        throw const FormatException('Library has an unsupported track id');
      }
      tracks.putIfAbsent(track.id, () => track);
    }

    final assets = <({String path, int length})>[];
    int asset(String path, int length) {
      assets.add((path: path, length: length));
      return assets.length - 1;
    }

    Future<int?> cover(String? path) async {
      if (path == null || !path.startsWith('$docs/bilibeat_covers/')) {
        return null;
      }
      // Only cover files owned by this library can be copied into the backup.
      final name = path.substring('$docs/bilibeat_covers/'.length);
      if (!RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(name) ||
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.file) {
        return null;
      }
      final length = await File(path).length();
      if (length <= 0 || length > _BackupFile.maxCoverBytes) return null;
      return asset(path, length);
    }

    final downloadedIds = {for (final t in downloaded) t.id};
    final trackData = <Map<String, Object?>>[];
    for (final track in tracks.values) {
      final audioBytes =
          downloadedIds.contains(track.id) ? sizes[track.id] : null;
      if (track.isLocal &&
          downloadedIds.contains(track.id) &&
          audioBytes == null) {
        throw FileSystemException('Local audio unavailable', track.id);
      }
      final coverIndex = await cover(track.coverUrl);
      final data = track.toMap()..['coverUrl'] = _remoteCover(track.coverUrl);
      trackData.add({
        'track': data,
        if (coverIndex != null) 'cover': coverIndex,
        if (audioBytes != null)
          'audio': asset(
              AudioDownloadService.audioPathIn(audioDir, track.id), audioBytes),
      });
    }
    final playlistData = <Map<String, Object?>>[];
    for (final playlist in playlists) {
      final coverIndex = await cover(playlist.coverUrl);
      playlistData.add({
        'id': playlist.id,
        'name': playlist.name,
        'tracks': [for (final track in playlist.tracks) track.id],
        if (coverIndex != null) 'cover': coverIndex,
      });
    }

    final path = destination.path;
    final manifest = {
      'tracks': trackData,
      'playlists': playlistData,
      'lengths': [for (final entry in assets) entry.length],
    };
    await Isolate.run(() => _BackupFile.write(
        path,
        {
          ...manifest,
          'lyrics': {
            for (final entry in pinned.entries)
              if (AudioDownloadService.isSafeKey(entry.key))
                entry.key: entry.value.toMap(),
          },
        },
        assets));
  }

  /// Installs only validated files. An interrupted merge can be run again.
  static Future<bool> restore(File file, Directory scratch,
      {required Future<bool> Function(BackupContents) confirm}) async {
    if (_restoring) throw StateError('A library restore is already active');
    _restoring = true;
    final path = file.path;
    Directory? staging;
    try {
      staging = await scratch.createTemp('restore_');
      final stage = staging.path;
      final archive = await Isolate.run(() => _BackupFile.read(path, stage));
      if (!await confirm(archive.contents)) return false;
      final docs = await StoreFiles.documents();
      final coverDir =
          await Directory('$docs/bilibeat_covers').create(recursive: true);
      Future<String?> installCover(int? index) async {
        if (index == null) return null;
        final target =
            File('${coverDir.path}/backup_${archive.checksum}_$index.img');
        if (!await target.exists()) {
          final temp = await File('$stage/$index').copy('${target.path}.tmp');
          try {
            await temp.rename(target.path);
          } finally {
            await StoreFiles.deleteQuietly(temp);
          }
        }
        return target.path;
      }

      final existing = await DatabaseService.knownTracksSnapshot();
      final restored = <String, Track>{};
      final downloads = <Track>[];
      for (final entry in archive.tracks) {
        final known = existing[entry.track.id];
        final canRestoreCover = known == null ||
            known.coverUrl.isEmpty ||
            (!known.coverEdited && entry.track.coverEdited);
        final cover = canRestoreCover ? await installCover(entry.cover) : null;
        var track = known ?? entry.track;
        if (cover != null) {
          track = known == null
              ? track.copyWith(coverUrl: cover)
              : await DatabaseService.restoreTrackCover(track, cover,
                  edited: entry.track.coverEdited);
        }
        if (entry.audio case final index?) {
          await AudioDownloadService.restoreArchivedAudio(
              track, File('$stage/$index'));
          downloads.add(track);
        }
        restored[track.id] = track;
      }
      await DatabaseService.saveDownloadedTracks(downloads.reversed.toList(),
          restoring: true);
      final playlists = <Playlist>[];
      for (final entry in archive.playlists) {
        playlists.add(Playlist(
          id: entry.id,
          name: entry.name,
          coverUrl: await installCover(entry.cover),
          tracks: [for (final id in entry.tracks) restored[id]!],
        ));
      }
      await DatabaseService.restorePlaylists(playlists);
      await LyricsStore.restorePinned(archive.lyrics);
      return true;
    } finally {
      try {
        await staging?.delete(recursive: true);
      } on FileSystemException catch (_) {}
      _restoring = false;
    }
  }
}

typedef _BackupTrack = ({Track track, int? audio, int? cover});
typedef _BackupPlaylist = ({
  String id,
  String name,
  int? cover,
  List<String> tracks
});

class _BackupArchive {
  final String checksum;
  final List<_BackupTrack> tracks;
  final List<_BackupPlaylist> playlists;
  final Map<String, Lyrics> lyrics;

  const _BackupArchive(this.checksum, this.tracks, this.playlists, this.lyrics);

  BackupContents get contents => (
        songs: tracks.length,
        playlists: playlists.where((p) => p.id != Playlist.favoritesId).length,
        audio: tracks.where((t) => t.audio != null).length,
        lyrics: lyrics.length,
      );
}

/// Magic and manifest length, followed by JSON, fixed-length attachments
/// and a SHA-256 digest of everything preceding it. Attachment paths are
/// allocated by the reader. The archive never supplies a destination path.
class _BackupFile {
  static final _magic = ascii.encode('BBACKUP1');
  static const _headerSize = 12;
  static const _maxManifestBytes = 32 << 20;
  static const maxCoverBytes = 32 << 20;
  static const _digestSize = 32;
  static const _chunkSize = 64 << 10;

  static void write(String path, Map<String, Object?> manifest,
      List<({String path, int length})> assets) {
    final body = utf8.encode(jsonEncode(manifest));
    if (body.length > _maxManifestBytes) {
      throw const FormatException('Backup manifest too large');
    }
    final header = Uint8List(_headerSize)..setRange(0, _magic.length, _magic);
    ByteData.sublistView(header).setUint32(_magic.length, body.length);
    final file = File(path).openSync(mode: FileMode.writeOnly);
    final digest = _BackupDigest();
    final hash = sha256.startChunkedConversion(digest);
    void put(List<int> bytes) {
      file.writeFromSync(bytes);
      hash.add(bytes);
    }

    try {
      put(header);
      put(body);
      for (final entry in assets) {
        final input = File(entry.path).openSync();
        try {
          if (input.lengthSync() != entry.length) {
            throw const FormatException('Library changed while backing up');
          }
          _copy(input, entry.length, put);
        } finally {
          input.closeSync();
        }
      }
      hash.close();
      file.writeFromSync(digest.value.bytes);
      file.flushSync();
    } finally {
      file.closeSync();
    }
  }

  static _BackupArchive read(String path, String stage) {
    final file = File(path).openSync();
    final digest = _BackupDigest();
    final hash = sha256.startChunkedConversion(digest);
    Uint8List take(int length) {
      final bytes = file.readSync(length);
      if (bytes.length != length) {
        throw const FormatException('Truncated backup');
      }
      hash.add(bytes);
      return bytes;
    }

    try {
      final header = take(_headerSize);
      if (ascii.decode(header.take(_magic.length).toList(),
              allowInvalid: true) !=
          'BBACKUP1') {
        throw const FormatException('Unknown BiliBeats backup format');
      }
      final size = ByteData.sublistView(header).getUint32(_magic.length);
      if (size == 0 || size > _maxManifestBytes) {
        throw const FormatException('Invalid backup manifest size');
      }
      final data = jsonDecode(utf8.decode(take(size))) as Map<String, dynamic>;
      final lengths = (data['lengths'] as List).cast<int>();
      final remaining = file.lengthSync() - file.positionSync() - _digestSize;
      var bytes = remaining;
      for (final length in lengths) {
        if (length <= 0 || length > bytes) {
          throw const FormatException('Invalid backup attachment size');
        }
        bytes -= length;
      }
      if (bytes != 0) throw const FormatException('Unexpected backup length');

      final used = <int>{};
      int? indexOf(Object? value, {bool cover = false}) {
        if (value == null) return null;
        if (value is! int ||
            value < 0 ||
            value >= lengths.length ||
            (cover && lengths[value] > maxCoverBytes) ||
            !used.add(value)) {
          throw const FormatException('Invalid backup attachment');
        }
        return value;
      }

      final tracks = <_BackupTrack>[];
      final ids = <String>{};
      final localIds = <int, String>{};
      for (final row in data['tracks'] as List) {
        final map = row['track'] as Map<String, dynamic>;
        final cover = indexOf(row['cover'], cover: true);
        final edited = map['coverEdited'] == true;
        map['coverUrl'] =
            LibraryBackup._remoteCover(map['coverUrl'] as String? ?? '');
        var track = Track.fromMap(map);
        if (cover != null) track = track.copyWith(coverEdited: edited);
        if (!LibraryBackup._validTrack(track) || !ids.add(track.id)) {
          throw const FormatException('Invalid backup track');
        }
        final audio = indexOf(row['audio']);
        if (audio != null && track.isLocal) localIds[audio] = track.id;
        tracks.add((track: track, audio: audio, cover: cover));
      }
      final playlists = <_BackupPlaylist>[];
      final playlistIds = <String>{};
      for (final row in data['playlists'] as List) {
        final id = row['id'] as String;
        final name = row['name'] as String;
        final members = (row['tracks'] as List).cast<String>().toSet();
        if (id.isEmpty || !playlistIds.add(id) || !ids.containsAll(members)) {
          throw const FormatException('Invalid backup playlist');
        }
        playlists.add((
          id: id,
          name: name,
          cover: indexOf(row['cover'], cover: true),
          tracks: members.toList()
        ));
      }
      final lyrics = <String, Lyrics>{};
      for (final entry in (data['lyrics'] as Map<String, dynamic>).entries) {
        if (!AudioDownloadService.isSafeKey(entry.key)) {
          throw const FormatException('Invalid backup lyric id');
        }
        final lyric = Lyrics.fromMap(entry.value as Map<String, dynamic>);
        if (!lyric.pinned) throw const FormatException('Invalid backup lyric');
        lyrics[entry.key] = lyric;
      }
      if (used.length != lengths.length) {
        throw const FormatException('Unused attachment');
      }

      for (final (i, length) in lengths.indexed) {
        final localId = localIds[i];
        final localDigest = _BackupDigest();
        final localHash =
            localId == null ? null : sha1.startChunkedConversion(localDigest);
        final output = File('$stage/$i').openSync(mode: FileMode.writeOnly);
        try {
          _copy(file, length, (bytes) {
            output.writeFromSync(bytes);
            hash.add(bytes);
            localHash?.add(bytes);
          });
          output.flushSync();
        } finally {
          output.closeSync();
        }
        if (localHash != null) {
          localHash.close();
          if ('local_${localDigest.value.toString().substring(0, 20)}' !=
              localId) {
            throw const FormatException('Local audio identity did not match');
          }
        }
      }
      hash.close();
      final stored = file.readSync(_digestSize);
      final actual = digest.value.bytes;
      if (stored.length != actual.length ||
          !Iterable<int>.generate(actual.length)
              .every((i) => actual[i] == stored[i])) {
        throw const FormatException('Backup checksum did not match');
      }
      return _BackupArchive(digest.value.toString(), tracks, playlists, lyrics);
    } finally {
      file.closeSync();
    }
  }

  static void _copy(
      RandomAccessFile input, int count, void Function(List<int>) put) {
    var remaining = count;
    while (remaining > 0) {
      final bytes =
          input.readSync(remaining < _chunkSize ? remaining : _chunkSize);
      if (bytes.isEmpty) throw const FormatException('Truncated attachment');
      put(bytes);
      remaining -= bytes.length;
    }
  }
}

class _BackupDigest implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

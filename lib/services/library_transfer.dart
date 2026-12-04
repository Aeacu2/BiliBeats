import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../models/playlist.dart';
import '../models/track.dart';
import 'database_service.dart';
import 'import_download_queue.dart';

/// A library as it travels between two devices.
@immutable
class LibrarySnapshot {
  /// Every song, the downloaded ones first, each once.
  final List<Track> tracks;

  /// Name, whether it is 收藏, and its songs in order.
  final List<({String name, bool favorites, List<Track> tracks})> playlists;

  const LibrarySnapshot({required this.tracks, required this.playlists});
}

/// What an import set in motion.
typedef ImportSummary = ({int queued, int present, int playlists});

/// The library as a piece of text: copied on one device, pasted on another,
/// which then downloads the same songs itself.
///
/// The text carries what names a song — the video, the part, and the name
/// and artist it was given — and the playlists. It carries no audio, no
/// artwork chosen from the photo library and no lyrics.
///
/// Importing only adds: songs already here are left alone, playlists of the
/// same name are merged. Downloads run a few at a time and survive a
/// restart; pasting the same text again adds what is missing,
/// but leaves a song that failed as it is — 重试 in download management
/// tries it again.
class LibraryTransfer {
  LibraryTransfer._();

  /// Marks the text and its format. Whatever surrounds it in the clipboard
  /// (a chat app's quote, a line break) is ignored.
  static const String prefix = 'BiliBeats1:';

  static final RegExp _payload =
      RegExp(r'BiliBeats1:([A-Za-z0-9_\-=]+)\.([0-9a-f]{8})');
  static final RegExp _videoId = RegExp(r'^BV[A-Za-z0-9]{1,64}$');
  static final RegExp _partNumber = RegExp(r'^[1-9][0-9]*$');

  static bool _canTransfer(Track track) {
    if (!_videoId.hasMatch(track.bvid) || track.id.length > 80) return false;
    if (track.id == track.bvid) return true;
    final prefix = '${track.bvid}_p';
    return track.id.startsWith(prefix) &&
        _partNumber.hasMatch(track.id.substring(prefix.length));
  }

  // ---------------------------------------------------------------------------
  // Text
  // ---------------------------------------------------------------------------

  static String encode(LibrarySnapshot snapshot) {
    final index = <String, int>{
      for (var i = 0; i < snapshot.tracks.length; i++) snapshot.tracks[i].id: i,
    };
    final json = jsonEncode({
      't': [for (final t in snapshot.tracks) trackMapForTransfer(t)],
      'p': [
        for (final p in snapshot.playlists)
          {
            'n': p.name,
            if (p.favorites) 'f': true,
            'i': [
              for (final t in p.tracks)
                if (index[t.id] != null) index[t.id],
            ],
          },
      ],
    });
    final body = base64Url.encode(gzip.encode(utf8.encode(json)));
    return '$prefix$body.${_seal(body)}';
  }

  /// Tells a whole copy from one that lost its end on the way.
  static String _seal(String body) =>
      sha256.convert(ascii.encode(body)).toString().substring(0, 8);

  /// What a pasted library may expand to: tens of thousands of songs fit
  /// in a few MB, and a few hundred bytes of crafted text could otherwise
  /// expand until the app runs out of memory.
  static const int _maxBodyLength = 16 << 20;
  static const int _maxExpanded = 64 << 20;
  static const int _maxTracks = 50000;
  static const int _maxPlaylists = 2000;
  static const int _maxPlaylistMembers = 100000;

  static List<int> _inflate(List<int> packed) {
    final out = _CappedSink(_maxExpanded);
    final input = gzip.decoder.startChunkedConversion(out);
    for (var i = 0; i < packed.length; i += 4096) {
      input.add(packed.sublist(i, math.min(i + 4096, packed.length)));
    }
    input.close();
    return out.bytes.takeBytes();
  }

  static bool _withinDepthLimit(String json, {int maxDepth = 32}) {
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var i = 0; i < json.length; i++) {
      final c = json.codeUnitAt(i);
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (c == 0x5C) {
          escaped = true;
        } else if (c == 0x22) {
          inString = false;
        }
        continue;
      }
      if (c == 0x22) {
        inString = true;
      } else if (c == 0x7B || c == 0x5B) {
        if (++depth > maxDepth) return false;
      } else if (c == 0x7D || c == 0x5D) {
        if (depth > 0) depth--;
      }
    }
    return true;
  }

  /// The library in [text], or null when it holds none that can be read.
  static LibrarySnapshot? decode(String text) {
    final match = _payload.firstMatch(text);
    if (match == null) return null;
    try {
      final body = match.group(1)!;
      if (body.length > _maxBodyLength) return null;
      if (_seal(body) != match.group(2)) return null;
      final jsonText = utf8.decode(_inflate(base64Url.decode(body)));
      if (!_withinDepthLimit(jsonText)) return null;
      final json = jsonDecode(jsonText);
      if (json is! Map) return null;
      final tracks = <Track>[];
      final byIndex = <int, Track>{};
      final byId = <String, Track>{};
      final rawTracks = json['t'];
      if (rawTracks is List) {
        final trackLimit = math.min(rawTracks.length, _maxTracks);
        for (var i = 0; i < trackLimit; i++) {
          final raw = rawTracks[i];
          if (raw is! Map) continue;
          try {
            // Only what export writes: no download address (a pasted one
            // would be fetched as the song), no artwork path of another
            // device.
            final map = Map<String, dynamic>.from(raw)
              ..remove('audioUrl')
              ..remove('loudness');
            final cover = map['coverUrl'];
            if (cover is! String ||
                (!cover.startsWith('https://') &&
                    !cover.startsWith('http://'))) {
              map.remove('coverUrl');
            }
            final track = Track.fromMap(map);
            if (!_canTransfer(track)) continue;
            byIndex[i] = byId.putIfAbsent(track.id, () {
              tracks.add(track);
              return track;
            });
          } catch (_) {
            // One unreadable song does not cost the rest.
          }
        }
      }
      final playlists = <({String name, bool favorites, List<Track> tracks})>[];
      final rawPlaylists = json['p'];
      if (rawPlaylists is List) {
        var totalMembers = 0;
        var scannedRefs = 0;
        for (final raw in rawPlaylists) {
          if (playlists.length >= _maxPlaylists) break;
          if (raw is! Map) continue;
          final name = raw['n'];
          final rawIndices = raw['i'];
          final members = <Track>[];
          final playlistSeen = <String>{};
          if (rawIndices is List) {
            for (final i in rawIndices) {
              if (++scannedRefs > _maxPlaylistMembers * 2 ||
                  totalMembers >= _maxPlaylistMembers) {
                break;
              }
              if (i is! int) continue;
              final track = byIndex[i];
              if (track == null) continue;
              if (playlistSeen.add(track.id)) {
                members.add(track);
                totalMembers++;
              }
            }
          }
          playlists.add((
            name: name is String ? name : '',
            favorites: raw['f'] == true,
            tracks: members,
          ));
          if (scannedRefs > _maxPlaylistMembers * 2 ||
              totalMembers >= _maxPlaylistMembers) {
            break;
          }
        }
      }
      if (tracks.isEmpty) return null;
      return LibrarySnapshot(tracks: tracks, playlists: playlists);
    } catch (e) {
      debugPrint('LibraryTransfer decode failed: $e');
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // This device
  // ---------------------------------------------------------------------------

  /// Everything downloaded and every playlist, as it is now.
  static Future<LibrarySnapshot> snapshot() async {
    final downloaded = await DatabaseService.getDownloadedTracks();
    final playlists = await DatabaseService.getPlaylists();
    final tracks = <String, Track>{};
    for (final t in downloaded.followedBy(playlists.expand((p) => p.tracks))) {
      if (_canTransfer(t)) tracks.putIfAbsent(t.id, () => t);
    }
    return LibrarySnapshot(
      tracks: tracks.values.toList(),
      playlists: [
        for (final p in playlists)
          if (p.tracks.where((t) => tracks.containsKey(t.id)).toList()
              case final members when members.isNotEmpty)
            (
              name: p.name,
              favorites: p.id == Playlist.favoritesId,
              tracks: members,
            ),
      ],
    );
  }

  static Future<String> export() async => compute(encode, await snapshot());

  /// Adds [snapshot] to this library: its playlists at once, its songs as
  /// they download.
  static Future<ImportSummary> import(LibrarySnapshot snapshot) async {
    final here = {
      for (final t in await DatabaseService.getDownloadedTracks()) t.id,
    };
    final normalized = [
      for (final p in snapshot.playlists)
        (
          name: p.name.trim().isEmpty ? '新建歌单' : p.name.trim(),
          favorites: p.favorites,
          tracks: p.tracks,
        ),
    ];
    final merged = await DatabaseService.importPlaylists(normalized);
    final queued = await ImportDownloadQueue.enqueueDownloads(snapshot.tracks);
    return (
      queued: queued,
      present: snapshot.tracks.where((t) => here.contains(t.id)).length,
      playlists: merged,
    );
  }
}

/// Collects decompressed bytes, refusing more than [limit].
class _CappedSink implements Sink<List<int>> {
  _CappedSink(this.limit);

  final int limit;
  final BytesBuilder bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> chunk) {
    if (bytes.length + chunk.length > limit) {
      throw const FormatException('library text expands too far');
    }
    bytes.add(chunk);
  }

  @override
  void close() {}
}

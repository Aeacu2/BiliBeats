import '../models/track.dart';
import 'lyrics_engine.dart';
import 'accompaniment.dart';

/// Who performs a track, as shown everywhere a song is listed.
class TrackCredit {
  TrackCredit._();

  static final Map<String, String> _cache = {};
  static int _revision = 0;

  /// Changes when derived artist credits may have changed.
  static int get revision => _revision;

  /// Forgets parsed credits; call when what the parser knows has changed
  /// ([LyricsEngine.knownArtists]).
  static void reset() {
    _cache.clear();
    _revision++;
  }

  /// A song that has been named carries its artist in [Track.uploader].
  /// For an untouched download that field is only the UP主, so the video
  /// title is consulted first (【周深】大鱼 → 周深), falling back to the UP主.
  /// A backing track not yet named is credited to 伴奏 already.
  static String artistOf(Track track) {
    if (track.isNamed) return track.uploader.trim();
    if (Accompaniment.isVideo(track)) return Accompaniment.artist;
    final key = '${track.rawTitle}\n${track.uploader}';
    final cached = _cache[key];
    if (cached != null) return cached;
    final parsed = LyricsEngine.cleanTitle(
      track.rawTitle,
      defaultArtist: track.uploader,
    )['artist'];
    final artist =
        (parsed == null || parsed.trim().isEmpty ? track.uploader : parsed)
            .trim();
    // Oldest out, rather than everything: a library larger than the cache
    // would otherwise be re-parsed on every pass.
    if (_cache.length >= 8000) _cache.remove(_cache.keys.first);
    return _cache[key] = artist;
  }
}

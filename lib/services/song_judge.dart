import 'lyrics_engine.dart';
import 'song_reader.dart';

/// Settles what a video is from two readings of it: the catalogue's
/// ([LyricsEngine.identify] — NetEase, and the music Bilibili recognised)
/// and the model's ([SongReader]).
///
/// They fail differently. The catalogue knows which songs exist and whose
/// they are, and takes any word that is also a song's name for one; the
/// model reads a title the way a person does, and knows nothing it was not
/// shown. A name is written into the library when they agree, or when the
/// model is sure on its own. Where they agree on the song and not on who
/// sings it, the song is named and the singer is left as it was — the
/// uploader, as for any video nobody has named. Otherwise the video keeps
/// its title.
class SongJudge {
  SongJudge._();

  /// How sure the model has to be to be believed against the catalogue, or
  /// where the catalogue found nothing.
  static const double sure = 0.9;

  static SongIdentity? decide({
    required SongIdentity? catalogue,
    required SongReading? reading,
    String uploader = '',
  }) {
    // No model (not installed, or the question is one it was not taught):
    // the catalogue's answer is all there is.
    if (reading == null) return catalogue;
    final song = reading.song?.trim();
    // Not a song, or invalid/non-finite reading.
    if (!reading.confidence.isFinite || song == null || song.isEmpty) {
      return null;
    }

    final performers = [
      for (final p in reading.performers) p.trim(),
    ];

    final sameSong = catalogue != null && _sameSong(catalogue.title, song);
    if (sameSong && _sameNames(_names(catalogue.artist), performers)) {
      return catalogue;
    }
    // (A video whose uploader has no name left — a deleted account — has
    // nobody to credit a cover to.)
    if (reading.confidence < sure ||
        performers.isEmpty ||
        performers.any((name) => name.isEmpty)) {
      // Two readings of one title that come to the same song are rarely
      // both wrong about it (57 of 62 on the hold-out), while neither's
      // singer is worth believing there (about one in three).
      if (sameSong && uploader.trim().isNotEmpty) {
        return SongIdentity(
          title: catalogue.title,
          artist: uploader.trim(),
          exact: false,
        );
      }
      return null;
    }
    return SongIdentity(
      // The catalogue's spelling of a name both mean; the video's otherwise.
      title: sameSong ? catalogue.title : song,
      artist: performers.join(' & '),
      exact: false,
    );
  }

  static List<String> _names(String artist) => [
        for (final name in artist.split(RegExp(r'\s*&\s*')))
          if (name.trim().isNotEmpty) name.trim(),
      ];

  static final RegExp _trailingParen =
      RegExp(r'\s*[（(\[【][^）)\]\】]*[）)\]\】]\s*$');
  static final RegExp _trailingFeat = RegExp(
      r'(?:\s+|\s*[（(\[【]\s*)(?:feat\.?|ft\.?)\b.*$',
      caseSensitive: false);
  static final RegExp _trailingDash =
      RegExp(r'(?:\s+[-–—|｜/／]\s+|\s*[:：]\s+).*$');

  static String _coreTitle(String title) {
    var s = title.trim();
    while (true) {
      final next = s
          .replaceFirst(_trailingParen, '')
          .replaceFirst(_trailingFeat, '')
          .replaceFirst(_trailingDash, '')
          .trim();
      if (next.isEmpty || next == s) break;
      s = next;
    }
    return s;
  }

  static bool _sameSong(String a, String b) {
    final x = SongReader.fold(a), y = SongReader.fold(b);
    if (x.isEmpty || y.isEmpty) return false;
    if (x == y) return true;
    final cx = SongReader.fold(_coreTitle(a));
    final cy = SongReader.fold(_coreTitle(b));
    return cx.isNotEmpty && cy.isNotEmpty && cx == cy;
  }

  /// One artist name, however it is written: the same once folded, or one
  /// inside the other (邓紫棋 and G.E.M.邓紫棋).
  static bool _sameName(String a, String b) {
    final x = SongReader.fold(a), y = SongReader.fold(b);
    if (x.isEmpty || y.isEmpty) return false;
    return x == y ||
        (x.length >= 2 && y.length >= 2 && (x.contains(y) || y.contains(x)));
  }

  static bool _sameNames(List<String> a, List<String> b) {
    if (SongReader.fold(a.join()) == SongReader.fold(b.join())) return true;
    if (a.length != b.length) return false;
    final left = [...b];
    for (final name in a) {
      final at = left.indexWhere((other) => _sameName(name, other));
      if (at < 0) return false;
      left.removeAt(at);
    }
    return true;
  }
}

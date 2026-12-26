import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import '../services/bili_http.dart';
import '../theme/app_theme.dart';
import '../theme/motion.dart';

/// A cover image that downscales on decode and disk-caches a CDN-resized
/// thumbnail.
///
/// Performance notes:
///  * Requests a size-matched thumbnail from Bilibili's image CDN (which
///    supports `@{w}w_{h}h` resizing) instead of the full-resolution original,
///    cutting download bytes and decode cost dramatically in long lists.
///  * Uses one shared [HttpClient] so connections are pooled and reused rather
///    than spawning (and leaking) a new client per image.
///  * Never touches the filesystem synchronously during `build` — that used to
///    put a blocking `existsSync` on the raster path for every local cover.
class CachedCoverImage extends StatefulWidget {
  final String url;
  final double width;
  final double height;
  final BoxFit fit;

  const CachedCoverImage({
    super.key,
    required this.url,
    required this.width,
    required this.height,
    this.fit = BoxFit.cover,
  });

  /// Appends Bilibili CDN resize params when the host supports them.
  static String sizedUrl(String url, int w, int h) {
    if (url.isEmpty) return url;
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    final host = uri.host;
    // NetEase's image CDN (album artwork) resizes with a query parameter.
    if (host.endsWith('music.126.net')) {
      return uri.hasQuery ? url : '$url?param=${w}y$h';
    }
    final isBili = host.contains('hdslb.com') ||
        host.contains('biliimg.com') ||
        host.contains('bilivideo.com') ||
        host.contains('bilibili.com');
    if (!isBili) return url;
    if (url.contains('@')) return url; // already parameterized
    return '$url@${w}w_${h}h_1e_1c.webp';
  }

  /// The cache keeps a file per cover per size and nothing ever removed
  /// one. Once per launch, when it has outgrown [maxBytes], the covers
  /// unused longest go until it is back under three quarters of that.
  @visibleForTesting
  static Future<void> trimCache(
    Directory cacheDir, {
    int maxBytes = 200 << 20,
  }) async {
    await _trimCache(cacheDir, maxBytes: maxBytes);
  }

  static Future<Iterable<(File, FileStat)>> _trimCache(
    Directory cacheDir, {
    int maxBytes = 200 << 20,
  }) async {
    final files = <(File, FileStat)>[];
    var removed = 0;
    try {
      var total = 0;
      await for (final entity in cacheDir.list()) {
        if (entity is! File) continue;
        if (entity.path.endsWith('.part')) continue;
        final stat = await entity.stat();
        files.add((entity, stat));
        total += stat.size;
      }
      if (total <= maxBytes) return files;
      // By the stamp [_touch] keeps: phones mount storage without access
      // times, so `accessed` is only when the file was first written.
      files.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      for (final (file, stat) in files) {
        if (total <= maxBytes * 3 ~/ 4) break;
        await file.delete();
        removed++;
        total -= stat.size;
      }
    } catch (_) {
      // A cache that could not be trimmed is still a cache.
    }
    return files.skip(removed);
  }

  static bool isLocalPath(String url) =>
      url.startsWith('/') || url.startsWith('file://');

  static String localPathOf(String url) {
    if (!url.startsWith('file://')) return url;
    final uri = Uri.tryParse(url);
    if (uri != null && uri.scheme == 'file') {
      try {
        return uri.toFilePath();
      } catch (_) {}
    }
    return Uri.decodeFull(url.substring('file://'.length));
  }

  @override
  State<CachedCoverImage> createState() => _CachedCoverImageState();
}

typedef _CoverRequest = ({String url, int width, int height});

class _CachedCoverImageState extends State<CachedCoverImage> {
  static final HttpClient _client = biliHttpClient(
      connectionTimeout: const Duration(seconds: 15), maxConnectionsPerHost: 8);

  // Avoid requesting absurdly large thumbnails.
  static const int _maxEdge = 1080;
  static const int _maxCacheDim = 2048;
  static const int _maxCoverBytes = 8 << 20;

  // Deduplicates concurrent downloads of the same URL: two list rows showing
  // the same cover would otherwise both write to the same `.part` file and
  // interleave truncate/append, renaming a corrupt file into the cache.
  static final Map<String, Future<File?>> _inFlight = {};

  File? _file;
  _CoverRequest? _request;
  Object? _loadToken;

  bool get _hasValidDimensions =>
      widget.width.isFinite &&
      widget.height.isFinite &&
      widget.width > 0 &&
      widget.height > 0;

  double _safeDpr(double dpr) => dpr.isFinite && dpr > 0 ? dpr : 1.0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateRequest();
  }

  @override
  void didUpdateWidget(covariant CachedCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updateRequest();
  }

  void _updateRequest() {
    if (!_hasValidDimensions) {
      if (_request == null) return;
      _request = null;
      _loadToken = Object();
      _retryTimer?.cancel();
      _retries = 0;
      _file = null;
      return;
    }
    final dpr = _safeDpr(MediaQuery.devicePixelRatioOf(context));
    final request = (
      url: widget.url,
      width: (widget.width * dpr).round().clamp(1, _maxEdge),
      height: (widget.height * dpr).round().clamp(1, _maxEdge),
    );
    if (_request == request) return;
    final urlChanged = _request?.url != request.url;
    _request = request;

    // A row can be recycled several times before an older load completes.
    final token = _loadToken = Object();
    _retryTimer?.cancel();
    _retries = 0;
    final cached = _known[request];
    if (cached != null) {
      _file = cached;
    } else if (request.url.isEmpty) {
      _file = null;
    } else {
      if (urlChanged) _file = null;
      unawaited(_loadImage(request, token));
    }
  }

  /// Covers already found on disk this session, by URL and size asked for.
  /// A row scrolled back into view (or rebuilt by a list that changed) is
  /// drawn at once from here, without a placeholder frame, a fade, or the
  /// directory lookup and file checks of [_loadImage].
  static final Map<_CoverRequest, File> _known = {};
  static const int _knownCap = 600;

  static void _remember(_CoverRequest request, File file) {
    _known.remove(request);
    _known[request] = file;
    if (_known.length > _knownCap) _known.remove(_known.keys.first);
  }

  void _settle(_CoverRequest request, Object token, File? file) {
    if (!mounted || token != _loadToken) return;
    if (_file?.path != file?.path) setState(() => _file = file);
    // A cover that could not be fetched (a moment offline) is tried again
    // while it is still on screen, a couple of times.
    _retryTimer?.cancel();
    if (file == null &&
        _hasValidDimensions &&
        request.url.isNotEmpty &&
        !CachedCoverImage.isLocalPath(request.url) &&
        _retries < 2) {
      _retries++;
      _retryTimer = Timer(const Duration(seconds: 12), () {
        if (mounted && token == _loadToken) {
          unawaited(_loadImage(request, token));
        }
      });
    }
  }

  Timer? _retryTimer;
  int _retries = 0;

  @override
  void dispose() {
    _loadToken = Object();
    _retryTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadImage(_CoverRequest request, Object token) async {
    final url = request.url;
    try {
      // A user-picked cover needs neither a download nor CDN resizing.
      if (CachedCoverImage.isLocalPath(url)) {
        final file = File(CachedCoverImage.localPathOf(url));
        _settle(request, token, await file.exists() ? file : null);
        return;
      }

      final fetchUrl =
          CachedCoverImage.sizedUrl(url, request.width, request.height);
      final cacheDir = await (_cacheDir ??= _openCacheDir());
      // Named by the cover, then by the size asked for, so that another
      // size of the same cover can stand in when this one cannot be fetched.
      final source = md5.convert(utf8.encode(url)).toString();
      final sized =
          md5.convert(utf8.encode(fetchUrl)).toString().substring(0, 10);
      final file = File('${cacheDir.path}/img_${source}_$sized.img');

      final stat = await file.stat();
      if (stat.type == FileSystemEntityType.file && stat.size > 0) {
        unawaited(_touch(file, stat.modified));
        _remember(request, file);
        _settle(request, token, file);
        return;
      }

      // Disk thumbnails can appear while the exact rendition is being
      // downloaded, even if the network takes its full timeout to fail.
      final alternate = _anySize(cacheDir, source).then((file) {
        if (mounted && token == _loadToken && _file == null && file != null) {
          setState(() => _file = file);
        }
      });
      final File? cached;
      final existing = _inFlight[fetchUrl];
      if (existing != null) {
        cached = await existing;
      } else {
        final future = _downloadAndCache(fetchUrl, file);
        _inFlight[fetchUrl] = future;
        try {
          cached = await future;
        } finally {
          _inFlight.remove(fetchUrl);
        }
      }
      // Only the size asked for is remembered: a stand-in is tried again.
      if (cached != null) {
        _remember(request, cached);
        // A stand-in for this cover's other sizes, if none was indexed.
        final index = _largest;
        if (index != null) {
          unawaited(index.then((map) => map.putIfAbsent(source, () => cached!),
              onError: (_) => null));
        }
        _settle(request, token, cached);
      } else {
        await alternate;
        _settle(request, token, _file);
      }
    } catch (_) {
      _settle(request, token, null);
    }
  }

  /// The cover cache, looked up (and trimmed) once per launch: asking the
  /// platform for the directory on every row cost a channel round-trip.
  static Future<Directory>? _cacheDir;

  static Future<Directory> _openCacheDir() async {
    try {
      // Application Support, not the temp dir: iOS/Android may purge temp
      // under storage pressure, which silently re-downloaded every cover.
      final supportDir = await getApplicationSupportDirectory();
      final cacheDir = Directory('${supportDir.path}/bilibeat_covers');
      if (!await cacheDir.exists()) {
        await cacheDir.create(recursive: true);
      }
      // Trim before returning cacheDir so initial downloads/reads cannot race
      // with eviction.
      final retained = await CachedCoverImage._trimCache(cacheDir);
      _known.clear();
      _largest = Future.value(_indexFiles(
        retained.map((entry) => (entry.$1, entry.$2.size)),
      ));
      return cacheDir;
    } catch (_) {
      // Asked again by the next cover.
      _cacheDir = null;
      rethrow;
    }
  }

  /// The largest cached rendition of a cover (offline, a downloaded song
  /// still has the thumbnail its row was drawn with).
  static Future<File?> _anySize(Directory cacheDir, String source) async {
    try {
      return (await (_largest ??= _indexCache(cacheDir)))[source];
    } catch (_) {
      _largest = null;
      return null;
    }
  }

  /// Offline, every row on screen asks [_anySize]: the folder is listed
  /// once for all of them, not once per row.
  static Future<Map<String, File>>? _largest;

  static Future<Map<String, File>> _indexCache(Directory cacheDir) async {
    final files = <(File, int)>[];
    await for (final entity in cacheDir.list()) {
      if (entity is File && entity.path.endsWith('.img')) {
        files.add((entity, await entity.length()));
      }
    }
    return _indexFiles(files);
  }

  static Map<String, File> _indexFiles(Iterable<(File, int)> files) {
    final best = <String, (File, int)>{};
    for (final (file, size) in files) {
      final name = file.uri.pathSegments.last;
      // img_<32 hex>_<10 hex>.img
      if (!name.startsWith('img_') || !name.endsWith('.img')) continue;
      final cut = name.indexOf('_', 4);
      if (cut < 0) continue;
      final source = name.substring(4, cut);
      if (size > (best[source]?.$2 ?? 0)) best[source] = (file, size);
    }
    return {for (final e in best.entries) e.key: e.value.$1};
  }

  /// Marks a cover as used, at most once a day per file.
  static Future<void> _touch(File file, DateTime modified) async {
    try {
      final now = DateTime.now();
      if (now.difference(modified).inHours < 24) return;
      await file.setLastModified(now);
    } catch (_) {}
  }

  /// Downloads [fetchUrl] into [file] via a `.part` sibling + rename, so a
  /// kill mid-write can never leave a truncated file cached forever.
  static Future<File?> _downloadAndCache(String fetchUrl, File file) async {
    try {
      // Without these a stalled connection left the row on its placeholder
      // (and its entry in [_inFlight]) for good.
      const patience = Duration(seconds: 20);
      final req =
          await openHttpRequest(_client.getUrl(Uri.parse(fetchUrl)), patience);
      req.headers.set('Referer', 'https://www.bilibili.com/');
      req.headers.set('User-Agent', kBiliUserAgent);
      final res = await closeHttpRequest(req, patience);

      if (res.statusCode != HttpStatus.ok ||
          res.contentLength > _maxCoverBytes) {
        await discardHttpBody(res);
        return null;
      }

      final part = File('${file.path}.part');
      try {
        final RandomAccessFile output;
        try {
          output = await part.open(mode: FileMode.write);
        } catch (_) {
          await discardHttpBody(res);
          rethrow;
        }
        final reader = StreamIterator(res);
        final deadline = Stopwatch()..start();
        var bytes = 0;
        try {
          while (await reader.moveNext().timeout(patience - deadline.elapsed)) {
            final chunk = reader.current;
            bytes += chunk.length;
            if (bytes > _maxCoverBytes) return null;
            await output.writeFrom(chunk);
          }
        } finally {
          try {
            await reader.cancel();
          } finally {
            await output.close();
          }
        }
        if (bytes == 0) return null;
        await part.rename(file.path);
        return file;
      } finally {
        // A failed download must not leave a `.part` file in temp forever.
        if (await part.exists()) {
          try {
            await part.delete();
          } catch (_) {}
        }
      }
    } catch (_) {
      return null;
    }
  }

  void _handleDecodeError(
    File file,
    ImageProvider provider, {
    required bool deleteIfCached,
  }) {
    final request = _request;
    final token = _loadToken;
    if (request == null || token == null) return;
    // errorBuilder runs while building the Image. Defer the retry until
    // the frame is done, and keep old switcher children from clearing a
    // cover that has since changed.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || token != _loadToken || _file != file) return;
      _known.removeWhere((_, cached) => cached.path == file.path);
      _largest = null;
      unawaited(provider.evict().then<void>((_) {}, onError: (_) {}));
      if (deleteIfCached && file.path.endsWith('.img')) {
        unawaited(file.delete().then<void>((_) {}, onError: (_) {}));
      }
      _settle(request, token, null);
    });
  }

  @override
  Widget build(BuildContext context) {
    final boxW = widget.width.isFinite && widget.width > 0 ? widget.width : 0.0;
    final boxH =
        widget.height.isFinite && widget.height > 0 ? widget.height : 0.0;
    final dpr = _safeDpr(MediaQuery.devicePixelRatioOf(context));
    // Decode headroom: [ResizeImagePolicy.fit] fits the image *inside* the
    // box, but `BoxFit.cover` then scales by the box's *larger* ratio. Sizing
    // the decode box up by the widest cover we expect (16:9) keeps a landscape
    // image sharp when it is cropped to a square. It costs nothing for the
    // usual case: ResizeImage never upscales, so the decode is still capped at
    // the source, and CDN thumbnails already arrive at the requested square.
    const headroom = 16 / 9;

    final file = _file;
    final Widget child;
    if (file == null) {
      child = _buildPlaceholder(boxW, boxH);
    } else {
      final deleteIfCached = !CachedCoverImage.isLocalPath(widget.url);
      final provider = ResizeImage(
        FileImage(file),
        width: (boxW * dpr * headroom).round().clamp(1, _maxCacheDim),
        height: (boxH * dpr * headroom).round().clamp(1, _maxCacheDim),
        policy: ResizeImagePolicy.fit,
      );
      child = Image(
        // Preserve the aspect ratio of local and non-CDN covers at decode
        // time so BoxFit.cover can crop them without stretching.
        image: provider,
        width: boxW,
        height: boxH,
        fit: widget.fit,
        gaplessPlayback: true,
        errorBuilder: (context, error, stackTrace) {
          _handleDecodeError(
            file,
            provider,
            deleteIfCached: deleteIfCached,
          );
          return _buildPlaceholder(boxW, boxH);
        },
      );
    }

    return AnimatedSwitcher(
      duration: AppMotion.durationOf(context, AppMotion.fast),
      switchInCurve: AppMotion.standard,
      child: SizedBox(
        key: ValueKey(file != null),
        width: boxW,
        height: boxH,
        child: child,
      ),
    );
  }

  Widget _buildPlaceholder(double width, double height) {
    return Container(
      width: width,
      height: height,
      color: AppColors.surfaceDeep,
      child: width >= 14 && height >= 14
          ? Center(
              child: Icon(
                Icons.music_note_rounded,
                color: AppColors.textFaint,
                size: (width * 0.28).clamp(14.0, 40.0),
              ),
            )
          : null,
    );
  }
}

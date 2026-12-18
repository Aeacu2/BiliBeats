import 'dart:convert';
import 'dart:io';

import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/services/audio_download_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';

/// An audio origin that honours `Range` / `If-Range` the way a CDN does, and
/// can drop the connection part-way through a body.
class _RangeServer {
  _RangeServer._(this._server);

  final HttpServer _server;

  List<int> body = const [];
  String? etag;
  String? overrideContentRange;
  bool ignoreIfRange = false;
  bool requireBoundedRanges = false;

  /// Send a 206 Partial Content lacking both ETag and total length (`*`).
  bool omit206ValidatorsAndTotal = false;

  /// Send only this many body bytes of the next full response, then drop
  /// the connection.
  int? cutAfter;

  /// Every request's `Range` header (null when it had none).
  final List<String?> ranges = [];
  final List<String?> ifRanges = [];

  static Future<_RangeServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final origin = _RangeServer._(server);
    server.listen(origin._handle);
    return origin;
  }

  String get url => 'http://127.0.0.1:${_server.port}/audio';

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final range = request.headers.value(HttpHeaders.rangeHeader);
    final ifRange = request.headers.value(HttpHeaders.ifRangeHeader);
    ranges.add(range);
    ifRanges.add(ifRange);
    final response = request.response;

    final requested = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range ?? '');
    final requestedEnd = int.tryParse(requested?.group(2) ?? '');
    if (requireBoundedRanges && requestedEnd == null) {
      response.statusCode = HttpStatus.forbidden;
      await response.close();
      return;
    }
    final cut = cutAfter;
    if (cut != null) {
      cutAfter = null;
      final socket = await response.detachSocket(writeHeaders: false);
      socket.add(utf8.encode('HTTP/1.1 200 OK\r\n'
          'Content-Type: audio/mp4\r\n'
          'Content-Length: ${body.length}\r\n'
          '${etag == null ? '' : 'ETag: $etag\r\n'}'
          '\r\n'));
      socket.add(body.sublist(0, cut));
      await socket.flush();
      socket.destroy();
      return;
    }

    response.headers.contentType = ContentType('audio', 'mp4');

    // A changed file answers a conditional range with the whole of itself.
    final ranged =
        range != null && (ignoreIfRange || ifRange == null || ifRange == etag);
    if (etag != null && !(ranged && omit206ValidatorsAndTotal)) {
      response.headers.set(HttpHeaders.etagHeader, etag!);
    }
    if (ranged) {
      final start = int.parse(requested!.group(1)!);
      if (start >= body.length) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader,
            overrideContentRange ?? 'bytes */${body.length}');
        await response.close();
        return;
      }
      response.statusCode = HttpStatus.partialContent;
      final totalPart = omit206ValidatorsAndTotal ? '*' : '${body.length}';
      final end = requestedEnd == null || requestedEnd >= body.length
          ? body.length - 1
          : requestedEnd;
      response.headers.set(HttpHeaders.contentRangeHeader,
          overrideContentRange ?? 'bytes $start-$end/$totalPart');
      response.headers.contentLength = end - start + 1;
      response.add(body.sublist(start, end + 1));
    } else {
      response.headers.contentLength = body.length;
      response.add(body);
    }
    await response.close();
  }
}

/// A partial download is only continued when it is the start of the file
/// the server has now. Every attempt gets a fresh link from Bilibili, which
/// can be a different encode; appending its tail to the old head made a
/// track that was marked downloaded and could not play.
void main() {
  late _RangeServer server;
  late Directory docs;

  final first = List<int>.generate(8192, (i) => i % 251);
  final second = List<int>.generate(first.length, (i) => (i * 7 + 3) % 253);

  setUpAll(() async {
    docs = await stubDocs('download_resume');
    useRealHttp();
    server = await _RangeServer.start();
  });

  tearDownAll(() => server.stop());

  setUp(() {
    server
      ..body = first
      ..etag = '"v1"'
      ..overrideContentRange = null
      ..ignoreIfRange = false
      ..requireBoundedRanges = false
      ..omit206ValidatorsAndTotal = false
      ..cutAfter = null
      ..ranges.clear()
      ..ifRanges.clear();
  });

  // Unique per test: download state is memoised per id for the process.
  Track track(String name) => Track(
        id: 'rs-$name',
        bvid: 'BV1RESUME',
        cid: 1,
        title: name,
        rawTitle: name,
        uploader: 'uploader',
        coverUrl: '',
        duration: 200,
        audioUrl: server.url,
      );

  String audioPath(Track t) => '${docs.path}/bilibeat_audio/audio_${t.id}.m4a';
  File part(Track t) => File('${audioPath(t)}.part');
  File note(Track t) => File('${audioPath(t)}.part.json');

  Future<void> plant(Track t, List<int> bytes,
      {Object? total, String? validator}) async {
    await Directory('${docs.path}/bilibeat_audio').create(recursive: true);
    await part(t).writeAsBytes(bytes);
    if (total != null || validator != null) {
      await note(t)
          .writeAsString(jsonEncode({'total': total, 'validator': validator}));
    }
  }

  Future<List<int>> downloaded(Track t) async {
    expect(await AudioDownloadService.isDownloaded(t), isTrue);
    return File(audioPath(t)).readAsBytes();
  }

  test('an interrupted download picks up where it stopped', () async {
    final t = track('interrupted');
    server.cutAfter = 3000;

    await expectLater(
        AudioDownloadService.ensureDownloaded(t), throwsA(anything));
    expect(await AudioDownloadService.isDownloaded(t), isFalse);
    expect(await part(t).length(), 3000);
    expect(jsonDecode(await note(t).readAsString()),
        {'total': first.length, 'validator': '"v1"'});

    await AudioDownloadService.ensureDownloaded(t);

    expect(server.ranges, [null, 'bytes=3000-']);
    expect(await downloaded(t), first);
    expect(await part(t).exists(), isFalse);
    expect(await note(t).exists(), isFalse);
  });

  test('a CDN that requires explicit ranges can serve a full download',
      () async {
    final t = track('bounded');
    const bytes = 1024 * 1024;
    server
      ..requireBoundedRanges = true
      ..body = List<int>.generate(2 * bytes + 500, (i) => i % 251);

    await AudioDownloadService.ensureDownloaded(t);

    expect(server.ranges, [
      null,
      'bytes=0-${bytes - 1}',
      'bytes=$bytes-${2 * bytes - 1}',
      'bytes=${2 * bytes}-${3 * bytes - 1}',
    ]);
    expect(server.ifRanges, [null, null, '"v1"', '"v1"']);
    expect(await downloaded(t), server.body);
    expect(await note(t).exists(), isFalse);
  });

  test('a file that changed on the server is downloaded whole', () async {
    final t = track('changed');
    await plant(t, first.sublist(0, 3000),
        total: first.length, validator: '"v1"');
    server
      ..body = second
      ..etag = '"v2"';

    await AudioDownloadService.ensureDownloaded(t);

    // Not the head of one file with the tail of another.
    expect(await downloaded(t), second);
  });

  test('a matching total length cannot replace a strong ETag', () async {
    final t = track('length');
    await plant(t, first.sublist(0, 3000), total: first.length);
    server
      ..body = second
      ..etag = null;

    await AudioDownloadService.ensureDownloaded(t);

    expect(server.ranges, [null]);
    expect(await downloaded(t), second);
  });

  test('a 206 without a matching ETag restarts from zero', () async {
    final t = track('unconfirmed');
    await plant(t, first.sublist(0, 3000),
        total: first.length, validator: '"v1"');
    server
      ..body = second
      ..etag = null
      ..ignoreIfRange = true;

    await AudioDownloadService.ensureDownloaded(t);

    expect(server.ranges, ['bytes=3000-', null]);
    expect(await downloaded(t), second);
  });

  test('a 206 with invalid range bounds restarts from zero', () async {
    final t = track('bounds');
    await plant(t, first.sublist(0, 3000),
        total: first.length, validator: '"v1"');
    server.overrideContentRange = 'bytes 3000-3200/${first.length}';

    await AudioDownloadService.ensureDownloaded(t);

    expect(server.ranges, ['bytes=3000-', null]);
    expect(await downloaded(t), first);
  });

  test('partial bytes nothing vouches for are not continued', () async {
    final t = track('orphan');
    await plant(t, second.sublist(0, 3000)); // no note beside it

    await AudioDownloadService.ensureDownloaded(t);

    expect(server.ranges, [null]);
    expect(await downloaded(t), first);
  });

  test('a 206 missing both validator and total length is not resumed',
      () async {
    final t = track('unverified-206');
    await plant(t, first.sublist(0, 3000),
        total: first.length, validator: '"v1"');
    server
      ..body = second
      ..omit206ValidatorsAndTotal = true;

    await AudioDownloadService.ensureDownloaded(t);

    expect(server.ranges, ['bytes=3000-', null]);
    expect(await downloaded(t), second);
  });

  test('a complete partial file is finished without downloading again',
      () async {
    final t = track('complete');
    await plant(t, first, total: first.length, validator: '"v1"');

    await AudioDownloadService.ensureDownloaded(t);

    expect(server.ranges, ['bytes=${first.length}-']);
    expect(await downloaded(t), first);
  });

  test('a partial file longer than the server\'s is not taken for complete',
      () async {
    final t = track('toolong');
    // 9000 bytes of a file that was 12000 long; the server now has 8192.
    await plant(t, List<int>.filled(9000, 1), total: 9000, validator: '"v1"');

    await AudioDownloadService.ensureDownloaded(t);

    expect(server.ranges, ['bytes=9000-', null]);
    expect(await downloaded(t), first);
  });

  test('a 416 cannot complete a different representation of the same size',
      () async {
    final t = track('different');
    await plant(t, first, total: first.length, validator: '"v1"');
    server
      ..body = second
      ..etag = '"v2"'
      ..ignoreIfRange = true;

    await AudioDownloadService.ensureDownloaded(t);

    expect(server.ranges, ['bytes=${first.length}-', null]);
    expect(await downloaded(t), second);
  });

  group('a failed attempt', () {
    tearDown(() => AudioDownloadService.retryDelays = const []);

    test('is tried again, resuming what it fetched', () async {
      AudioDownloadService.retryDelays = const [Duration(milliseconds: 10)];
      final t = track('retried');
      server.cutAfter = 3000;

      await AudioDownloadService.ensureDownloaded(t);

      expect(server.ranges, [null, 'bytes=3000-']);
      expect(await downloaded(t), first);
    });

    test('cancellation during retry removes the saved partial', () async {
      AudioDownloadService.retryDelays = const [Duration(seconds: 10)];
      final t = track('cancelled');
      server.cutAfter = 3000;
      final subscription = AudioDownloadService.progressStream.listen((event) {
        if (event.trackId == t.id && event.retrying) {
          AudioDownloadService.cancel(t);
        }
      });
      addTearDown(subscription.cancel);

      await expectLater(AudioDownloadService.ensureDownloaded(t),
          throwsA(isA<DownloadCancelled>()));

      expect(server.ranges, [null]);
      expect(await part(t).exists(), isFalse);
      expect(await note(t).exists(), isFalse);
    });

    test('is given up on once the retries run out', () async {
      AudioDownloadService.retryDelays = const [
        Duration(milliseconds: 10),
        Duration(milliseconds: 10),
      ];
      final t = track('dead');
      server.body = const [1, 2, 3];

      await expectLater(
          AudioDownloadService.ensureDownloaded(t), throwsA(anything));
      expect(server.ranges, hasLength(3));
    });
  });

  group('ids that are not file names', () {
    test('are recognised', () {
      expect(AudioDownloadService.isSafeKey('BV1xx411c7mD_p3'), isTrue);
      for (final id in ['../../prefs', 'a/b', r'a\b', 'BV1..', '', 'a b']) {
        expect(AudioDownloadService.isSafeKey(id), isFalse, reason: id);
      }
    });

    test('are never downloaded or looked up on disk', () async {
      final hostile = Track(
        id: '../escape',
        bvid: 'BV1RESUME',
        cid: 1,
        title: 'x',
        rawTitle: 'x',
        uploader: 'u',
        coverUrl: '',
        duration: 1,
        audioUrl: server.url,
      );
      expect(await AudioDownloadService.isDownloadedById(hostile.id), isFalse);
      await expectLater(
          AudioDownloadService.ensureDownloaded(hostile), throwsA(anything));
      expect(server.ranges, isEmpty);
      expect(await File('${docs.path}/escape.m4a').exists(), isFalse);
    });

    test('path and quality helpers reject unsafe ids', () async {
      for (final id in ['../../prefs', 'a/b', r'a\b', 'BV1..', '', 'a b']) {
        await expectLater(
          AudioDownloadService.audioPathForId(id),
          throwsArgumentError,
          reason: id,
        );
        expect(
          () => AudioDownloadService.audioPathIn('/tmp', id),
          throwsArgumentError,
          reason: id,
        );
        expect(await AudioDownloadService.qualityInfo(id), isNull, reason: id);
      }
    });
  });
}

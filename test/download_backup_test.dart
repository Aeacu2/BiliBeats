import 'dart:convert';
import 'dart:io';

import 'package:bilibeats/models/track.dart';
import 'package:bilibeats/services/audio_download_service.dart';
import 'package:bilibeats/services/bilibili_sdk.dart';
import 'package:bilibeats/services/database_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';

void main() {
  late LocalAudioServer server;

  setUpAll(() async {
    await stubDocs('backup');
    useHermeticHttp(allowMockCdn: true);
    server = await LocalAudioServer.start();
    AudioDownloadService.retryDelays = const [];
  });
  tearDownAll(() => server.stop());
  setUp(() => server.requested.clear());
  tearDown(() => BilibiliSdk.requestWith = null);

  Track track(String id, {int cid = 123, String? audioUrl}) => Track(
        id: '${id}_p1',
        bvid: id,
        cid: cid,
        title: 'Test video',
        rawTitle: 'Test video',
        uploader: 'test',
        coverUrl: '',
        duration: 1,
        audioUrl: audioUrl,
      );

  test('a failed primary and backup CDN fall back to another audio encode',
      () async {
    server.serveError('primary');
    server.serveError('backup');
    server.serveInstant('lower');
    BilibiliSdk.requestWith = (_, {cookies}) async => jsonEncode({
          'code': 0,
          'data': {
            'dash': {
              'audio': [
                {
                  'id': 30280,
                  'bandwidth': 320000,
                  'baseUrl': server.urlFor('primary'),
                  'backupUrl': [server.urlFor('backup')],
                },
                {
                  'id': 30232,
                  'bandwidth': 132000,
                  'baseUrl': server.urlFor('lower'),
                },
              ],
            },
          },
        });
    final path = await AudioDownloadService.ensureDownloaded(track('BV1TEST'));
    expect(await File(path).length(), greaterThanOrEqualTo(1024));
    expect(server.requested, containsAll(['primary', 'backup', 'lower']));
  });

  test('a blocked video detail and exhausted CDNs use other official routes',
      () async {
    server.serveError('unreachable');
    server.serveInstant('plain-playurl');
    final paths = <String>[];
    BilibiliSdk.requestWith = (url, {cookies}) async {
      final uri = Uri.parse(url);
      paths.add(uri.path);
      if (uri.path == '/x/player/pagelist') {
        return '{"code":0,"data":[{"page":2,"cid":456},'
            '{"page":1,"cid":789,"part":"First song","duration":225}]}';
      }
      if (uri.path.endsWith('/view')) return '<html>Unavailable</html>';
      expect(uri.queryParameters['cid'], '789');
      final fromSigned = uri.path.endsWith('/wbi/playurl');
      return jsonEncode({
        'code': 0,
        'data': {
          'dash': {
            'audio': [
              {
                'id': fromSigned ? 30280 : 30232,
                'baseUrl':
                    server.urlFor(fromSigned ? 'unreachable' : 'plain-playurl'),
              },
            ],
          },
        },
      });
    };

    final song = track('BV1Routes123', cid: 0);
    final path = await AudioDownloadService.ensureDownloaded(song);
    expect(await File(path).length(), greaterThanOrEqualTo(1024));
    expect(
        paths,
        containsAllInOrder([
          '/x/web-interface/view',
          '/x/player/pagelist',
          '/x/player/wbi/playurl',
          '/x/player/playurl',
        ]));
    expect(server.requested, {'unreachable', 'plain-playurl'});
    final quality = await AudioDownloadService.qualityInfo(song.id);
    expect(quality?['qualityId'], 30232);
    final saved = await DatabaseService.downloadedTrack(song.id);
    expect(saved?.title, 'Test video - P1: First song');
    expect(saved?.duration, 225);
  });

  test('an expired supplied link is refreshed in the same attempt', () async {
    server.serveInstant('new-link');
    var offers = 0;
    BilibiliSdk.requestWith = (url, {cookies}) async {
      expect(Uri.parse(url).path, endsWith('/playurl'));
      offers++;
      return jsonEncode({
        'code': 0,
        'data': {
          'dash': {
            'audio': [
              {'id': 30232, 'baseUrl': server.urlFor('new-link')},
            ],
          },
        },
      });
    };
    final song =
        track('BV1OldLink12', audioUrl: server.urlFor('expired-old-link'));
    await AudioDownloadService.ensureDownloaded(song);
    expect(server.requested, {'expired-old-link', 'new-link'});
    expect(offers, 1);
  });
}

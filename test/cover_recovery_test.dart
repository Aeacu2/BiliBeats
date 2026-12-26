import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bilibeats/widgets/cached_cover_image.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'player_page_harness.dart' show pumpUntil;

void main() {
  testWidgets('a corrupt cover recovers with an alternate during a slow fetch',
      (tester) async {
    useHermeticHttp();
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('bilibeat_cover_recovery'),
    ))!;
    final server = (await tester.runAsync(LocalAudioServer.start))!;
    final response = Completer<void>();
    addTearDown(() async {
      if (!response.isCompleted) response.complete();
      await server.stop();
      await dir.delete(recursive: true);
      HttpOverrides.global = null;
    });
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async =>
          call.method == 'getApplicationSupportDirectory' ? dir.path : null,
    );
    final url = server.urlFor('cover');
    final source = md5.convert(utf8.encode(url)).toString();
    final exact = File('${dir.path}/bilibeat_covers/'
        'img_${source}_${source.substring(0, 10)}.img');
    final alternate =
        File('${dir.path}/bilibeat_covers/img_${source}_alternate.img');
    final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAA'
        'DElEQVR4nGO4I5ICAAMkAVUfFtkjAAAAAElFTkSuQmCC');
    await tester.runAsync(() async {
      await exact.parent.create();
      await exact.writeAsBytes([1, 2, 3]);
      await alternate.writeAsBytes(png);
    });
    server.serveGated('cover', response, png);

    await tester.pumpWidget(MaterialApp(
      home: Center(child: CachedCoverImage(url: url, width: 48, height: 48)),
    ));
    await pumpUntil(tester, () => !exact.existsSync());
    expect(server.requested, isEmpty);

    String? currentPath() {
      final image = find.byType(Image).evaluate().lastOrNull?.widget as Image?;
      final provider = (image?.image as ResizeImage?)?.imageProvider;
      return (provider as FileImage?)?.file.path;
    }

    await tester.pump(const Duration(seconds: 12));
    await pumpUntil(tester, () => currentPath() == alternate.path);
    expect(response.isCompleted, isFalse);
    await pumpUntil(tester, () => server.requested.contains('cover'));

    response.complete();
    await pumpUntil(tester, () => currentPath() == exact.path);
    expect(exact.existsSync(), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 31));
  });
}

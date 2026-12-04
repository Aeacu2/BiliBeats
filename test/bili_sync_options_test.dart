import 'package:bilibeats/services/bili_account.dart';
import 'package:bilibeats/services/bilibili_sdk.dart';
import 'package:bilibeats/theme/app_theme.dart';
import 'package:bilibeats/widgets/bili_account_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audio_test_harness.dart';
import 'favorite_import_fixture.dart';
import 'player_page_harness.dart' show pumpUntil, settle;

void main() {
  setUpAll(() async {
    await stubDocs('bili_sync_options');
    useHermeticHttp();
  });

  testWidgets('account offers both manual sync directions', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    BilibiliSdk.requestWith = favoriteImportResponse;
    await tester.runAsync(() => BiliAccountStore.save(importAccount));
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.darkTheme,
      home: Scaffold(
        body: Builder(
            builder: (context) => TextButton(
                  onPressed: () => BiliAccountSheet.show(context),
                  child: const Text('打开账号'),
                )),
      ),
    ));
    await tester.tap(find.text('打开账号'));
    await pumpUntil(
        tester, () => find.text('B 站收藏夹 → BiliBeats').evaluate().isNotEmpty);
    await settle(tester);
    expect(find.text('已下载视频 → B 站收藏夹'), findsOneWidget);
    expect(find.textContaining('手动同步'), findsOneWidget);
    await tester.tap(find.text('B 站收藏夹 → BiliBeats'));
    await pumpUntil(tester, () => find.text('夜里听').evaluate().isNotEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(BiliAccountStore.logOut);
    BilibiliSdk.requestWith = null;
  });
}

import 'dart:async';

import 'package:flutter/material.dart';

import '../app/app_services.dart';
import '../screens/now_playing_page.dart';
import 'mini_player.dart';

/// The mini player as every page carries it at its bottom edge: tapping it
/// opens the full player, growing out of the card's own rectangle.
class DockedPlayer extends StatefulWidget {
  const DockedPlayer({super.key});

  @override
  State<DockedPlayer> createState() => _DockedPlayerState();
}

class _DockedPlayerState extends State<DockedPlayer> {
  final GlobalKey _key = GlobalKey();

  void _open() {
    FocusManager.instance.primaryFocus?.unfocus();
    final box = _key.currentContext?.findRenderObject() as RenderBox?;
    Rect? rect;
    if (box != null && box.attached && box.hasSize) {
      final raw = box.localToGlobal(Offset.zero) & box.size;
      final inset = MediaQuery.paddingOf(context).bottom;
      final deflated = MiniPlayer.cardPadding(inset).deflateRect(raw);
      rect = deflated.width > 0 && deflated.height > 0 ? deflated : raw;
    }
    unawaited(NowPlayingPage.open(context, from: rect));
  }

  @override
  Widget build(BuildContext context) {
    return KeyedSubtree(
      key: _key,
      child: MiniPlayer(
        handler: AppServices.instance.handler,
        onTap: _open,
      ),
    );
  }
}

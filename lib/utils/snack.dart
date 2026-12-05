import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/motion.dart';

OverlayEntry? _activeToastEntry;
OverlayState? _activeToastOverlay;
Timer? _activeToastTimer;

void _removeActiveToast() {
  _activeToastTimer?.cancel();
  _activeToastTimer = null;
  final entry = _activeToastEntry;
  final overlay = _activeToastOverlay;
  _activeToastEntry = null;
  _activeToastOverlay = null;
  if (entry != null && overlay != null && overlay.mounted) {
    entry
      ..remove()
      ..dispose();
  }
}

/// The app's one toast: a small floating pill, the same everywhere.
void showAppSnackBar(
  ScaffoldMessengerState messenger, {
  required String message,
  Duration duration = const Duration(seconds: 2),
  String? actionLabel,
  VoidCallback? onAction,
}) {
  if (!messenger.mounted) return;
  messenger
    ..clearSnackBars()
    ..showSnackBar(SnackBar(
      content: Text(
        message,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        textAlign: actionLabel == null ? TextAlign.center : TextAlign.start,
        style: AppTypography.bodyMedium.copyWith(color: AppColors.textPrimary),
      ),
      action: actionLabel == null
          ? null
          : SnackBarAction(
              label: actionLabel,
              textColor: AppColors.accent,
              onPressed: onAction ?? () {},
            ),
      backgroundColor: AppColors.fieldFill,
      behavior: SnackBarBehavior.floating,
      elevation: 0,
      margin: const EdgeInsets.symmetric(horizontal: 48, vertical: 12),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      shape: const StadiumBorder(
        side: BorderSide(color: AppColors.hairline),
      ),
      duration: duration,
      persist: false,
    ));
}

/// Shows a floating pill toast above modal sheets and scrims via the root
/// [Overlay], falling back to [showAppSnackBar] when no root overlay exists.
void showAppToast(
  BuildContext context, {
  required String message,
  Duration duration = const Duration(seconds: 2),
}) {
  if (!context.mounted) return;
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger != null) {
      showAppSnackBar(messenger, message: message, duration: duration);
    }
    return;
  }

  _removeActiveToast();

  final visible = ValueNotifier<bool>(true);
  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (overlayContext) => Positioned.fill(
      child: IgnorePointer(
        child: _ToastPill(
          message: message,
          visible: visible,
          onHidden: () {
            if (identical(_activeToastEntry, entry)) _removeActiveToast();
          },
          onDispose: () {
            visible.dispose();
            if (!identical(_activeToastEntry, entry)) return;
            _activeToastTimer?.cancel();
            _activeToastTimer = null;
            _activeToastEntry = null;
            _activeToastOverlay = null;
          },
        ),
      ),
    ),
  );
  _activeToastEntry = entry;
  _activeToastOverlay = overlay;
  overlay.insert(entry);
  _activeToastTimer = Timer(duration, () {
    if (!identical(_activeToastEntry, entry)) return;
    _activeToastTimer = null;
    visible.value = false;
  });
}

class _ToastPill extends StatefulWidget {
  final String message;
  final ValueNotifier<bool> visible;
  final VoidCallback onHidden;
  final VoidCallback onDispose;

  const _ToastPill({
    required this.message,
    required this.visible,
    required this.onHidden,
    required this.onDispose,
  });

  @override
  State<_ToastPill> createState() => _ToastPillState();
}

class _ToastPillState extends State<_ToastPill>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AppMotion.fast,
    reverseDuration: AppMotion.instant,
  );
  late final CurvedAnimation _opacity = CurvedAnimation(
    parent: _controller,
    curve: AppMotion.standard,
    reverseCurve: AppMotion.standardReverse,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: const Offset(0, 0.25),
    end: Offset.zero,
  ).animate(_opacity);
  bool _started = false;

  @override
  void initState() {
    super.initState();
    widget.visible.addListener(_onVisibilityChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (AppMotion.reduceMotionOf(context)) {
      _controller.value = 1.0;
    } else {
      _controller.forward();
    }
  }

  void _onVisibilityChanged() {
    if (!mounted || widget.visible.value) return;
    if (AppMotion.reduceMotionOf(context)) {
      widget.onHidden();
    } else {
      _controller.reverse().whenComplete(() {
        if (mounted) widget.onHidden();
      });
    }
  }

  @override
  void dispose() {
    widget.visible.removeListener(_onVisibilityChanged);
    _opacity.dispose();
    _controller.dispose();
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.maybeViewInsetsOf(context)?.bottom ?? 0.0;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 48, vertical: 12),
          child: Align(
            alignment: Alignment.bottomCenter,
            child: FadeTransition(
              opacity: _opacity,
              child: SlideTransition(
                position: _slide,
                child: Material(
                  color: AppColors.fieldFill,
                  shape: const StadiumBorder(
                    side: BorderSide(color: AppColors.hairline),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 18, vertical: 12),
                    child: Text(
                      widget.message,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: AppTypography.bodyMedium
                          .copyWith(color: AppColors.textPrimary),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

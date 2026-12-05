import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/motion.dart';

/// Opens the app's one kind of bottom sheet: rounded, elevated surface with a
/// grab handle. Content sizes itself; pass [expand] for a tall, scrollable
/// sheet (queue, downloads, lyrics).
Future<T?> showAppSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool expand = false,
}) {
  final reduceMotion = AppMotion.reduceMotionOf(context);
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    clipBehavior: Clip.antiAlias,
    backgroundColor: AppColors.backgroundElevated,
    sheetAnimationStyle: AnimationStyle(
      duration: reduceMotion ? Duration.zero : AppMotion.base,
      reverseDuration: reduceMotion ? Duration.zero : AppMotion.fast,
      curve: AppMotion.standard,
      reverseCurve: AppMotion.standardReverse,
    ),
    builder: (context) {
      final body = Column(
        mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _Handle(),
          if (expand)
            Expanded(child: builder(context))
          else
            // Bounded and scrollable: in a short window (landscape, split
            // screen, the keyboard up) the content no longer runs off it.
            Flexible(child: SingleChildScrollView(child: builder(context))),
        ],
      );
      return Padding(
        // Sheets with a text field rise with the keyboard.
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SafeArea(
          top: false,
          child: expand
              ? FractionallySizedBox(heightFactor: 0.82, child: body)
              : body,
        ),
      );
    },
  );
}

class _Handle extends StatelessWidget {
  const _Handle();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        margin: const EdgeInsets.only(top: 8, bottom: 6),
        width: 36,
        height: 4,
        decoration: BoxDecoration(
          color: AppColors.white24,
          borderRadius: BorderRadius.circular(2),
        ),
      ),
    );
  }
}

/// A sheet's title line, with an optional control on the right.
class SheetTitle extends StatelessWidget {
  final String title;
  final String? detail;
  final Widget? trailing;

  const SheetTitle(this.title, {super.key, this.detail, this.trailing});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 8, 4),
      child: SizedBox(
        // Room for a 48 pt control on the right.
        height: 48,
        child: Row(
          children: [
            if (detail != null)
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    const gap = 10.0;
                    final maxW = constraints.maxWidth;
                    if (maxW <= gap) return const SizedBox.shrink();
                    final baseStyle = DefaultTextStyle.of(context).style;
                    final scaler = MediaQuery.textScalerOf(context);
                    final dir = Directionality.of(context);
                    final detailStyle =
                        AppTypography.caption.copyWith(fontSize: 13);
                    double measure(String text, TextStyle style) {
                      final painter = TextPainter(
                        text: TextSpan(
                          text: text,
                          style: baseStyle.merge(style),
                        ),
                        maxLines: 1,
                        textDirection: dir,
                        textScaler: scaler,
                      )..layout();
                      final w = painter.width;
                      painter.dispose();
                      return w;
                    }

                    final titleW = measure(title, AppTypography.title);
                    final detailW = measure(detail!, detailStyle);
                    final budget = maxW - gap;
                    final titleChild = Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.title,
                    );
                    final detailChild = Text(
                      detail!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: detailStyle,
                    );
                    if (titleW + detailW <= budget || titleW <= budget * 0.6) {
                      return Row(
                        children: [
                          titleChild,
                          const SizedBox(width: gap),
                          Expanded(child: detailChild),
                        ],
                      );
                    }
                    if (detailW <= budget * 0.4) {
                      return Row(
                        children: [
                          Expanded(child: titleChild),
                          const SizedBox(width: gap),
                          detailChild,
                        ],
                      );
                    }
                    return Row(
                      children: [
                        Expanded(flex: 3, child: titleChild),
                        const SizedBox(width: gap),
                        Expanded(flex: 2, child: detailChild),
                      ],
                    );
                  },
                ),
              )
            else
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.title,
                ),
              ),
            if (trailing != null) trailing!,
            const SizedBox(width: 4),
          ],
        ),
      ),
    );
  }
}

/// One tappable line in a sheet: icon, label, optional trailing widget.
class SheetAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final Color? color;
  final Widget? trailing;

  const SheetAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.color,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final tint = color ?? AppColors.textPrimary;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: SizedBox(
            height: 52,
            child: Row(
              children: [
                Icon(icon, size: 23, color: color ?? AppColors.textSecondary),
                const SizedBox(width: 16),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.body.copyWith(color: tint),
                  ),
                ),
                if (trailing != null) trailing!,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The filled, full-width button that ends a form or leads a sheet.
class PrimaryButton extends StatefulWidget {
  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;

  /// Quieter fill, for the second of two side-by-side buttons.
  final bool secondary;

  /// 0..1 fills the button from the left (a download in flight).
  final double? progress;

  const PrimaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.secondary = false,
    this.progress,
  });

  @override
  State<PrimaryButton> createState() => _PrimaryButtonState();
}

class _PrimaryButtonState extends State<PrimaryButton> {
  bool _pressed = false;

  @override
  void didUpdateWidget(covariant PrimaryButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.onPressed == null) _pressed = false;
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null || widget.progress != null;
    final lightFill = !widget.secondary && widget.progress == null;
    final foreground = !lightFill
        ? (enabled ? AppColors.textPrimary : AppColors.textFaint)
        : AppColors.background;
    final fill = !lightFill
        ? AppColors.white10
        : (enabled ? AppColors.textPrimary : AppColors.white24);
    final instant = AppMotion.durationOf(context, AppMotion.instant);
    final reduceMotion = AppMotion.reduceMotionOf(context);
    final pressed = widget.onPressed != null && _pressed;

    return AnimatedScale(
      scale: !reduceMotion && pressed ? 0.98 : 1.0,
      duration: instant,
      curve: AppMotion.standard,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.pill),
        child: Stack(
          children: [
            Positioned.fill(child: ColoredBox(color: fill)),
            if (widget.progress != null)
              Positioned.fill(
                child: AnimatedFractionallySizedBox(
                  duration: AppMotion.durationOf(context, AppMotion.fast),
                  curve: AppMotion.standard,
                  alignment: Alignment.centerLeft,
                  widthFactor: widget.progress!.clamp(0.0, 1.0),
                  child: const ColoredBox(color: AppColors.accent50),
                ),
              ),
            Material(
              type: MaterialType.transparency,
              child: InkWell(
                customBorder: const StadiumBorder(),
                highlightColor:
                    lightFill ? AppColors.black08 : AppColors.white10,
                splashColor: lightFill ? AppColors.black12 : AppColors.white12,
                onHighlightChanged: (v) {
                  if (_pressed != v) setState(() => _pressed = v);
                },
                onTap: widget.onPressed,
                child: SizedBox(
                  height: 48,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (widget.icon != null) ...[
                          Icon(widget.icon, color: foreground, size: 22),
                          const SizedBox(width: 6),
                        ],
                        Flexible(
                          child: Text(
                            widget.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.body.copyWith(
                              fontWeight: FontWeight.w600,
                              color: foreground,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Asks for one line of text. Returns the trimmed value, or null if
/// cancelled or left empty.
Future<String?> promptForText(
  BuildContext context, {
  required String title,
  required String confirm,
  String initial = '',
}) async {
  final value = await showDialog<String>(
    context: context,
    builder: (_) =>
        _TextPrompt(title: title, confirm: confirm, initial: initial),
  );
  final trimmed = value?.trim() ?? '';
  return trimmed.isEmpty ? null : trimmed;
}

class _TextPrompt extends StatefulWidget {
  final String title;
  final String confirm;
  final String initial;

  const _TextPrompt({
    required this.title,
    required this.confirm,
    required this.initial,
  });

  @override
  State<_TextPrompt> createState() => _TextPromptState();
}

class _TextPromptState extends State<_TextPrompt> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        style: AppTypography.body,
        onSubmitted: (value) => Navigator.pop(context, value),
        // The same rounded, filled field as everywhere else.
        decoration: InputDecoration(
          isDense: true,
          filled: true,
          fillColor: AppColors.fieldFill,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(AppRadius.md),
            borderSide: BorderSide.none,
          ),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: Text(widget.confirm,
              style: const TextStyle(color: AppColors.accent)),
        ),
      ],
    );
  }
}

/// Asks before something destructive. True when confirmed.
Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  required String confirm,
  String? message,
}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: message == null ? null : Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(confirm, style: const TextStyle(color: AppColors.danger)),
        ),
      ],
    ),
  );
  return ok == true;
}

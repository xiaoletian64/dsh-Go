import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../theme/theme.dart';
import 'app_dialog.dart';

/// Asks one thing and resolves true on [action]; 取消, back and the barrier mean no.
///
/// [title] is the question, [body] the consequence in a sentence (none when the title says it
/// all), [action] the verb itself (「删除」), never 「确定」. [danger] colours what can't be undone.
/// What widens the AI's reach asks with `confirmRisk` instead.
Future<bool> showConfirm(
  BuildContext context, {
  required String title,
  String? body,
  required String action,
  String? cancel,
  bool danger = false,
  bool barrierDismissible = true,
}) async =>
    await showAppDialog<bool>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (_) => ConfirmDialog(title: title, body: body, action: action, cancel: cancel, danger: danger),
    ) ??
    false;

/// The dialog of [showConfirm]; pops true or false. [content] goes under the words, for the rare
/// question that needs a choice of its own.
class ConfirmDialog extends StatelessWidget {
  const ConfirmDialog({
    super.key,
    required this.title,
    this.body,
    this.content,
    required this.action,
    this.cancel,
    this.danger = false,
  });

  final String title;
  final String? body;
  final Widget? content;
  final String action;
  final String? cancel;
  final bool danger;

  static const maxWidth = 320.0, _inset = 20.0, _gap = 10.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), scheme = theme.colorScheme, colors = DshColors.of(context);
    final no = cancel ?? context.l10n.commonCancel;
    const size = Size.fromHeight(46), padding = EdgeInsets.symmetric(horizontal: 12, vertical: 10);
    final keys = [
      FilledButton(
        style: FilledButton.styleFrom(
          minimumSize: size,
          padding: padding,
          foregroundColor: scheme.onSurface,
          backgroundColor: scheme.onSurface.withValues(alpha: 0.06),
        ),
        onPressed: () => Navigator.pop(context, false),
        child: Text(no, textAlign: TextAlign.center),
      ),
      FilledButton(
        style: FilledButton.styleFrom(
          minimumSize: size,
          padding: padding,
          backgroundColor: danger ? colors.danger : null,
          foregroundColor: danger ? colors.onDanger : null,
        ),
        onPressed: () => Navigator.pop(context, true),
        child: Text(action, textAlign: TextAlign.center),
      ),
    ];
    return Dialog(
      backgroundColor: Colors.transparent,
      shape: const RoundedRectangleBorder(),
      constraints: const BoxConstraints(minWidth: 280, maxWidth: maxWidth),
      child: SlidingGlass(
        motion: ModalRoute.of(context)!.animation!,
        tier: GlassTier.sheet,
        borderRadius: AppShape.radiusXl,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(_inset, 24, _inset, _inset),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Semantics(
                        namesRoute: true,
                        header: true,
                        child: Text(
                          title,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (body case final body?) ...[
                        const SizedBox(height: 8),
                        Text(
                          body,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                      if (content case final content?) ...[const SizedBox(height: 16), content],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: _inset),
              LayoutBuilder(
                builder: (context, box) {
                  // Side by side and equally wide; one above the other, the action first, where a label needs more.
                  final room = (box.maxWidth - _gap) / 2 - padding.horizontal;
                  final widest = math.max(_width(context, no), _width(context, action));
                  return widest <= room
                      ? Row(
                          spacing: _gap,
                          children: [for (final key in keys) Expanded(child: key)],
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 8,
                          children: keys.reversed.toList(),
                        );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  static double _width(BuildContext context, String label) {
    final painter = TextPainter(
      text: TextSpan(text: label, style: Theme.of(context).textTheme.labelLarge),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width.ceilToDouble();
  }
}

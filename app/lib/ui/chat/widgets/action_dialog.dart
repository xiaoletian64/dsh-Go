import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../common/confirm_dialog.dart' show ConfirmDialog;
import '../../theme/theme.dart';

/// [ConfirmDialog]'s look where its yes / no is not enough: one key only ([cancel] false), a field or an
/// option in [content], or an action that can go dead while the question is up ([onAction] null).
class ActionDialog extends StatelessWidget {
  const ActionDialog({
    super.key,
    this.title,
    this.body,
    this.content,
    required this.action,
    required this.onAction,
    this.actionKey,
    this.cancel = true,
    this.danger = false,
  });

  final String? title;
  final String? body;
  final Widget? content;
  final String action;
  final VoidCallback? onAction;
  final Key? actionKey;

  /// Offers 取消, which pops with no result.
  final bool cancel;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), scheme = theme.colorScheme, colors = DshColors.of(context);
    const size = Size.fromHeight(46), padding = EdgeInsets.symmetric(horizontal: 12, vertical: 10);
    final title = this.title, body = this.body, content = this.content;
    return Dialog(
      constraints: const BoxConstraints(minWidth: 280, maxWidth: ConfirmDialog.maxWidth),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (title != null)
                      Semantics(
                        namesRoute: true,
                        header: true,
                        child: Text(
                          title,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                    if (body != null && body.isNotEmpty) ...[
                      if (title != null) const SizedBox(height: 8),
                      Text(
                        body,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                    if (content != null) ...[const SizedBox(height: 16), content],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 20),
            Row(
              spacing: 10,
              children: [
                if (cancel)
                  Expanded(
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        minimumSize: size,
                        padding: padding,
                        foregroundColor: scheme.onSurface,
                        backgroundColor: scheme.onSurface.withValues(alpha: 0.06),
                      ),
                      onPressed: () => Navigator.pop(context),
                      child: Text(context.l10n.commonCancel, textAlign: TextAlign.center),
                    ),
                  ),
                Expanded(
                  child: FilledButton(
                    key: actionKey,
                    style: FilledButton.styleFrom(
                      minimumSize: size,
                      padding: padding,
                      backgroundColor: danger ? colors.danger : null,
                      foregroundColor: danger ? colors.onDanger : null,
                    ),
                    onPressed: onAction,
                    child: Text(action, textAlign: TextAlign.center),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

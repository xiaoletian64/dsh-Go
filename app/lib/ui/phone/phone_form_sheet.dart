import 'package:flutter/material.dart';

import '../common/app_sheet.dart';
import '../common/discard_guard.dart';
import '../theme/theme.dart';

/// A short form in a sheet (a pairing code, a port, a package name): one hint, the fields and one
/// full-width key above the keyboard. Closing it with something typed asks first.
class PhoneFormSheet extends StatelessWidget {
  const PhoneFormSheet({
    super.key,
    required this.title,
    this.hint,
    required this.fields,
    required this.children,
    required this.action,
    this.actionKey,
    required this.onSubmit,
  });

  final String title;
  final String? hint;

  /// What was typed; anything in them counts as unsaved.
  final List<TextEditingController> fields;
  final List<Widget> children;
  final String action;
  final Key? actionKey;

  /// Null while the input can't be used.
  final VoidCallback? onSubmit;

  @override
  Widget build(BuildContext context) => DiscardGuard(
    listenable: Listenable.merge(fields),
    isDirty: () => fields.any((field) => field.text.trim().isNotEmpty),
    child: SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetHeader(title),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: kSheetGutter),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12,
                  children: [
                    if (hint case final hint?)
                      Text(
                        hint,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: DshColors.of(context).textTertiary),
                      ),
                    ...children,
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 20, kSheetGutter, 12),
              child: FilledButton(
                key: actionKey,
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: onSubmit,
                child: Text(action),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// A few paragraphs to read: what something does with your data, or how to set it up.
class PhoneTextSheet extends StatelessWidget {
  const PhoneTextSheet({super.key, required this.title, required this.paragraphs});

  final String title;
  final List<String> paragraphs;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.6);
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHeader(title),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [for (final text in paragraphs) Text(text, style: style)],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

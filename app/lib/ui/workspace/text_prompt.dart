// A one-field dialog (rename, new folder, new group, type a path) that owns
// its controller, so the field survives the dialog's exit animation.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../common/app_dialog.dart';
import '../theme/theme.dart';

/// Asks for one line of text; resolves to it trimmed, or null when
/// cancelled. [validate] returns why the text can't be used (shown under
/// the field), or null.
Future<String?> showTextPrompt(
  BuildContext context, {
  required String title,
  String initial = '',
  String? hint,
  String? caption,
  String? confirm,
  int? maxLength,
  bool mono = false,
  bool obscure = false,
  TextInputType? keyboardType,
  String? Function(String text)? validate,
  void Function(ModalRoute<Object?> route, Route<dynamic>? nextRoute)? onRouteChanged,
}) {
  final l10n = context.l10n;
  return showAppDialog<String>(
    context: context,
    onRouteChanged: onRouteChanged,
    builder: (_) => _TextPrompt(
      title: title,
      initial: initial,
      hint: hint,
      caption: caption,
      confirm: confirm ?? l10n.commonSave,
      maxLength: maxLength,
      mono: mono,
      obscure: obscure,
      keyboardType: keyboardType,
      validate: validate,
    ),
  );
}

class _TextPrompt extends StatefulWidget {
  const _TextPrompt({
    required this.title,
    required this.initial,
    required this.confirm,
    required this.mono,
    this.obscure = false,
    this.hint,
    this.caption,
    this.maxLength,
    this.keyboardType,
    this.validate,
  });

  final String title;
  final String initial;
  final String? hint;
  final String? caption;
  final String confirm;
  final int? maxLength;
  final bool mono;
  final bool obscure;
  final TextInputType? keyboardType;
  final String? Function(String text)? validate;

  @override
  State<_TextPrompt> createState() => _TextPromptState();
}

class _TextPromptState extends State<_TextPrompt> {
  late final _controller = TextEditingController(text: widget.initial);
  String? _problem;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _controller.text.trim();
    final problem = widget.validate?.call(text);
    if (problem != null) return setState(() => _problem = problem);
    Navigator.pop(context, text);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final field = TextField(
      controller: _controller,
      autofocus: true,
      obscureText: widget.obscure,
      autocorrect: !widget.mono && !widget.obscure,
      enableSuggestions: !widget.mono && !widget.obscure,
      maxLength: widget.maxLength,
      keyboardType: widget.keyboardType,
      style: widget.mono ? AppType.mono(size: 14) : null,
      decoration: InputDecoration(hintText: widget.hint, counterText: '', errorText: _problem),
      onChanged: (_) {
        if (_problem != null) setState(() => _problem = null);
      },
      onSubmitted: (_) => _submit(),
    );
    const size = Size.fromHeight(46), padding = EdgeInsets.symmetric(horizontal: 12, vertical: 10);
    return AlertDialog(
      scrollable: widget.caption != null,
      title: Text(widget.title, textAlign: TextAlign.center, style: theme.textTheme.titleMedium),
      titlePadding: const EdgeInsets.fromLTRB(20, 24, 20, 16),
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
      actionsPadding: const EdgeInsets.all(20),
      content: widget.caption == null
          ? field
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  widget.caption!,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                ),
                const SizedBox(height: 12),
                field,
              ],
            ),
      // The pair of keys every ConfirmDialog ends with.
      actions: [
        Row(
          spacing: 10,
          children: [
            Expanded(
              child: TextButton(
                style: TextButton.styleFrom(
                  minimumSize: size,
                  padding: padding,
                  foregroundColor: theme.colorScheme.onSurface,
                  backgroundColor: theme.colorScheme.onSurface.withValues(alpha: 0.06),
                ),
                onPressed: () => Navigator.pop(context),
                child: Text(l10n.commonCancel, textAlign: TextAlign.center),
              ),
            ),
            Expanded(
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: size, padding: padding),
                onPressed: _submit,
                child: Text(widget.confirm, textAlign: TextAlign.center),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

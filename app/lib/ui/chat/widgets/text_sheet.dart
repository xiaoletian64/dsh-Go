import 'package:flutter/material.dart';

import '../../common/app_sheet.dart';
import '../../common/discard_guard.dart';
import '../../theme/theme.dart';

/// A few lines of text in a sheet: [title], what it is [about], a roomy field and one key. Resolves to the
/// text as typed, or null; typed text is asked about before the sheet closes.
///
/// [canSubmit] decides when the key wakes (default: always). [below] sits under the field.
Future<String?> showTextSheet(
  BuildContext context, {
  required String title,
  required String action,
  String? about,
  String initial = '',
  String? hint,
  IconData? icon,
  bool Function(String text)? canSubmit,
  Widget? below,
}) => showAppSheet<String>(
  context,
  isScrollControlled: true,
  builder: (_) => _TextSheet(
    title: title,
    action: action,
    about: about,
    initial: initial,
    hint: hint,
    icon: icon,
    canSubmit: canSubmit,
    below: below,
  ),
);

class _TextSheet extends StatefulWidget {
  const _TextSheet({
    required this.title,
    required this.action,
    required this.initial,
    this.about,
    this.hint,
    this.icon,
    this.canSubmit,
    this.below,
  });

  final String title;
  final String action;
  final String initial;
  final String? about;
  final String? hint;
  final IconData? icon;
  final bool Function(String text)? canSubmit;
  final Widget? below;

  @override
  State<_TextSheet> createState() => _TextSheetState();
}

class _TextSheetState extends State<_TextSheet> {
  late final _text = TextEditingController(text: widget.initial)
    ..selection = TextSelection.collapsed(offset: widget.initial.length);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DiscardGuard(
      listenable: _text,
      isDirty: () => _text.text.trim() != widget.initial.trim(),
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetHeader(widget.title),
              if (widget.about case final about?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 10),
                  child: Text(
                    about,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                  ),
                ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: kSheetGutter),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: _text,
                        autofocus: true,
                        minLines: 3,
                        maxLines: 8,
                        keyboardType: TextInputType.multiline,
                        textInputAction: TextInputAction.newline,
                        decoration: InputDecoration(
                          hintText: widget.hint,
                          filled: true,
                          fillColor: theme.colorScheme.onSurface.withValues(alpha: 0.04),
                          border: const OutlineInputBorder(
                            borderRadius: AppShape.radiusMd,
                            borderSide: BorderSide.none,
                          ),
                          enabledBorder: const OutlineInputBorder(
                            borderRadius: AppShape.radiusMd,
                            borderSide: BorderSide.none,
                          ),
                          contentPadding: const EdgeInsets.all(14),
                        ),
                      ),
                      if (widget.below case final below?) ...[const SizedBox(height: 10), below],
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(kSheetGutter, 12, kSheetGutter, 16),
                child: ValueListenableBuilder(
                  valueListenable: _text,
                  builder: (context, value, _) => FilledButton.icon(
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
                    onPressed: widget.canSubmit?.call(value.text) ?? true
                        ? () => Navigator.pop(context, _text.text)
                        : null,
                    icon: widget.icon == null ? null : Icon(widget.icon, size: 18),
                    label: Text(widget.action),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

import 'package:flutter/material.dart';

import '../common/app_sheet.dart';
import '../common/discard_guard.dart';
import '../engine_settings/field_sheets.dart' show FieldSheetFrame, SheetActions;

/// Asks for one piece of text in a sheet; null when it is put away.
Future<String?> askTavernText(
  BuildContext context, {
  required String title,
  required String action,
  required String hint,
  required Key fieldKey,
  required Key actionKey,
  String initial = '',
  int maxLines = 1,
  TextInputType? keyboardType,
}) => showAppSheet<String>(
  context,
  isScrollControlled: true,
  builder: (_) => _TextSheet(
    title: title,
    action: action,
    hint: hint,
    fieldKey: fieldKey,
    actionKey: actionKey,
    initial: initial,
    maxLines: maxLines,
    keyboardType: keyboardType,
  ),
);

/// Owns its field, so it is let go with the route.
class _TextSheet extends StatefulWidget {
  const _TextSheet({
    required this.title,
    required this.action,
    required this.hint,
    required this.fieldKey,
    required this.actionKey,
    required this.initial,
    required this.maxLines,
    required this.keyboardType,
  });

  final String title;
  final String action;
  final String hint;
  final Key fieldKey;
  final Key actionKey;
  final String initial;
  final int maxLines;
  final TextInputType? keyboardType;

  @override
  State<_TextSheet> createState() => _TextSheetState();
}

class _TextSheetState extends State<_TextSheet> {
  late final _field = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  void _done() => Navigator.of(context).pop(_field.text);

  @override
  Widget build(BuildContext context) => DiscardGuard(
    listenable: _field,
    isDirty: () => _field.text != widget.initial,
    child: FieldSheetFrame(
      title: widget.title,
      actions: ValueListenableBuilder(
        valueListenable: _field,
        builder: (context, value, _) => SheetActions(
          primary: FilledButton(
            key: widget.actionKey,
            onPressed: value.text.trim().isEmpty ? null : _done,
            child: Text(widget.action),
          ),
        ),
      ),
      children: [
        TextField(
          key: widget.fieldKey,
          controller: _field,
          autofocus: true,
          minLines: 1,
          maxLines: widget.maxLines,
          keyboardType: widget.keyboardType,
          decoration: InputDecoration(hintText: widget.hint),
          onSubmitted: widget.maxLines == 1 ? (_) => _done() : null,
        ),
      ],
    ),
  );
}

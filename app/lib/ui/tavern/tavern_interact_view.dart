// A card script's UI request shown by the app itself (tavern_interact.dart):
// /input, /buttons and /popup as the app's own sheets, /echo as its notice,
// /setinput into the composer. Nothing of it is drawn in the card's page.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../tavern/tavern_interact.dart';
import '../chat/render/markdown_body.dart';
import '../common/app_sheet.dart';
import '../common/discard_guard.dart';
import '../common/sheet_title_bar.dart';
import '../engine_settings/field_sheets.dart' show SheetActions;
import '../theme/app_icons.dart';

/// Shows [kind]'s request with [fields] and answers it once.
///
/// input: the words written (submitted, '' too), or 取消 (cancelled), or put
/// aside (dismissed). buttons: the button tapped, by its place and label as
/// given (blank and repeated labels stay as they are). popup: its OK, or put
/// aside. echo: shown as the app's notice and answered with its words at once,
/// or when it goes if [TavernInteractFields.awaitDismissal] (dismissed when
/// the person put it away). setInput: [onSetInput] sets the composer and the
/// words are the answer; with nowhere to put them, cancelled.
///
/// [withdraw] completing (the script stopped, its page gone) closes what is
/// still open and answers cancelled: nobody's answer is made up.
Future<TavernInteractAnswer> showTavernInteract(
  BuildContext context,
  TavernInteractKind kind,
  Map<String, Object?> fields, {
  Future<void>? withdraw,
  ValueChanged<String>? onSetInput,
}) async {
  final f = TavernInteractFields.of(kind, fields);
  switch (kind) {
    case TavernInteractKind.setInput:
      if (onSetInput == null) return const TavernInteractAnswer(TavernInteractStatus.cancelled);
      onSetInput(f.text);
      return TavernInteractAnswer(TavernInteractStatus.submitted, text: f.text);
    case TavernInteractKind.echo:
      return _echo(context, f, withdraw);
    case TavernInteractKind.input || TavernInteractKind.buttons || TavernInteractKind.popup:
      return _dialog(context, kind, f, withdraw);
  }
}

/// The request's words: Markdown when asked for, else as they read.
Widget _words(TavernInteractFields f, {TextStyle? style}) =>
    f.markdown ? MarkdownBody(text: f.shown, selectable: true) : SelectableText(f.shown, style: style);

Future<TavernInteractAnswer> _dialog(
  BuildContext context,
  TavernInteractKind kind,
  TavernInteractFields f,
  Future<void>? withdraw,
) async {
  BuildContext? open;
  var withdrawn = false;
  void close() {
    final at = open;
    if (at == null || !at.mounted) return;
    final route = ModalRoute.of(at);
    if (route == null || !route.isActive) return;
    final navigator = Navigator.of(at);
    if (route.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  }

  unawaited(
    withdraw?.then((_) {
      withdrawn = true;
      close();
    }),
  );
  final answer = await showAppSheet<TavernInteractAnswer>(
    context,
    isScrollControlled: true,
    builder: (dialog) {
      final first = open == null;
      open = dialog;
      // Taken back before it was even drawn: it goes once it is.
      if (first && withdrawn) WidgetsBinding.instance.addPostFrameCallback((_) => close());
      return switch (kind) {
        TavernInteractKind.input => _InputSheet(fields: f),
        TavernInteractKind.buttons => _ButtonsSheet(fields: f),
        _ => _PopupSheet(fields: f),
      };
    },
  );
  if (withdrawn) return const TavernInteractAnswer(TavernInteractStatus.cancelled);
  return answer ?? const TavernInteractAnswer(TavernInteractStatus.dismissed);
}

/// The request's sheet: its title, its words, then [below] and the keys; a large one takes at
/// least half the window.
class _Frame extends StatelessWidget {
  const _Frame({super.key, required this.fields, this.below = const [], required this.keys});

  final TavernInteractFields fields;
  final List<Widget> below;
  final Widget keys;

  @override
  Widget build(BuildContext context) {
    final f = fields;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (f.title case final title?) SheetTitleBar(title, maxLines: null),
            Flexible(
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: f.large ? MediaQuery.sizeOf(context).height * 0.5 : 0),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: kSheetGutter),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [if (f.shown.isNotEmpty) _words(f), ...below],
                  ),
                ),
              ),
            ),
            Padding(padding: const EdgeInsets.fromLTRB(kSheetGutter, 16, kSheetGutter, 12), child: keys),
          ],
        ),
      ),
    );
  }
}

class _InputSheet extends StatefulWidget {
  const _InputSheet({required this.fields});

  final TavernInteractFields fields;

  @override
  State<_InputSheet> createState() => _InputSheetState();
}

class _InputSheetState extends State<_InputSheet> {
  late final _field = TextEditingController(text: widget.fields.defaultValue);

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  void _submit() => Navigator.of(context).pop(TavernInteractAnswer(TavernInteractStatus.submitted, text: _field.text));

  @override
  Widget build(BuildContext context) {
    final f = widget.fields;
    final l10n = context.l10n;
    final rows = f.large ? f.rows.clamp(8, 20) : f.rows.clamp(1, 12);
    return DiscardGuard(
      listenable: _field,
      isDirty: () => _field.text != f.defaultValue,
      child: _Frame(
        key: const ValueKey('tavern-interact-input'),
        fields: f,
        below: [
          if (f.shown.isNotEmpty) const SizedBox(height: 12),
          TextField(
            key: const ValueKey('tavern-interact-field'),
            controller: _field,
            autofocus: true,
            minLines: rows,
            maxLines: rows == 1 ? 1 : rows + 4,
            textInputAction: rows == 1 ? TextInputAction.done : TextInputAction.newline,
            onSubmitted: rows == 1 ? (_) => _submit() : null,
          ),
        ],
        keys: SheetActions(
          secondary: OutlinedButton(
            key: const ValueKey('tavern-interact-cancel'),
            onPressed: () => Navigator.of(context).pop(const TavernInteractAnswer(TavernInteractStatus.cancelled)),
            child: Text(l10n.commonCancel),
          ),
          primary: FilledButton(
            key: const ValueKey('tavern-interact-ok'),
            onPressed: _submit,
            child: Text(f.okButton ?? l10n.commonConfirm),
          ),
        ),
      ),
    );
  }
}

class _ButtonsSheet extends StatelessWidget {
  const _ButtonsSheet({required this.fields});

  final TavernInteractFields fields;

  @override
  Widget build(BuildContext context) => _Frame(
    key: const ValueKey('tavern-interact-buttons'),
    fields: fields,
    below: [
      if (fields.shown.isNotEmpty) const SizedBox(height: 16),
      for (final (i, label) in fields.buttonLabels.indexed) ...[
        if (i > 0) const SizedBox(height: 8),
        FilledButton.tonal(
          key: ValueKey('tavern-interact-button-$i'),
          // A blank label keeps its place: a button as tall as the others.
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(SheetActions.height)),
          onPressed: () =>
              Navigator.of(context)
                  .pop(TavernInteractAnswer(TavernInteractStatus.submitted, buttonIndex: i, label: label)),
          child: Text(label, textAlign: TextAlign.center),
        ),
      ],
    ],
    keys: TextButton(
      key: const ValueKey('tavern-interact-cancel'),
      style: TextButton.styleFrom(minimumSize: const Size.fromHeight(SheetActions.height)),
      onPressed: () => Navigator.of(context).pop(const TavernInteractAnswer(TavernInteractStatus.cancelled)),
      child: Text(context.l10n.commonCancel),
    ),
  );
}

class _PopupSheet extends StatelessWidget {
  const _PopupSheet({required this.fields});

  final TavernInteractFields fields;

  @override
  Widget build(BuildContext context) => _Frame(
    key: const ValueKey('tavern-interact-popup'),
    fields: fields,
    keys: SheetActions(
      primary: FilledButton(
        key: const ValueKey('tavern-interact-ok'),
        onPressed: () => Navigator.of(context).pop(const TavernInteractAnswer(TavernInteractStatus.submitted)),
        child: Text(fields.okButton ?? context.l10n.commonConfirm),
      ),
    ),
  );
}

/// /echo: the app's notice, its title over its words, marked by how much it
/// matters; a tap puts it away.
Future<TavernInteractAnswer> _echo(BuildContext context, TavernInteractFields f, Future<void>? withdraw) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final text = f.shown;
  if (messenger == null) return const TavernInteractAnswer(TavernInteractStatus.cancelled);
  final icon = switch (f.severity) {
    'error' => AppIcons.error,
    'warning' => AppIcons.warning,
    'success' => AppIcons.success,
    _ => AppIcons.info,
  };
  final serious = f.severity == 'error' || f.severity == 'warning';
  final bar = messenger.showSnackBar(
    SnackBar(
      key: const ValueKey('tavern-interact-echo'),
      duration: Duration(milliseconds: (2500 + text.runes.length * 50).clamp(serious ? 5000 : 3000, 9000)),
      content: Builder(
        builder: (bar) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => ScaffoldMessenger.of(bar).hideCurrentSnackBar(reason: SnackBarClosedReason.dismiss),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 18, color: Theme.of(bar).colorScheme.onSurface),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (f.title != null) Text(f.title!, style: const TextStyle(fontWeight: FontWeight.w600)),
                    if (text.isNotEmpty) f.markdown ? MarkdownBody(text: text, selectable: false) : Text(text),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  if (!f.awaitDismissal) return TavernInteractAnswer(TavernInteractStatus.submitted, text: text);
  // Withdrawn while up: it stays shown, only nobody waits for it now.
  final reason = await Future.any<SnackBarClosedReason?>([
    bar.closed,
    if (withdraw != null) withdraw.then((_) => null),
  ]);
  if (reason == null) return const TavernInteractAnswer(TavernInteractStatus.cancelled);
  return TavernInteractAnswer(
    reason == SnackBarClosedReason.dismiss || reason == SnackBarClosedReason.swipe
        ? TavernInteractStatus.dismissed
        : TavernInteractStatus.submitted,
    text: text,
  );
}

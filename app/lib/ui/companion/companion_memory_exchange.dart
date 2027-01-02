import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../common/app_sheet.dart';
import '../common/discard_guard.dart';
import '../common/sheet_title_bar.dart';
import '../providers/provider_widgets.dart' show FormFieldBlock;
import '../settings/settings_widgets.dart';
import '../theme/app_icons.dart';
import '../theme/typography.dart';
import 'companion_form_sheet.dart';

/// Transfer only text, never row identities, evidence, or instructions to
/// overwrite a memory. Every imported line still goes through the editor.
List<String> _lines(String input, List<MemoryRow> Function() readCards) {
  final Object? data;
  try {
    data = jsonDecode(input);
  } on FormatException {
    return const [];
  }
  final entries = switch (data) {
    final List entries => entries,
    final Map map when map.keys.any(const {'memories', 'items', 'gists'}.contains) => [
      for (final key in const ['memories', 'items', 'gists'])
        if (map[key] case final List values) ...values,
    ],
    _ => [data],
  };
  final seen = {for (final card in readCards()) normalizeMemoryText(card['text']! as String)};
  final result = <String>[];
  for (final entry in entries) {
    if (entry is Map &&
        (entry['collection'] == 'recent' ||
            entry['topic_mode'] == 'never' ||
            entry['status'] == 'withdrawn' ||
            entry['eligible'] == false ||
            (entry['source'] is Map && entry['source']['kind'] == 'notice'))) {
      continue;
    }
    final value = switch (entry) {
      final String text || {'text': final String text} || {'summary': final String text} => text.trim(),
      _ => '',
    };
    if (value.isNotEmpty && seen.add(normalizeMemoryText(value))) result.add(value);
  }
  return result;
}

List<String> _export(List<MemoryRow> cards) {
  final now = DateTime.now().millisecondsSinceEpoch;
  return [
    for (final card in cards)
      if (card['collection'] != 'recent' && card['status'] == 'current' && isMemoryContextEligible(card, nowMs: now))
        card['text']! as String,
  ];
}

/// One memory, written or changed; null when it is left as it was.
Future<String?> showCompanionMemoryEditor(
  BuildContext context, {
  required String title,
  required String initial,
  required int maxLength,
}) => showAppSheet<String>(
  context,
  isScrollControlled: true,
  builder: (_) => _MemoryEditor(title: title, initial: initial, maxLength: maxLength),
);

class _MemoryEditor extends StatefulWidget {
  const _MemoryEditor({required this.title, required this.initial, required this.maxLength});

  final String title, initial;
  final int maxLength;

  @override
  State<_MemoryEditor> createState() => _MemoryEditorState();
}

class _MemoryEditorState extends State<_MemoryEditor> {
  late final _text = TextEditingController(text: widget.initial);
  String? _tooLong;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _save() {
    if (_text.text.runes.length > widget.maxLength) {
      setState(() => _tooLong = context.l10n.engineFieldMaxCharacters(widget.maxLength));
    } else {
      Navigator.pop(context, _text.text);
    }
  }

  @override
  Widget build(BuildContext context) => DiscardGuard(
    listenable: _text,
    isDirty: () => _text.text != widget.initial,
    child: ListenableBuilder(
      listenable: _text,
      builder: (context, _) => CompanionFormSheet(
        title: widget.title,
        action: context.l10n.companionMemorySave,
        onAction: _text.text.trim().isEmpty ? null : _save,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: SheetTitleBar.inset),
            child: TextField(
              controller: _text,
              onChanged: (_) {
                if (_tooLong != null) setState(() => _tooLong = null);
              },
              autofocus: true,
              minLines: 3,
              maxLines: 8,
              maxLength: widget.maxLength,
              maxLengthEnforcement: MaxLengthEnforcement.none,
              decoration: InputDecoration(hintText: context.l10n.companionMemoryHint, errorText: _tooLong),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Copies her memories out, or takes one in: the line picked, still to go through the editor.
Future<String?> exchangeCompanionMemory(BuildContext context, List<MemoryRow> Function() readCards) =>
    showAppSheet<String>(context, isScrollControlled: true, builder: (_) => _MemoryExchange(readCards));

class _MemoryExchange extends StatefulWidget {
  const _MemoryExchange(this.readCards);

  final List<MemoryRow> Function() readCards;

  @override
  State<_MemoryExchange> createState() => _MemoryExchangeState();
}

class _MemoryExchangeState extends State<_MemoryExchange> {
  final _input = TextEditingController();
  bool _copied = false;
  String? _error;
  List<String>? _found;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _copy() async {
    final json = jsonEncode({
      'memories': [
        for (final text in _export(widget.readCards())) {'text': text},
      ],
    });
    try {
      await Clipboard.setData(ClipboardData(text: json));
      if (mounted) setState(() => _copied = true);
    } on PlatformException {
      if (mounted) setState(() => _error = context.l10n.commonFailedTryAgain);
    }
  }

  void _read() {
    final values = _lines(_input.text, widget.readCards);
    if (values.length == 1) return Navigator.pop(context, values.single);
    setState(() => values.isEmpty ? _error = context.l10n.companionMemoryInvalidJson : _found = values);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final found = _found;
    return DiscardGuard(
      listenable: _input,
      isDirty: () => found == null && _input.text.trim().isNotEmpty,
      child: found == null
          ? CompanionFormSheet(
              title: l10n.companionMemoryExchange,
              action: l10n.companionMemoryImport,
              onAction: _read,
              children: [
                SheetGroup(
                  children: [
                    SettingsTile(
                      icon: _copied ? AppIcons.selected : AppIcons.copy,
                      tinted: false,
                      title: _copied ? l10n.commonCopied : l10n.companionMemoryCopyJson,
                      subtitle: l10n.companionMemoryCopyHint,
                      chevron: false,
                      onTap: () => unawaited(_copy()),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 10, SheetTitleBar.inset, 0),
                  child: FormFieldBlock(
                    label: l10n.companionMemoryPaste,
                    error: _error,
                    helper: l10n.companionMemoryExchangeHint,
                    child: TextField(
                      controller: _input,
                      minLines: 3,
                      maxLines: 6,
                      autocorrect: false,
                      style: AppType.mono(size: 14, color: Theme.of(context).colorScheme.onSurface),
                      onChanged: (_) {
                        if (_error != null) setState(() => _error = null);
                      },
                      decoration: InputDecoration(
                        hintText: '{"memories":[{"text":"…"}]}',
                        error: _error == null ? null : const SizedBox.shrink(),
                      ),
                    ),
                  ),
                ),
              ],
            )
          : SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SheetTitleBar(l10n.companionMemoryPickOne),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: SheetGroup(
                        children: [
                          for (final text in found)
                            SettingsTile(title: text, titleMaxLines: 3, onTap: () => Navigator.pop(context, text)),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}

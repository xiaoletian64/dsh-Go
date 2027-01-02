import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../common/discard_guard.dart';
import '../../common/expand_reveal.dart';
import '../../engine_settings/field_row.dart' show EngineFieldRow;
import '../../engine_settings/field_sheets.dart'
    show FieldSheetFrame, SheetActions, SheetCard, SheetHelper, showFieldSheet;
import '../../theme/theme.dart';

typedef _Choice = ({String name, McpServerDraft? draft, bool disabled});

bool _disabled(Map raw) => raw['disabled'] == true || raw['enabled'] == false;

/// Pasted values are new input. They must not acquire the stored credential
/// references that an edit of an existing Host entry can reuse.
List<_Choice> _parseMcpJson(String source) {
  final root = jsonDecode(source);
  if (root is! Map<String, Object?>) throw const FormatException();
  final entries = root['mcpServers'] ?? root['servers'] ?? root;
  if (entries is! Map<String, Object?> || entries.isEmpty) throw const FormatException();
  if (entries['command'] is String || entries['url'] is String) {
    final draft = _draft(entries['name'] ?? '', entries);
    return [(name: draft.name, draft: draft, disabled: false)];
  }
  // A list from another client can contain transports we can't import.
  // Keep those rows visible without blocking unrelated servers.
  return entries.entries.map((entry) {
    final raw = entry.value;
    try {
      return (name: entry.key, draft: _draft(entry.key, raw), disabled: false);
    } on FormatException {
      final disabled = raw is Map && _disabled(raw);
      return (name: entry.key, draft: null, disabled: disabled);
    }
  }).toList();
}

McpServerDraft _draft(Object? name, Object? raw) {
  if (name is! String || raw is! Map<String, Object?>) throw const FormatException();
  final type = raw['transport'] ?? raw['type'];
  final command = raw['command'];
  final url = raw['url'];
  if (_disabled(raw) || raw.containsKey('oauth')) {
    throw const FormatException();
  }
  if (command is String && url == null && (type == null || type == 'stdio')) {
    final args = raw['args'] ?? const [];
    final cwd = raw['cwd'] ?? '';
    if (args is! List || args.any((arg) => arg is! String) || cwd is! String) throw const FormatException();
    return McpServerDraft(
      name: name,
      transport: McpTransport.stdio,
      command: command,
      args: args.cast<String>(),
      env: _values(raw['env']),
      cwd: cwd,
    );
  }
  if (url is String && command == null && (type == null || type == 'http' || type == 'streamable-http')) {
    return McpServerDraft(name: name, url: url, headers: _values(raw['headers']));
  }
  throw const FormatException();
}

List<McpDraftRow> _values(Object? raw) {
  if (raw == null) return const [];
  if (raw is! Map<String, Object?> || raw.values.any((v) => v is! String)) throw const FormatException();
  return [for (final e in raw.entries) McpDraftRow(key: e.key, value: e.value as String, secret: e.value != '')];
}

/// Reads a pasted configuration; a list of several servers asks which one.
Future<McpServerDraft?> showMcpJsonImport(BuildContext context) =>
    showFieldSheet<McpServerDraft>(context, (_) => const _McpJsonSheet());

class _McpJsonSheet extends StatefulWidget {
  const _McpJsonSheet();

  @override
  State<_McpJsonSheet> createState() => _McpJsonSheetState();
}

class _McpJsonSheetState extends State<_McpJsonSheet> {
  final _text = TextEditingController();
  var _invalid = false;
  var _choices = const <_Choice>[];

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _parse() {
    try {
      final drafts = _parseMcpJson(_text.text);
      if (drafts.length == 1 && drafts.single.draft != null) {
        Navigator.pop(context, drafts.single.draft);
        return;
      }
      FocusScope.of(context).unfocus();
      setState(() => _choices = drafts);
    } on FormatException {
      setState(() => _invalid = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return DiscardGuard(
      listenable: _text,
      isDirty: () => _text.text.trim().isNotEmpty,
      child: FieldSheetFrame(
        title: l10n.mcpJsonImport,
        actions: _choices.isEmpty
            ? SheetActions(
                primary: FilledButton(onPressed: _parse, child: Text(l10n.commonContinue)),
              )
            : null,
        children: [
          TextField(
            key: const ValueKey('mcp-json'),
            controller: _text,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            minLines: 4,
            maxLines: 8,
            style: AppType.mono(size: 13, color: Theme.of(context).colorScheme.onSurface),
            decoration: const InputDecoration(
              hintText: '{"mcpServers": {"docs": {"url": "https://example.com/mcp"}}}',
              hintMaxLines: 3,
            ),
            onChanged: (_) {
              if (_invalid || _choices.isNotEmpty) {
                setState(() {
                  _invalid = false;
                  _choices = const [];
                });
              }
            },
          ),
          SheetHelper(helper: l10n.mcpJsonHint, error: _invalid ? l10n.mcpJsonInvalid : null),
          ExpandReveal(
            open: _choices.isNotEmpty,
            child: Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 16),
              child: SheetCard(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Material(
                  type: MaterialType.transparency,
                  child: Column(
                    children: [
                      for (final choice in _choices)
                        EngineFieldRow(
                          enabled: choice.draft != null,
                          title: choice.name,
                          subtitle: switch (choice.draft?.transport) {
                            McpTransport.stdio => l10n.mcpTransportStdio,
                            McpTransport.streamableHttp => l10n.mcpTransportHttp,
                            null => choice.disabled ? l10n.mcpImportDisabled : l10n.mcpJsonUnsupported,
                          },
                          onTap: choice.draft == null ? null : () => Navigator.pop(context, choice.draft),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

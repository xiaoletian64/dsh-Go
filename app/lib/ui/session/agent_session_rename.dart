import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../l10n/l10n.dart';
import '../../state/agent_backend_state.dart';
import '../workspace/text_prompt.dart';

// Keep private names out of the Host catalog, transcripts and shared exports.
final _aliasKey = Provider.autoDispose((ref) {
  final (:host, :backend, :sshTarget, client: _) = ref.watch(agentHistoryScopeProvider);
  if (backend?.startsWith('acp:') != true) return null;
  return 'agent.aliases.${jsonEncode([host.kind.name, host.id, sshTarget, backend])}';
});

Map<String, String> _readAliases(SharedPreferences prefs, String key) =>
    Map<String, String>.from(jsonDecode(prefs.getString(key) ?? '{}') as Map);

final _aliases = FutureProvider.autoDispose.family<Map<String, String>, String>((ref, key) async {
  return _readAliases(await SharedPreferences.getInstance(), key);
});

final agentSessionAliasesProvider = Provider.autoDispose<Map<String, String>>((ref) {
  final key = ref.watch(_aliasKey);
  return key == null ? const {} : ref.watch(_aliases(key)).value ?? const {};
});

Future<void> Function()? agentAliasAction(BuildContext context, WidgetRef ref, String id, String original) {
  final key = ref.read(_aliasKey);
  if (key == null) return null;
  final scope = ref.read(agentHistoryScopeProvider);
  bool current() => context.mounted && ref.read(agentHistoryScopeProvider) == scope;

  return () async {
    if (!current()) return;
    final l10n = context.l10n;
    final title = await showTextPrompt(
      context,
      title: l10n.commonRename,
      initial: ref.read(agentSessionAliasesProvider)[id] ?? original,
      caption: l10n.remoteHostAliasHint,
      maxLength: 80,
    );
    if (title == null || !current()) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!current()) return;
      final names = _readAliases(prefs, key);
      if (title.isEmpty || title == original) {
        names.remove(id);
      } else {
        names[id] = title;
      }
      final saved = names.isEmpty ? await prefs.remove(key) : await prefs.setString(key, jsonEncode(names));
      if (saved) {
        if (context.mounted) ref.invalidate(_aliases(key));
        return;
      }
    } on Object {
      // Leave the last saved title visible if device storage is unavailable.
    }
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(l10n.commonSaveFailedRetry)));
    }
  };
}

AgentLiveSession? _target(AgentChatView view) => view.connected && view.capabilities.rename ? view.session : null;

/// Both the drawer action menu and the text prompt may outlive the opened
/// session. A replacement client can even have an identical session key.
Future<void> Function()? agentRenameAction(BuildContext context, WidgetRef ref) {
  final session = ref.watch(agentChatProvider.select(_target));
  final id = ref.watch(agentChatProvider.select((v) => v.sessionId));
  if (id != null && (session == null || ref.watch(agentSessionAliasesProvider).containsKey(id))) {
    return agentAliasAction(context, ref, id, ref.read(agentChatProvider).title ?? '');
  }
  if (session == null) return null;
  final scope = ref.watch(agentHistoryScopeProvider);
  if (scope.client == null) return null;

  bool current() =>
      context.mounted &&
      ref.read(agentHistoryScopeProvider) == scope &&
      identical(_target(ref.read(agentChatProvider)), session);

  return () async {
    if (!current()) return;
    final title = await showTextPrompt(
      context,
      title: context.l10n.commonRename,
      initial: ref.read(agentChatProvider).title?.trim() ?? '',
      maxLength: 80,
    );
    if (title == null || title.isEmpty || !current()) return;
    await ref.read(agentChatProvider.notifier).renameSession(title);
  };
}

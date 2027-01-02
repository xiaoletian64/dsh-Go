// The agents the active Host was last seen to have, kept on the phone. The
// places that only name them (the drawer's engine bar) read this instead of
// asking the Host: asking detects every agent again, and detecting an ACP
// agent starts it.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hosts_state.dart';

/// The ACP wrapper id that agent-host exposes for DSH when running without a bridge.
const acpDshBackendId = 'acp:dsh';

/// Remote can also announce its native adapter in the external backend list.
const nativeDshBackendId = 'dsh';

bool isDshBackend(String id) => id == nativeDshBackendId || id == acpDshBackendId;

/// Null means that the engine picker should show its built-in DSH row.
String? dshFallback(Iterable<AgentBackendInfo> backends, {required bool hasNativeDsh}) {
  if (hasNativeDsh) return null;
  if (backends.any((b) => b.id == acpDshBackendId && b.installed)) return acpDshBackendId;
  return backends.any((b) => b.id == nativeDshBackendId && b.installed) ? nativeDshBackendId : null;
}

/// Whether the active host offers native DSH web (local/SSH/relay, or a computer
/// whose active connection includes DSH). Falls back to true while disconnected.
bool hostHasNativeDsh({required bool? connectionHasDsh}) => connectionHasDsh ?? true;

/// One engine capsule in the switcher (DSH or an installed external agent).
@immutable
class AgentEngineOption {
  const AgentEngineOption({
    required this.backendId,
    required this.iconId,
    required this.label,
    this.signInMissing = false,
  });

  /// Passed to `agentBackendChoiceProvider.notifier.select`; null is native DSH.
  final String? backendId;

  /// Passed to `AgentGlyph` / `AgentMark` (`'dsh'`, `'claude'`, `'acp:agy'`, ...).
  final String iconId;
  final String label;
  final bool signInMissing;

  @override
  bool operator ==(Object other) =>
      other is AgentEngineOption &&
      other.backendId == backendId &&
      other.iconId == iconId &&
      other.label == label &&
      other.signInMissing == signInMissing;

  @override
  int get hashCode => Object.hash(backendId, iconId, label, signInMissing);
}

/// Converts a detection snapshot's installed backends into [KnownAgent] entries.
List<KnownAgent> knownAgentsFromBackends(Iterable<AgentBackendInfo> backends) => [
  for (final b in backends)
    if (b.installed) KnownAgent(id: b.id, label: b.label, signInMissing: b.signInMissing),
];

/// Builds the deduplicated switcher list: one DSH entry plus each non-DSH known agent.
///
/// Prefer native web, then the ACP wrapper, then Remote's standalone adapter.
List<AgentEngineOption> resolveAgentEngineOptions({
  required List<KnownAgent> known,
  required String dshLabel,
  required bool hasNativeDsh,
}) {
  if (known.isEmpty) return const [];
  KnownAgent? fallback;
  final others = <KnownAgent>[];
  for (final agent in known) {
    if (isDshBackend(agent.id)) {
      if (fallback == null || agent.id == acpDshBackendId) fallback = agent;
    } else {
      others.add(agent);
    }
  }
  if (others.isEmpty && (hasNativeDsh || fallback == null)) return const [];
  return [
    if (!hasNativeDsh && fallback != null)
      AgentEngineOption(
        backendId: fallback.id,
        iconId: fallback.id,
        label: dshLabel,
        signInMissing: fallback.signInMissing,
      )
    else
      AgentEngineOption(backendId: null, iconId: 'dsh', label: dshLabel),
    for (final agent in others)
      AgentEngineOption(
        backendId: agent.id,
        iconId: agent.id,
        label: agent.label,
        signInMissing: agent.signInMissing,
      ),
  ];
}

@immutable
class KnownAgent {
  const KnownAgent({required this.id, required this.label, this.signInMissing = false});

  final String id;
  final String label;
  final bool signInMissing;

  @override
  bool operator ==(Object other) =>
      other is KnownAgent && other.id == id && other.label == label && other.signInMissing == signInMissing;

  @override
  int get hashCode => Object.hash(id, label, signInMissing);
}

/// The installed agents of the active Host, as of the last detection.
class KnownAgents extends Notifier<List<KnownAgent>> {
  late HostRef _host;
  Object? _restore;

  static String _key(HostRef host) => 'agent_known.${host.kind.name}.${host.id}';

  @override
  List<KnownAgent> build() {
    final host = _host = ref.watch(activeHostProvider);
    final restore = _restore = Object();
    unawaited(() async {
      try {
        final stored = (await SharedPreferences.getInstance()).getString(_key(host));
        if (!ref.mounted || _restore != restore) return;
        _restore = null;
        if (stored == null) return;
        state = [
          for (final row in jsonDecode(stored) as List)
            KnownAgent(
              id: (row as Map)['id'] as String,
              label: row['label'] as String,
              signInMissing: row['signInMissing'] == true,
            ),
        ];
      } catch (_) {}
    }());
    return const [];
  }

  /// What a detection just found.
  void keep(List<AgentBackendInfo> backends) {
    final next = knownAgentsFromBackends(backends);
    // The initial empty list is a placeholder. A scan finding nothing
    // must still replace an older saved list that has not loaded yet.
    if (_restore == null && listEquals(next, state)) return;
    _restore = null;
    state = next;
    final host = _host;
    unawaited(() async {
      try {
        await (await SharedPreferences.getInstance()).setString(
          _key(host),
          jsonEncode([
            for (final a in next) {'id': a.id, 'label': a.label, if (a.signInMissing) 'signInMissing': true},
          ]),
        );
      } catch (_) {}
    }());
  }
}

final knownAgentsProvider = NotifierProvider<KnownAgents, List<KnownAgent>>(KnownAgents.new);

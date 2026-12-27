// The drawer's last confirmed list, kept on the phone between app launches.
// A cold start shows it immediately (read-only) while the engine reads the
// fresh list, so opening the drawer never waits on a slow `session/list`.

import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hosts_state.dart';
import 'read_list_cache.dart';
import 'read_list_identity.dart';
import 'workspaces_state.dart';

const _snapshotKey = 'dsh.sessionList.snapshot.v1';

String sessionListHostKey(HostRef host) => '${host.kind.name}:${host.id}';

String sessionListWorkspaceKey(String? selected) => selected == null ? 'all' : 'workspace:$selected';

/// A saved drawer projection. It carries no credentials, paths or response
/// bytes beyond the display rows already admitted to [CachedSessions].
class SessionListSnapshot {
  SessionListSnapshot({
    required this.hostKey,
    required this.identity,
    required this.workspaceKey,
    required this.at,
    required this.data,
  });

  final String hostKey;
  final String identity;
  final String workspaceKey;
  final DateTime at;
  final CachedSessions data;

  Map<String, Object?> toJson() => {
    'v': 1,
    'host': hostKey,
    'identity': identity,
    'workspace': workspaceKey,
    'at': at.millisecondsSinceEpoch,
    'data': data.toJson(),
  };

  static SessionListSnapshot? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return null;
      final host = json['host'];
      final identity = json['identity'];
      final workspace = json['workspace'];
      final at = json['at'];
      if (host is! String || identity is! String || workspace is! String || at is! int) return null;
      final data = CachedSessions.tryParse(json['data']);
      if (data == null) return null;
      return SessionListSnapshot(
        hostKey: host,
        identity: identity,
        workspaceKey: workspace,
        at: DateTime.fromMillisecondsSinceEpoch(at),
        data: data,
      );
    } on FormatException {
      return null;
    }
  }
}

class SessionListSnapshotStore {
  String? _lastWritten;

  Future<void> save(SessionListSnapshot snapshot) async {
    final String raw;
    try {
      raw = jsonEncode(snapshot.toJson());
    } on JsonUnsupportedObjectError {
      return;
    }
    if (raw == _lastWritten) return;
    _lastWritten = raw;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_snapshotKey, raw);
    } catch (_) {
      // A preference store that cannot be written only costs the next cold start.
    }
  }

  Future<SessionListSnapshot?> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return SessionListSnapshot.tryParse(prefs.getString(_snapshotKey));
    } catch (_) {
      return null;
    }
  }
}

final sessionListSnapshotStoreProvider = Provider<SessionListSnapshotStore>((ref) => SessionListSnapshotStore());

/// Restores the saved projection into the display cache once the host and
/// workspace it belongs to are known. The drawer then shows it read-only
/// until the live list lands.
final sessionListSnapshotRestoreProvider = FutureProvider<void>((ref) async {
  final identity = ref.watch(readListIdentityProvider);
  final prefs = ref.watch(workspacePrefsProvider);
  final host = ref.watch(activeHostProvider);
  if (identity == null || !prefs.loaded) return;
  final workspaceKey = sessionListWorkspaceKey(prefs.selected);
  final snapshot = await ref.read(sessionListSnapshotStoreProvider).load();
  if (snapshot == null) return;
  if (snapshot.hostKey != sessionListHostKey(host) ||
      snapshot.identity != identity.digest ||
      snapshot.workspaceKey != workspaceKey) {
    return;
  }
  if (!ref.mounted) return;
  ref.read(readListCacheProvider).restore(
    readListKey(identity, ReadListKind.sessions, workspaceKey),
    snapshot.data,
    at: snapshot.at,
  );
});

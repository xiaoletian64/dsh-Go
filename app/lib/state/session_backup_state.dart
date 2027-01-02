import 'dart:async';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart' show DshClient;
import 'package:dsh_remote/dsh_remote.dart' show RemoteHostSession, RemoteTunnelCarrier;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../remote/session_backup/backup_store.dart';
import 'direct_hosts_state.dart';
import 'draft_store.dart' show sshDraftTarget;
import 'hosts_state.dart';
import 'read_list_identity.dart';

final sessionBackupStoreProvider = FutureProvider<SessionBackupStore>((ref) async {
  final secrets = ref.watch(secretStoreProvider);
  final root = await getApplicationSupportDirectory();
  return SessionBackupStore.open(Directory('${root.path}/session-backups'), secrets);
});

typedef OfflineSource = ({String owner, DshClient client, ReadListIdentity? identity});

/// The list's in-process credential epoch retires an in-flight read, but
/// cannot identify a saved SSH or direct conversation after a cold start.
final offlineSourceProvider = Provider.autoDispose<OfflineSource?>((ref) {
  final connection = ref.watch(readListLiveConnectionProvider);
  if (connection == null || connection.isThisDevice) return null;
  final client = connection.client;
  final id = connection.hostId!;
  if (connection.kind == HostKind.computer) {
    return (owner: ReadListIdentity.of(['computer', id]).digest, client: client, identity: null);
  }
  final identity = ref.watch(readListIdentityProvider);
  if (identity == null) return null;
  var owner = identity.ownerDigest;
  if (connection.kind == HostKind.ssh) {
    final host = ref.watch(hostsProvider).sshById(id)!;
    owner = ReadListIdentity.of([
      'ssh', id, sshDraftTarget(host), host.attachTokenFile, host.workingDirectory, connection.workingDirectory,
    ]).digest;
  } else if (connection.kind == HostKind.direct) {
    final host = ref.watch(directHostProvider(id));
    if (host == null) return null;
    owner = ReadListIdentity.of(['direct', id, host.loginRevision, client.mux.generation?.home]).digest;
  }
  return (owner: owner, client: client, identity: identity);
});

final sessionBackupSessionProvider = StreamProvider.autoDispose<RemoteHostSession?>((ref) {
  final carrier = ref.watch(readListLiveConnectionProvider)?.client.carrier;
  if (carrier is! RemoteTunnelCarrier) return Stream.value(null);
  final controller = StreamController<RemoteHostSession?>();
  void publish() {
    final session = carrier.session;
    controller.add(session?.isClosed == false ? session : null);
  }

  final sessions = carrier.sessions.listen((_) => publish());
  final states = carrier.states.listen((_) => publish());
  publish();
  ref.onDispose(() {
    unawaited(sessions.cancel());
    unawaited(states.cancel());
    unawaited(controller.close());
  });
  return controller.stream;
});

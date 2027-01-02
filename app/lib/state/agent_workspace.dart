// Adapt the live agent's read-only channel to the file panel's existing
// workspace RPCs. It never falls back to the active DSH session or phone FS.
import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_backend_state.dart';
import 'connection_state.dart';
import 'hosts_state.dart';

const _prefix = 'agent-workspace:';

bool isAgentWorkspace(String id) => id.startsWith(_prefix);

typedef AgentWorkspace = ({String id, String backend, String root, HostConnection connection});

final activeAgentWorkspaceProvider = Provider<AgentWorkspace?>((ref) {
  final backend = ref.watch(activeAgentBackendProvider);
  if (backend == null) return null;
  final host = ref.watch(activeHostProvider);
  final scope = ref.watch(
    agentChatProvider.select((view) {
      final session = view.session;
      if (session == null ||
          session.instanceId == null ||
          session.backendId != backend ||
          !session.workspaceFiles ||
          session.cwd.isEmpty) {
        return null;
      }
      return (key: session.key, instance: session.instanceId!, root: session.cwd, conversation: view.conversation);
    }),
  );
  if (scope == null) return null;
  final id = _prefix + jsonEncode([host.kind.name, host.id, scope.key, scope.instance, scope.conversation, scope.root]);
  final chat = ref.read(agentChatProvider.notifier);
  final carrier = _WorkspaceCarrier(id, (args) => chat.workspaceFile(scope.key, scope.instance, args));
  final client = DshClient.withCarrier(carrier);
  ref.onDispose(() {
    carrier._closed = true;
    unawaited(client.close());
  });
  return (
    id: id,
    backend: backend,
    root: scope.root,
    // Even for a local Agent, use the Hub's workspace authorization and
    // read in chunks. A path in a reply must never grant a direct OS read.
    connection: HostConnection(client: client, isLocal: false, hasDsh: false, kind: host.kind, hostId: host.id),
  );
});

final agentWorkspaceProvider = Provider.autoDispose.family<AgentWorkspace?, String>((ref, id) {
  final current = ref.watch(activeAgentWorkspaceProvider);
  return current?.id == id ? current : null;
});

bool servesAgentWorkspace(DshClient client, String id) {
  final carrier = client.carrier;
  return carrier is _WorkspaceCarrier && carrier.id == id && !carrier._closed;
}

class _WorkspaceCarrier extends DshCarrier {
  _WorkspaceCarrier(this.id, this.request);
  final String id;
  final Future<Object?> Function(Map<String, Object?> args) request;
  bool _closed = false;

  static const _methods = {
    'workspaceFiles/list': 'list',
    'workspaceFiles/stat': 'stat',
    'workspaceFiles/read': 'read',
    'workspaceFiles/readBytes': 'readBytes',
    'fileReferences/list': 'search',
  };

  @override
  String get kind => 'agent-workspace';
  @override
  Null get tracer => null;
  @override
  bool allowsEndpoint(String endpoint) => _methods.containsKey(endpoint);

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (_closed || (args['workspaceFileScopeId'] ?? args['agentId']) != id) {
      throw const DshClosedException('The workspace session changed');
    }
    final method = _methods[endpoint];
    if (method == null) throw const DshRemoteException('METHOD_NOT_ALLOWED', 'Read-only workspace');
    final options = args['options'];
    try {
      final result = await request({
        'method': method,
        'path': ?args['path'],
        'query': ?args['query'],
        'range': ?(options is Map ? options['range'] : args['range']),
      });
      if (_closed) throw const DshClosedException('The workspace session changed');
      return RpcOk(result);
    } on DshRemoteException catch (error) {
      final code = error.code.replaceFirst('agent-backends/', '');
      if (code == 'workspace-file/is-directory') {
        return RpcError(
          DshRemoteException('workspace-file/not-regular-file', error.message, const {'kind': 'directory'}),
        );
      }
      return RpcError(DshRemoteException(code, error.message));
    }
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async =>
      throw const DshCarrierRefusedException('METHOD_NOT_ALLOWED', 'No agent file watch');

  @override
  Future<void> close() async => _closed = true;
}

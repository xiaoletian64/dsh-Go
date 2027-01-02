import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'connection_state.dart';
import 'hosts_state.dart';
import 'read_list_identity.dart';
import 'remote_web_state.dart';

/// The inbox is a Host capability, including on an agents-only Host.
final remoteAttentionConnectionProvider = Provider.autoDispose<HostConnection?>((ref) {
  final host = ref.watch(activeHostProvider);
  if (host.kind != HostKind.relay && (host.kind != HostKind.computer || host.isThisComputer)) return null;
  return selectedHostConnection(ref.watch(activeConnectionProvider), host);
});

final _sessionChanges = StreamProvider.autoDispose<RemoteHostSession?>(
  (ref) => remoteSessionChanges(ref.watch(remoteAttentionConnectionProvider), RemoteAttentionInbox.capability),
);

/// The stream signals disconnects and in-place replacements. Read the live
/// session too: cached AsyncData may still belong to the previous host.
final remoteAttentionSessionProvider = Provider.autoDispose<RemoteHostSession?>((ref) {
  ref.watch(_sessionChanges);
  return liveRemoteSession(ref.watch(remoteAttentionConnectionProvider), RemoteAttentionInbox.capability);
});

/// A Host keeps one follower per connection. The drawer, page and live
/// activity must share it, including when one of them goes off screen.
final remoteAttentionItemsProvider = StreamProvider.autoDispose.family<List<RemoteAttentionItem>, RemoteHostSession>((
  ref,
  session,
) {
  // An offstage drawer can keep an old listener alive after a host switch.
  if (ref.watch(remoteAttentionSessionProvider) != session) return const Stream.empty();
  return session.followAttention();
});

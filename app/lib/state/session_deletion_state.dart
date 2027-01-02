import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'artifact_files.dart' show imageSnapshotHost;
import 'chat_state.dart' show chatProvider;
import 'composer_quote.dart';
import 'connection_state.dart';
import 'draft_store.dart';
import 'new_chat_modes.dart';
import 'drawer_view_state.dart';
import 'hosts_state.dart';
import 'image_snapshots.dart';
import 'notify_state.dart' show notifyPrefsProvider, resultMuteKey;
import 'read_list_cache.dart';
import 'read_list_identity.dart';
import 'sessions_state.dart';

/// Test seam; production always uses the authenticated Host bridge, never
/// direct phone filesystem access or archive as a substitute for deletion.
abstract interface class SessionDeletionBackend {
  Future<bool> supported(DshClient client);
  Future<void> delete(DshClient client, String sessionId);
}

class _HostSessionDeletion implements SessionDeletionBackend {
  const _HostSessionDeletion();
  @override
  Future<bool> supported(DshClient client) => client.supportsSessionDeletion();
  @override
  Future<void> delete(DshClient client, String sessionId) => client.deleteSessionPermanently(sessionId);
}

final sessionDeletionBackendProvider = Provider<SessionDeletionBackend>((ref) => const _HostSessionDeletion());

/// What this App knows about the Host's permanent-deletion capability.
///
/// [unknown] is a real answer and is not a refusal: the App may simply not have
/// a live connection yet, or the mux may not have a ready generation. Only a
/// Host that answered is [supported] or [unsupported]; the UI must never turn
/// "not asked yet" into "this host does not support it".
enum SessionDeletionSupport { unknown, supported, unsupported }

final sessionDeletionAvailableProvider = FutureProvider.autoDispose<SessionDeletionSupport>((ref) async {
  final connection = ref.watch(readListLiveConnectionProvider);
  if (connection == null) return SessionDeletionSupport.unknown;
  // A new ready generation may answer differently (reconnect, Host restart).
  // This listener is registered before the readiness check on purpose: the
  // "not ready yet" answer below must be re-probed as soon as the mux is up,
  // even though the connection object itself does not change.
  final ready = connection.client.mux.generations.listen((_) => ref.invalidateSelf());
  ref.onDispose(() => unawaited(ready.cancel()));
  if (connection.client.mux.generation == null) return SessionDeletionSupport.unknown;
  final backend = ref.watch(sessionDeletionBackendProvider);
  final supported = await backend.supported(connection.client);
  return supported ? SessionDeletionSupport.supported : SessionDeletionSupport.unsupported;
});

/// Consent captured before an action sheet/confirmation, re-checked at every
/// destructive step.
///
/// It survives a mux reconnect: deleting is one HTTP request, not an operation
/// on the event stream, so a network blip must not turn into "host changed".
/// A real departure still retires it for good, so A -> B -> A cannot revive an
/// old confirmation: a host switch, new account or replaced connection is remembered.
class SessionDeletionOwner {
  SessionDeletionOwner._(this.container, this.connection, this.drafts);

  static SessionDeletionOwner? capture(ProviderContainer container) {
    final connection = container.read(readListLiveConnectionProvider);
    if (connection == null) return null;
    final owner = SessionDeletionOwner._(container, connection, container.read(chatDraftOwnerProvider));
    // Listen directly: two selections in one frame can otherwise collapse to
    // the same derived value before the next read.
    final host = container.listen(activeHostProvider, (_, next) {
      if (next != owner.host) owner._retired = true;
    });
    final ssh = owner.host.kind == HostKind.ssh
        ? container.listen(hostsProvider.select((hosts) => hosts.sshById(owner.host.id)), (_, config) {
            if ((config == null ? null : sshDraftTarget(config)) != owner.drafts.sshTarget) owner._retired = true;
          })
        : null;
    final active = container.listen(activeConnectionProvider, (_, next) {
      if (next.isLoading || next.hasError || !identical(next.value, connection)) owner._retired = true;
    });
    // The client object may survive an account switch. Missing identity
    // during a reconnect is not evidence of a different inventory.
    final inventory = container.listen(
      readListIdentityProvider,
      (_, next) => owner._observeIdentity(next),
      fireImmediately: true,
    );
    owner._close = () {
      inventory.close();
      host.close();
      ssh?.close();
      active.close();
    };
    return owner;
  }

  final ProviderContainer container;
  final HostConnection connection;
  final ChatDraftOwner drafts;
  HostRef get host => drafts.host;
  bool _retired = false;
  bool _closed = false;
  late final void Function() _close;

  ReadListIdentity? _identity;

  void _observeIdentity(ReadListIdentity? next) {
    _identity ??= next;
    if (next != null && next != _identity) _retired = true;
  }

  bool get current {
    if (_retired || _closed) return false;
    try {
      final active = container.read(activeConnectionProvider);
      _observeIdentity(container.read(readListIdentityProvider));
      return !_retired &&
          !active.isLoading &&
          !active.hasError &&
          identical(active.value, connection) &&
          container.read(chatDraftOwnerProvider) == drafts;
    } on StateError {
      return false;
    }
  }

  bool isCurrent(WidgetRef ref) =>
      current && identical(ProviderScope.containerOf(ref.context, listen: false), container);

  void close() {
    if (_closed) return;
    _closed = true;
    _close();
  }
}

SessionDeletionOwner? captureSessionDeletionOwner(WidgetRef ref) =>
    SessionDeletionOwner.capture(ProviderScope.containerOf(ref.context, listen: false));

class SessionDeletionResult {
  const SessionDeletionResult({
    this.deleted = const [],
    this.failures = const {},
    this.blockers = const {},
    this.retired = false,
  });
  final List<String> deleted;

  /// Session id -> stable, localizable reason; never raw Host messages/paths.
  final Map<String, String> failures;
  final Map<String, String> blockers;
  final bool retired;
}

class SessionDeletionController extends Notifier<bool> {
  @override
  bool build() => false;

  Future<SessionDeletionResult> delete(
    List<String> sessionIds, {
    required SessionDeletionOwner owner,
    bool archivedOnly = false,
  }) async {
    final ids = sessionIds.toSet().toList();
    bool owned() => ref.mounted && identical(ref.container, owner.container) && owner.current;
    if (!owned()) return const SessionDeletionResult(retired: true);
    if (state) return SessionDeletionResult(failures: {for (final id in ids) id: 'busy'});
    if (ids.isEmpty) return const SessionDeletionResult();
    final deleted = <String>[];
    final failures = <String, String>{};
    final blockers = <String, String>{};
    final backend = ref.read(sessionDeletionBackendProvider);
    final client = owner.connection.client;
    final identity = ref.read(readListIdentityProvider);
    final snapshots = ref.read(imageSnapshotsProvider);
    final snapshotHost = imageSnapshotHost(owner.connection);
    state = true;
    try {
      if (!owned()) return const SessionDeletionResult(retired: true);
      // No pre-flight capability call: the delete request itself answers
      // `unavailable` on a Host without the route, and that is the only place
      // that answer is needed. One intent, one request.
      for (final id in ids) {
        if (!owned()) break;
        final sessions = ref.read(sessionsProvider.notifier);
        final rejection = sessions.beginDeletion(id, archivedOnly: archivedOnly);
        if (rejection != null) {
          failures[id] = rejection;
          continue;
        }
        try {
          if (!owned()) break;
          await backend.delete(client, id);
          // Disk cleanup must not delay an acknowledged deletion or the next
          // item in the batch. It belongs to the captured Host, even if retired.
          unawaited(
            snapshots.removeSession(snapshotHost, id).catchError((Object error) {
              debugPrint('Image snapshot cleanup failed: ${error.runtimeType}');
            }),
          );
          // A late response belongs to its old Host, never to a new screen.
          if (!owned()) break;
          deleted.add(id);
          // api-session/removed can also mean a live session went cold. Only
          // a confirmed permanent deletion should forget its notification mute.
          final muteKey = resultMuteKey(owner.host, id, sshTarget: owner.drafts.sshTarget);
          unawaited(ref.read(notifyPrefsProvider.notifier).setResultMuted(muteKey, false));
          ref.read(readListCacheProvider).invalidateKind(ReadListKind.sessions, identity);
          final draftKey = owner.drafts.keyFor(id);
          ref.read(owedSetupsProvider.notifier).put(owner.drafts, id, const OwedSetup());
          ref.read(draftStoreProvider.notifier).forget(draftKey);
          if (!owned()) break;
          ref.read(composerQuoteProvider.notifier).clear(draftKey);
          if (!owned()) break;
          sessions.confirmDeleted(id);
          // "本对话都允许" keeps its controller (and the whole transcript)
          // alive for good; a deleted session has nothing left to approve.
          if (ref.exists(chatProvider(id))) ref.read(chatProvider(id).notifier).setAutoApprove(false);
          if (!owned()) break;
          if (ref.read(currentSessionProvider) == id) ref.read(currentSessionProvider.notifier).select(null);
          if (!owned()) break;
          await ref.read(drawerViewProvider.notifier).forgetSessions({id}, isCurrent: owned);
        } catch (error) {
          if (!owned()) break;
          // A cleanup failure must not relabel an acknowledged deletion as a
          // failed destructive request. UI refresh can recover local metadata.
          if (!deleted.contains(id)) {
            final code = _failureCode(error);
            failures[id] = code;
            if (error case DshRemoteException(details: {'blocker': final String blocker})) {
              blockers[id] = blocker;
            }
            if (code == 'connection-lost' || code == 'protocol-error') {
              // The server may have committed before its reply was lost. Stop
              // the batch; further deletes require another explicit intent.
              for (final remaining in ids.skip(ids.indexOf(id) + 1)) {
                failures[remaining] = 'not-attempted';
              }
              break;
            }
          }
        } finally {
          // This releases only this controller's local reservation. A lost
          // connection must not leave the row busy after a reconnect.
          sessions.endDeletion(id);
        }
      }
      return SessionDeletionResult(
        deleted: List.unmodifiable(deleted),
        failures: Map.unmodifiable(failures),
        blockers: Map.unmodifiable(blockers),
        retired: !owned(),
      );
    } finally {
      if (ref.mounted) state = false;
    }
  }
}

String _failureCode(Object error) => switch (error) {
  DshRemoteException(:final code) =>
    const {
          'session-active',
          'session-related',
          'writer-held',
          'not-found',
          'storage-full',
          'storage-denied',
          'unavailable',
          'busy',
        }.contains(code)
        ? code
        : 'failed',
  DshProtocolException() => 'protocol-error',
  DshHttpException() ||
  DshTransportException() ||
  DshCarrierLostException() ||
  DshClosedException() => 'connection-lost',
  _ => 'failed',
};

final sessionDeletionProvider = NotifierProvider<SessionDeletionController, bool>(SessionDeletionController.new);
final sessionDeletionBusyProvider = Provider<bool>((ref) => ref.watch(sessionDeletionProvider));

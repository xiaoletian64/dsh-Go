import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import 'android_features.dart';
import 'connection_state.dart';
import 'engine_error_text.dart';
import 'models_state.dart';
import 'providers_state.dart';
import 'read_list_epoch.dart';
import 'read_list_identity.dart' show readListLiveConnectionProvider;

export 'package:dsh_client/dsh_client.dart' show LoginPhase, LoginStep, Subscription, SubscriptionStatus;

/// 订阅在界面上的名字。
String subscriptionLabel(Subscription s) => s.displayName;

const _accessPolicyDenied = '3p_delegated_access_policy_denied';

/// The provider can report the same denial in a login step or an RPC error.
String? loginStepFailure(String? reason) =>
    reason?.contains(_accessPolicyDenied) == true ? appL10n.stateSubscriptionAccessPolicy : reason;

/// One short line for a failure of the bridge itself.
String describeLoginError(Object error) {
  if (error is DshRemoteException) {
    final code = error.code;
    if (code == _accessPolicyDenied || error.message.contains(_accessPolicyDenied)) {
      return appL10n.stateSubscriptionAccessPolicy;
    }
    if (code == 'app-auth/credential-conflict') return appL10n.stateProviderConflict;
    if (code == 'gateway/method-not-found' || code == 'gateway/not-found') {
      return appL10n.stateSubscriptionUnsupported;
    }
    if (error.isGatewayError) {
      final reason = engineErrorReason(error);
      if (reason != null) return reason;
    }
    if (error.message.contains('could not reach') || error.message.contains('fetch failed')) {
      return appL10n.stateSubscriptionUnreachable;
    }
    return appL10n.stateSubscriptionSignInFailed;
  }
  if (error is DshTransportException || error is TimeoutException) return appL10n.stateSubscriptionTimeout;
  if (error is DshCarrierLostException || error is DshClosedException) return appL10n.stateSubscriptionDisconnected;
  return describeProviderError(error);
}

/// The sign-in bridge (`appAuth/*`) of one engine, as a seam the tests fake.
abstract class SubscriptionBackend {
  Future<List<SubscriptionStatus>> list();

  Future<String> begin(Subscription subscription, {bool newAccount = false});

  Future<LoginStep> poll(String attemptId);

  Future<void> answer(String attemptId, String value);

  Future<void> cancel(String attemptId);

  Future<void> signOut(Subscription subscription);
}

class ClientSubscriptionBackend implements SubscriptionBackend {
  ClientSubscriptionBackend(this.client);

  final DshClient client;

  @override
  Future<List<SubscriptionStatus>> list() => client.subscriptions();

  @override
  Future<String> begin(Subscription subscription, {bool newAccount = false}) =>
      client.beginLogin(subscription, newAccount: newAccount);

  @override
  Future<LoginStep> poll(String attemptId) => client.pollLogin(attemptId);

  @override
  Future<void> answer(String attemptId, String value) => client.answerLogin(attemptId, value);

  @override
  Future<void> cancel(String attemptId) => client.cancelLogin(attemptId);

  @override
  Future<void> signOut(Subscription subscription) => client.signOut(subscription);
}

/// The active engine's sign-in bridge; null while not connected.
final subscriptionBackendProvider = Provider<SubscriptionBackend?>((ref) {
  final client = ref.watch(
    activeConnectionProvider.select((active) => active.isLoading || active.hasError ? null : active.value?.client),
  );
  return client == null ? null : ClientSubscriptionBackend(client);
});

/// What the bridge reports. [available] is false when it does not answer
/// (an engine without the bridge): the rows are then left out.
class SubscriptionsSnapshot {
  const SubscriptionsSnapshot({required this.available, this.statuses = const []});

  final bool available;

  /// In the bridge's order.
  final List<SubscriptionStatus> statuses;

  SubscriptionStatus? of(Subscription s) {
    for (final status in statuses) {
      if (status.subscription == s) return status;
    }
    return null;
  }
}

/// Re-read on the same engine events as the custom providers (a sign-in
/// writes a credential record and declares a route). Null while not connected.
final subscriptionsProvider = FutureProvider.autoDispose<SubscriptionsSnapshot?>((ref) async {
  final backend = ref.watch(subscriptionBackendProvider);
  if (backend == null) return null;
  final changes = ref.watch(providerBackendProvider)?.changes;
  final sub = changes?.listen((_) => ref.invalidateSelf());
  ref.onDispose(() => unawaited(sub?.cancel()));
  try {
    return SubscriptionsSnapshot(available: true, statuses: await backend.list());
  } catch (_) {
    return const SubscriptionsSnapshot(available: false);
  }
});

/// The official ChatGPT flow is only exposed on the local Android host, and
/// only when that host advertises it in appAuth/list.
final officialChatGptStatusProvider = Provider.autoDispose<SubscriptionStatus?>((ref) {
  if (ref.watch(readListLiveConnectionProvider)?.isLocal != true || ref.watch(operatingSystemProvider) != 'android') {
    return null;
  }
  final subscriptions = ref.watch(subscriptionsProvider);
  final snapshot = subscriptions.value;
  if (subscriptions.isReloading || snapshot == null || !snapshot.available) return null;
  return snapshot.of(Subscription.chatgptOfficial);
});

/// Quota belongs to the active host and is fetched while a usage sheet or subscription page is open.
final subscriptionUsageProvider = FutureProvider.autoDispose.family<SubscriptionUsage?, Subscription>((
  ref,
  subscription,
) async {
  final active = ref.watch(activeConnectionProvider);
  // A reconnect may retain a disposed client in AsyncValue.value.
  final connection = active.isLoading || active.hasError ? null : active.value;
  if (connection == null) return null;
  ref.watch(readListCredentialEpochProvider);
  return connection.client.subscriptionUsage(subscription);
});

/// After a sign-in or sign-out: the model list and both rows, now.
void refreshAfterSubscriptionChange(WidgetRef ref) =>
    refreshAfterSubscriptionChangeIn(ProviderScope.containerOf(ref.context, listen: false));

/// A sign-out can finish after its details page has already closed.
void refreshAfterSubscriptionChangeIn(ProviderContainer scope) {
  scope.read(readListCredentialEpochProvider.notifier).advance();
  scope.invalidate(subscriptionsProvider);
  scope.invalidate(subscriptionProfileProvider);
  scope.invalidate(customProvidersProvider);
  scope.invalidate(modelCatalogProvider);
}

/// 订阅在 pi-ai 里的 route profile（`providers.openai-codex` 之类），
/// 模型覆盖（上下文长度）从这里读写。未连接 / 引擎没挂 pi-ai / 桥还没声明
/// route 时为 null。
final subscriptionProfileProvider = FutureProvider.autoDispose.family<ProviderProfile?, Subscription>((
  ref,
  subscription,
) async {
  final backend = ref.watch(providerBackendProvider);
  if (backend == null) return null;
  final sub = backend.changes.listen((_) => ref.invalidateSelf());
  ref.onDispose(() => unawaited(sub.cancel()));
  final settings = await backend.read();
  return settings?.byRoute(subscription.wire);
});

/// One sign-in attempt, polled about once a second while its sheet is open.
///
/// ```
/// start → begin → poll … open | device | prompt … → done | failed | cancelled
/// ```
///
/// [close] stops polling and requests cancellation unless the engine has
/// reported the attempt finished.
class LoginSession extends ChangeNotifier {
  LoginSession(this.backend, this.subscription, {this.newAccount = false, this.interval = const Duration(seconds: 1)});

  final SubscriptionBackend backend;
  final Subscription subscription;
  final bool newAccount;
  final Duration interval;

  LoginStep _step = const LoginStep(phase: LoginPhase.starting);
  LoginStep get step => _step;

  // A known attempt that the engine has not reported as finished.
  String? _attemptId;
  Timer? _timer;
  bool _closed = false;
  bool _answering = false;
  int _misses = 0;

  // A retry supersedes the old attempt. An answer ACK also supersedes a poll
  // already in flight, even though it has the same host attempt ID.
  int _revision = 0;
  bool _current(int revision) => !_closed && revision == _revision;

  /// An answer to a prompt is on its way.
  bool get answering => _answering;

  /// Polls that failed in a row before the attempt is given up.
  static const maxMisses = 3;

  void _set(LoginStep step) {
    if (_closed) return;
    _step = step;
    notifyListeners();
  }

  Future<void> start() async {
    if (_closed) return;
    final revision = ++_revision;
    _timer?.cancel();
    _answering = false;
    var previous = _attemptId;
    _attemptId = null;
    _misses = 0;
    _set(const LoginStep(phase: LoginPhase.starting));
    try {
      // Let the host retire its loopback listener before asking for a fresh authorization URL.
      if (previous != null) {
        await backend.cancel(previous);
        if (!_current(revision)) return;
        previous = null;
      }
      final id = await backend.begin(subscription, newAccount: newAccount);
      if (!_current(revision)) {
        unawaited(backend.cancel(id).catchError((_) {}));
        return;
      }
      _attemptId = id;
    } catch (error) {
      if (!_current(revision)) return;
      _attemptId = previous; // A failed cancellation still belongs to this sheet.
      _set(LoginStep(phase: LoginPhase.failed, error: describeLoginError(error)));
      return;
    }
    await _poll();
  }

  Future<void> _poll() async {
    final revision = _revision;
    final id = _attemptId;
    if (_closed || id == null) return;
    try {
      final next = await backend.poll(id);
      if (!_current(revision)) return;
      _misses = 0;
      if (next.phase.finished) _attemptId = null;
      _set(next);
      if (next.phase.finished) return;
    } catch (error) {
      if (!_current(revision)) return;
      if (++_misses >= maxMisses) {
        _set(LoginStep(phase: LoginPhase.failed, error: describeLoginError(error)));
        return;
      }
    }
    _timer = Timer(interval, () => unawaited(_poll()));
  }

  /// Replies to a [LoginPhase.prompt], then polls right away.
  Future<void> answer(String value) async {
    final id = _attemptId;
    if (_closed || id == null || _answering) return;
    // Polling stays live while the host processes the answer.
    final revision = _revision;
    _answering = true;
    notifyListeners();
    Object? failure;
    try {
      await backend.answer(id, value);
    } catch (error) {
      failure = error;
    }
    if (!_current(revision)) return;
    _answering = false;
    if (id != _attemptId) return; // A poll already observed the host finish.
    _revision++;
    _timer?.cancel();
    if (failure != null) {
      _set(LoginStep(phase: LoginPhase.failed, error: describeLoginError(failure)));
      return;
    }
    notifyListeners();
    await _poll();
  }

  /// Stops polling and asks the engine to cancel an attempt not known to have finished.
  void close() {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    final id = _attemptId;
    if (id != null) unawaited(backend.cancel(id).catchError((_) {}));
  }

  @override
  void dispose() {
    close();
    super.dispose();
  }
}

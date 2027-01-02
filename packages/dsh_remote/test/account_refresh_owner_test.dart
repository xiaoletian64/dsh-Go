import 'dart:async';
import 'dart:convert';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:test/test.dart';

import 'support/fake_remote.dart';

class _Gate {
  final entered = Completer<void>();
  final released = Completer<void>();

  Future<void> wait() {
    entered.complete();
    return released.future;
  }

  void release() {
    if (!released.isCompleted) released.complete();
  }
}

Future<Object?> _outcome<T>(Future<T> future) =>
    future.then<Object?>((value) => value, onError: (Object error, StackTrace _) => error);

void main() {
  late FakeRemoteServer server;
  late MemorySecretStore secrets;
  late RemoteAccount account;

  RemoteAccount newAccount() => RemoteAccount(secrets: secrets, serverUrl: server.url);

  Future<RemoteUser> signIn() => account.loginWithPassword(FakeRemoteServer.account, FakeRemoteServer.password);

  String? storedCredentials() =>
      secrets.values.entries.where((entry) => entry.key.endsWith('.credentials')).firstOrNull?.value;

  setUp(() async {
    server = await FakeRemoteServer.start();
    secrets = MemorySecretStore();
    account = newAccount();
  });

  tearDown(() async {
    await account.close();
    await server.close();
  });

  for (final accepted in [true, false]) {
    test('a previous backend refresh (accepted: $accepted) cannot affect restoration after a new login', () async {
      await signIn();
      final replacement = newAccount();
      addTearDown(replacement.close);
      final gate = _Gate();
      addTearDown(gate.release);
      if (accepted) {
        server.beforeRefreshResponse = gate.wait;
      } else {
        server.beforeRefreshRequest = gate.wait;
      }
      final rotating = _outcome(account.refresh());
      await gate.entered.future;
      final current = await replacement.loginWithPassword(FakeRemoteServer.account, FakeRemoteServer.password);
      final committed = storedCredentials();
      gate.release();
      await rotating;

      expect(storedCredentials() == committed, isTrue, reason: 'the replacement sign-in owns the stored credentials');
      final restored = newAccount();
      addTearDown(restored.close);
      expect((await restored.currentUser())?.deviceId, current.deviceId);
      expect(await restored.listHosts(), isEmpty);
    });
  }

  test('two restored backends share one rotating refresh and retain a working login', () async {
    await signIn();
    final replacement = newAccount();
    addTearDown(replacement.close);
    await replacement.currentUser();
    final gate = _Gate();
    addTearDown(gate.release);
    server.beforeRefreshResponse = gate.wait;
    final first = _outcome(account.accessToken(forceRefresh: true));
    await gate.entered.future;
    final reconnected = _outcome(replacement.accessToken(forceRefresh: true));
    await Future<void>.delayed(Duration.zero);
    gate.release();
    final result = await first;
    expect(result is String, isTrue);
    expect(await reconnected == result, isTrue, reason: 'no second request with an already rotated refresh token');
    expect(await replacement.listHosts(), isEmpty);
    expect(server.refreshCount, 1);
    final restored = newAccount();
    addTearDown(restored.close);
    expect(await restored.currentUser(), isNotNull);
    expect(await restored.listHosts(), isEmpty);
  });

  test('a backend loaded before another rotation cannot reuse the old refresh token', () async {
    await signIn();
    final replacement = newAccount();
    addTearDown(replacement.close);
    await replacement.currentUser();
    await account.refresh();
    await replacement.refresh();
    expect(await replacement.listHosts(), isEmpty);
    final restored = newAccount();
    addTearDown(restored.close);
    expect(await restored.currentUser(), isNotNull);
    expect(await restored.listHosts(), isEmpty);
  });

  test('a backend restored while signed out cannot clear a newer login elsewhere', () async {
    expect(await account.currentUser(), isNull);
    final replacement = newAccount();
    addTearDown(replacement.close);
    await replacement.loginWithPassword(FakeRemoteServer.account, FakeRemoteServer.password);
    await account.logout();
    final restored = newAccount();
    addTearDown(restored.close);
    expect(await restored.currentUser(), isNotNull);
    expect(await restored.listHosts(), isEmpty);
  });

  test('logout on a second restored backend retires a pending refresh', () async {
    await signIn();
    final replacement = newAccount();
    addTearDown(replacement.close);
    await replacement.currentUser();
    final gate = _Gate();
    addTearDown(gate.release);
    server.beforeRefreshResponse = gate.wait;
    final rotating = _outcome(account.refresh());
    await gate.entered.future;
    await replacement.logout(revokeDevice: false);
    gate.release();
    await rotating;
    expect(await account.currentUser(), isNull);
    expect(storedCredentials(), isNull);
    final restored = newAccount();
    addTearDown(restored.close);
    expect(await restored.currentUser(), isNull);
  });

  test('late accepted refresh cannot restore an account after normal logout', () async {
    await signIn();
    // The server may reject an access token the client still considers fresh.
    // listHosts uses the production AUTH_INVALID -> forced-refresh path.
    server.expireAccessTokens();
    final gate = _Gate();
    addTearDown(gate.release);
    server.beforeRefreshResponse = gate.wait;
    final listing = _outcome(account.listHosts());
    await gate.entered.future;
    expect(server.refreshCount, 1);

    // Normal revokeDevice:true logout does not wait for a forced refresh when
    // its cached token is locally fresh; failed best-effort revoke still exits.
    await account.logout();
    expect(await account.currentUser(), isNull);
    expect(storedCredentials(), isNull);
    gate.release();
    await listing;

    expect(await account.currentUser(), isNull, reason: 'a retired refresh must not sign the user back in');
    expect(storedCredentials(), isNull);
    final restored = newAccount();
    addTearDown(restored.close);
    expect(await restored.currentUser(), isNull);
  });

  test('late successful refresh keeps a subsequent password sign-in', () async {
    await signIn();
    final gate = _Gate();
    addTearDown(gate.release);
    server.beforeRefreshResponse = gate.wait;
    final refreshing = _outcome(account.accessToken(forceRefresh: true));
    await gate.entered.future;

    await signIn();
    final latestToken = await account.accessToken();
    final latestRecord = storedCredentials();
    gate.release();
    await refreshing;

    expect(await account.accessToken(), latestToken, reason: 'the completed sign-in owns the current token');
    expect(storedCredentials(), latestRecord);
    expect(await account.listHosts(), isEmpty);
  });

  test('late refused refresh cannot erase a subsequent password sign-in', () async {
    await signIn();
    final gate = _Gate();
    addTearDown(gate.release);
    server.beforeRefreshRequest = gate.wait;
    final refreshing = _outcome(account.accessToken(forceRefresh: true));
    await gate.entered.future;

    final latestUser = await signIn();
    final latestToken = await account.accessToken();
    final latestRecord = storedCredentials();
    // Registration really replaces that device's old tokens in this existing
    // HTTP fixture. The delayed old refresh naturally receives AUTH_INVALID.
    gate.release();
    final result = await refreshing;
    expect(result, isA<RemoteConnectException>());
    expect(await account.currentUser(), isNotNull, reason: 'an old refusal does not revoke the new sign-in');
    expect((await account.currentUser())!.deviceId, latestUser.deviceId);
    expect(await account.accessToken(), latestToken);
    expect(storedCredentials(), latestRecord);
    expect(await account.listHosts(), isEmpty);
  });

  test('a new sign-in starts its own refresh and old completion keeps its single-flight', () async {
    await signIn();
    final oldGate = _Gate();
    addTearDown(oldGate.release);
    server.beforeRefreshResponse = oldGate.wait;
    final old = _outcome(account.accessToken(forceRefresh: true));
    await oldGate.entered.future;
    await signIn();

    final currentGate = _Gate();
    addTearDown(currentGate.release);
    server.beforeRefreshResponse = currentGate.wait;
    final current = _outcome(account.accessToken(forceRefresh: true));
    // This call's restore continuation is queued before releasing the old
    // response. It must not join a refresh of the preceding credentials.
    oldGate.release();
    final startedOwnRefresh = await Future.any([
      currentGate.entered.future.then((_) => true),
      current.then((_) => false),
    ]);
    expect(startedOwnRefresh, isTrue, reason: 'new credentials need their own token rotation');
    await old;
    final concurrent = _outcome(account.accessToken(forceRefresh: true));
    currentGate.release();
    final results = await Future.wait([current, concurrent]);
    expect(results.first, isA<String>());
    expect(results.last, results.first);
    expect(server.refreshCount, 2, reason: 'old completion must not clear the newer in-flight rotation');
    expect(await account.accessToken(), results.first);
    expect(await account.listHosts(), isEmpty);
  });

  test('current refresh remains single-flight and persists its rotated token', () async {
    final user = await signIn();
    final previous = await account.accessToken();
    final gate = _Gate();
    addTearDown(gate.release);
    server.beforeRefreshResponse = gate.wait;
    final first = account.accessToken(forceRefresh: true);
    await gate.entered.future;
    final second = account.accessToken(forceRefresh: true);
    gate.release();
    final tokens = await Future.wait([first, second]);
    expect(tokens.first, isNot(previous));
    expect(tokens.last, tokens.first);
    expect(server.refreshCount, 1);
    expect(await account.accessToken(), tokens.first);
    final restored = newAccount();
    addTearDown(restored.close);
    expect((await restored.currentUser())!.deviceId, user.deviceId);
    expect(await restored.accessToken(), tokens.first);
  });

  test('a current nonretryable refresh refusal still removes its credentials', () async {
    final user = await signIn();
    final record = jsonDecode(storedCredentials()!) as Map<String, dynamic>;
    // Consume this synthetic token through the real public REST API. Reusing
    // it then follows the fixture's existing token-family rejection contract.
    await account.api.refresh(user.deviceId, record['refreshToken'] as String);
    await expectLater(
      account.refresh(),
      throwsA(isA<RemoteConnectException>().having((error) => error.failure.code, 'code', 'ACCOUNT_AUTH_REQUIRED')),
    );
    expect(await account.currentUser(), isNull);
    expect(storedCredentials(), isNull);
  });
}

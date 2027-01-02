import 'dart:async';

import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/easter_egg_state.dart';
import 'package:dsh_app/state/stargazer_verify_state.dart';
import 'package:dsh_app/state/workshop_account_state.dart';
import 'package:dsh_app/whale_island/whale_island_client.dart';
import 'package:dsh_app/whale_island/whale_island_dna.dart';
import 'package:dsh_app/workshop/workshop_models.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Account extends WorkshopAccountController {
  WorkshopAccountState _signedIn(int id) => WorkshopAccountState(
    phase: WorkshopAccountPhase.signedIn,
    id: id,
    login: 'account-$id',
    credential: WorkshopAccountCredential('test-$id'),
  );

  @override
  WorkshopAccountState build() => _signedIn(1);

  void signIn(int id) => state = _signedIn(id);
}

WhaleIslandClaimResult _claim(int id) => WhaleIslandClaimResult(
  serialNo: id,
  githubId: id,
  handle: 'account-$id',
  dna: WhaleIslandDna.defaultPreview,
  dnaHash: 'fixture',
  claimedAt: '2026-11-01T00:00:00Z',
  totalClaimed: 2,
);

void main() {
  late ProviderContainer container;
  late _Account account;
  late StargazerVerifyController verification;
  late Completer<({bool starred, int? starredAtMs})> check;
  late Completer<WhaleIslandClaimResult> result;
  late int claims;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    account = _Account();
    check = Completer();
    result = Completer();
    claims = 0;
    container = ProviderContainer(
      overrides: [
        workshopAccountProvider.overrideWith(() => account),
        workshopAccountStoreProvider.overrideWithValue(MemorySecretStore()),
        stargazerRepoCheckProvider.overrideWithValue((_, _) => check.future),
        whaleIslandClaimProvider.overrideWithValue((_, _) async => ++claims == 1 ? await result.future : _claim(2)),
      ],
    );
    addTearDown(container.dispose);
    await container.read(easterEggProvider.notifier).ready;
    container.listen(stargazerVerifyProvider, (_, _) {});
    verification = container.read(stargazerVerifyProvider.notifier);
  });

  for (final revoked in [false, true]) {
    test('a late star check cannot claim or sign out the replacement account (revoked: $revoked)', () async {
      final pending = verification.verifySignedInAccount();
      account.signIn(2);
      result.complete(_claim(1));
      if (revoked) {
        check.completeError(const WorkshopException('workshop_account_auth_invalid'));
      } else {
        check.complete((starred: true, starredAtMs: null));
      }
      expect(await pending, isFalse);
      expect(claims, 0);
      expect(container.read(workshopAccountProvider).id, 2);
      expect(container.read(easterEggProvider).stargazer, isNull);
      expect(container.read(stargazerVerifyProvider).phase, StargazerVerifyPhase.idle);
    });

    test('a late island response cannot replace a newer number or login (revoked: $revoked)', () async {
      final pending = verification.syncWhaleIslandClaim();
      expect(claims, 1);
      account.signIn(2);
      expect(await verification.syncWhaleIslandClaim(), isTrue);
      if (revoked) {
        result.completeError(const WhaleIslandClaimException(WhaleIslandClaimError.unauthorized));
      } else {
        result.complete(_claim(1));
      }
      expect(await pending, isFalse);
      expect(container.read(workshopAccountProvider).id, 2);
      expect(container.read(easterEggProvider).stargazer?.serialNo, 2);
      final state = container.read(stargazerVerifyProvider);
      expect(state.checkedLogin, 'account-2');
      expect(state.claimError, isNull);
      expect(state.syncingClaim, isFalse);
    });
  }

  test('a rejected current credential still asks the user to sign in again', () async {
    final pending = verification.syncWhaleIslandClaim();
    result.completeError(const WhaleIslandClaimException(WhaleIslandClaimError.unauthorized));
    expect(await pending, isFalse);
    expect(container.read(workshopAccountProvider).phase, WorkshopAccountPhase.signedOut);
    expect(container.read(stargazerVerifyProvider).claimError, WhaleIslandClaimError.unauthorized);
  });

  test('a new login for the same account is independent of the rejected credential', () async {
    final pending = verification.syncWhaleIslandClaim();
    account.signIn(1);
    result.completeError(const WhaleIslandClaimException(WhaleIslandClaimError.unauthorized));
    expect(await pending, isFalse);
    expect(container.read(workshopAccountProvider).id, 1);
    expect(container.read(stargazerVerifyProvider).syncingClaim, isFalse);
    expect(container.read(stargazerVerifyProvider).claimError, isNull);
  });
}

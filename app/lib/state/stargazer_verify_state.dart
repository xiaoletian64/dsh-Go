// Verifies a person's GitHub Star on `ccch1mneyyy/dsh-go` using the zero-scope
// GitHub OAuth credential shared with Creative Workshop (`workshopAccountProvider`),
// then claims their global sequential Whale Island number & authoritative DNA.

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../companion/social/social_identity.dart';
import '../update/update_config.dart' show updateRepo;
import '../whale_island/whale_island_client.dart';
import '../workshop/workshop_models.dart';
import 'easter_egg_state.dart';
import 'star_prompt.dart';
import 'workshop_account_state.dart';

enum StargazerVerifyPhase { idle, checking, notStarred, authRequired, unconfigured, networkError, verified }

class StargazerVerifyState {
  const StargazerVerifyState({
    this.phase = StargazerVerifyPhase.idle,
    this.checkedLogin,
    this.newlyForged = false,
    this.syncingClaim = false,
    this.claimError,
  });

  final StargazerVerifyPhase phase;
  final String? checkedLogin;
  final bool newlyForged;

  /// True while an explicit or follow-up `/api/island/claim` call is in flight.
  final bool syncingClaim;

  /// Non-null when Star `204` succeeded but `/api/island/claim` could not complete.
  final WhaleIslandClaimError? claimError;
}

/// Injectable backend check for widget tests; defaults to real `GitHubDeviceFlow.checkRepoStarred`.
typedef StargazerRepoCheck = Future<({bool starred, int? starredAtMs})> Function(Ref ref, String token);

/// Injectable Whale Island claim call for tests; defaults to `WhaleIslandClient.claim`.
typedef WhaleIslandClaimCheck = Future<WhaleIslandClaimResult> Function(Ref ref, String token);

final stargazerRepoCheckProvider = Provider<StargazerRepoCheck>((_) {
  return (ref, token) => ref.read(workshopGitHubProvider).checkRepoStarred(token, updateRepo);
});

final whaleIslandClaimProvider = Provider<WhaleIslandClaimCheck>((_) {
  return (ref, token) async {
    final client = ref.read(whaleIslandClientProvider);
    final credential = ref.read(workshopAccountProvider).credential;
    final identityState = ref.read(socialIdentityProvider);
    if (identityState.hasError && !identityState.isLoading) {
      ref.invalidate(socialIdentityProvider);
    }
    final identity = await ref.read(socialIdentityProvider.future);
    if (!ref.mounted || !identical(credential, ref.read(workshopAccountProvider).credential)) {
      throw const WhaleIslandClaimException(WhaleIslandClaimError.unauthorized);
    }
    return client.claim(token, fishId: identity.fishId);
  };
});

final stargazerVerifyProvider = NotifierProvider.autoDispose<StargazerVerifyController, StargazerVerifyState>(
  StargazerVerifyController.new,
);

class StargazerVerifyController extends Notifier<StargazerVerifyState> {
  @override
  StargazerVerifyState build() {
    ref.listen(workshopAccountProvider.select((account) => account.credential), (_, _) {
      if (state.syncingClaim || state.phase == StargazerVerifyPhase.checking) state = _saved();
    });
    return _saved();
  }

  // A fresh sign-in, even with the same login, owns a different credential.
  bool _current(WorkshopAccountCredential credential) =>
      ref.mounted && identical(credential, ref.read(workshopAccountProvider).credential);

  StargazerVerifyState _saved() {
    final existing = ref.read(easterEggProvider).stargazer;
    if (existing != null) {
      return StargazerVerifyState(phase: StargazerVerifyPhase.verified, checkedLogin: existing.login);
    }
    return const StargazerVerifyState();
  }

  /// Verifies the signed-in GitHub account's star status and claims their Whale Island.
  ///
  /// Returns `true` when GitHub `204` succeeds (even if the Whale Island registry is
  /// temporarily unreachable; in that case [StargazerVerifyState.claimError] surfaces a
  /// recoverable sync action instead of locking out the verified star).
  Future<bool> verifySignedInAccount() async {
    final account = ref.read(workshopAccountProvider);
    final credential = account.credential;
    final id = account.id;
    final login = account.login;
    if (account.phase != WorkshopAccountPhase.signedIn || credential == null || id == null || login == null) {
      state = const StargazerVerifyState(phase: StargazerVerifyPhase.authRequired);
      return false;
    }

    state = StargazerVerifyState(phase: StargazerVerifyPhase.checking, checkedLogin: login);
    try {
      final check = ref.read(stargazerRepoCheckProvider);
      final res = await check(ref, credential.token);
      if (!_current(credential)) return false;
      if (!res.starred) {
        state = StargazerVerifyState(phase: StargazerVerifyPhase.notStarred, checkedLogin: login);
        return false;
      }

      final egg = ref.read(easterEggProvider.notifier);
      await egg.ready;
      if (!_current(credential)) return false;
      final newlyForged = egg.recordVerifiedStargazer(githubId: id, login: login, starredAtMs: res.starredAtMs);
      unawaited(ref.read(starPromptProvider.notifier).finish());

      final claimError = await _claimIsland(credential);
      if (!_current(credential)) return false;
      state = StargazerVerifyState(
        phase: StargazerVerifyPhase.verified,
        checkedLogin: login,
        newlyForged: newlyForged,
        claimError: claimError,
      );
      return true;
    } on WorkshopException catch (e) {
      if (!_current(credential)) return false;
      if (e.code == 'workshop_account_auth_invalid') {
        state = const StargazerVerifyState(phase: StargazerVerifyPhase.authRequired);
        await ref.read(workshopAccountProvider.notifier).markInvalid();
        return false;
      }
      state = StargazerVerifyState(
        phase: e.code == 'workshop_account_unconfigured' || e.code == 'workshop_unconfigured'
            ? StargazerVerifyPhase.unconfigured
            : StargazerVerifyPhase.networkError,
        checkedLogin: login,
      );
      return false;
    } on Object {
      if (_current(credential)) {
        state = StargazerVerifyState(phase: StargazerVerifyPhase.networkError, checkedLogin: login);
      }
      return false;
    }
  }

  /// Retries claiming the global sequential number & authoritative DNA for a
  /// Stargazer whose local star is already verified.
  Future<bool> syncWhaleIslandClaim() async {
    final account = ref.read(workshopAccountProvider);
    final credential = account.credential;
    final login = account.login ?? ref.read(easterEggProvider).stargazer?.login;
    if (account.phase != WorkshopAccountPhase.signedIn || credential == null) {
      state = StargazerVerifyState(
        phase: ref.read(easterEggProvider).isStargazer
            ? StargazerVerifyPhase.verified
            : StargazerVerifyPhase.authRequired,
        checkedLogin: login,
        claimError: WhaleIslandClaimError.unauthorized,
      );
      return false;
    }

    state = StargazerVerifyState(phase: StargazerVerifyPhase.verified, checkedLogin: login, syncingClaim: true);
    final claimError = await _claimIsland(credential);
    if (!_current(credential)) return false;
    state = StargazerVerifyState(
      phase: StargazerVerifyPhase.verified,
      checkedLogin: login,
      syncingClaim: false,
      claimError: claimError,
    );
    if (claimError == WhaleIslandClaimError.unauthorized) {
      await ref.read(workshopAccountProvider.notifier).markInvalid();
    }
    return claimError == null;
  }

  Future<WhaleIslandClaimError?> _claimIsland(WorkshopAccountCredential credential) async {
    try {
      final claim = await ref.read(whaleIslandClaimProvider)(ref, credential.token);
      if (!_current(credential)) return null;
      final egg = ref.read(easterEggProvider.notifier);
      await egg.ready;
      if (_current(credential)) egg.recordWhaleIslandClaim(claim);
      return null;
    } on WhaleIslandClaimException catch (e) {
      return e.error;
    } on Object {
      return WhaleIslandClaimError.networkError;
    }
  }
}

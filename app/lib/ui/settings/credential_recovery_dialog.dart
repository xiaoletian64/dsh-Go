import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../secrets/secure_storage.dart';
import '../../state/android_features.dart';
import '../../state/credential_recovery.dart';
import '../common/confirm_dialog.dart';
import '../common/brief_notice.dart';

/// Says what clearing the saved credentials takes away and, on the person's
/// word, clears them.
Future<void> confirmCredentialRecovery(BuildContext context, WidgetRef ref) async {
  final l10n = context.l10n;
  final recovery = ref.read(credentialRecoveryProvider);
  final ok = await showConfirm(
    context,
    title: l10n.harmonyCredentialsUnreadable,
    body: l10n.harmonyCredentialsClearBody,
    action: l10n.harmonyCredentialsClearAction,
    danger: true,
  );
  if (!ok || !context.mounted) return;
  Feel.thud();
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    await recovery.recover();
    messenger?.showBriefNotice(l10n.harmonyCredentialsCleared);
  } catch (_) {
    messenger?.showBriefNotice(l10n.harmonyCredentialsClearFailed);
  }
}

/// True when the platform gave us a specific recovery step. On Linux use
/// libsecret's error code alone, without surfacing the native error details.
Future<bool> offerCredentialRecovery(BuildContext context, WidgetRef ref, Object error) async {
  final os = ref.read(operatingSystemProvider);
  if (os == 'linux' && error is PlatformException) {
    final hint = switch (error.code) {
      'Libsecret error' => context.l10n.shellLinuxKeyringUnavailable,
      'KeyringLocked' => context.l10n.shellLinuxKeyringLocked,
      _ => null,
    };
    if (hint == null) return false;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(hint)));
    return true;
  }
  if (os != 'ohos' || !credentialsUnreadable(error)) return false;
  await confirmCredentialRecovery(context, ref);
  return true;
}

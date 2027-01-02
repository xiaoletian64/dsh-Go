import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../remote/ssh/ssh_link.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../common/app_dialog.dart';
import '../common/confirm_dialog.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// "信任这台主机？" — trust on first use. Shows the fingerprint to compare and
/// how to read it on the computer. Returns true to pin and continue.
Future<bool> confirmHostKey(BuildContext context, HostKeyPrompt prompt) async {
  final ok = await showAppDialog<bool>(
    context: context,
    builder: (_) => HostKeyDialog(prompt: prompt),
  );
  return ok ?? false;
}

class HostKeyDialog extends StatelessWidget {
  const HostKeyDialog({super.key, required this.prompt});

  final HostKeyPrompt prompt;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final key = prompt.key;
    final pubFile = switch (key.shortType) {
      'RSA' => 'ssh_host_rsa_key.pub',
      'ECDSA' => 'ssh_host_ecdsa_key.pub',
      _ => 'ssh_host_ed25519_key.pub',
    };
    final command = 'ssh-keygen -lf /etc/ssh/$pubFile';
    final instruction = l10n.remoteHostKeyVerifyCommand(command).split(command);
    return ConfirmDialog(
      title: l10n.remoteHostKeyTrustTitle,
      body: l10n.remoteHostKeyFirstConnection(prompt.hostName, prompt.address),
      action: l10n.remoteHostKeyTrustConnect,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GestureDetector(
            onLongPress: () => Clipboard.setData(ClipboardData(text: key.fingerprint)),
            child: _FingerprintWell(key.fingerprint, type: key.shortType),
          ),
          const SizedBox(height: 12),
          Text.rich(
            TextSpan(
              style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary, height: 1.6),
              children: [
                TextSpan(text: instruction.first),
                TextSpan(
                  text: command,
                  style: AppType.monoLabel(color: scheme.onSurfaceVariant),
                ),
                TextSpan(text: instruction.last),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The fingerprint to compare, set apart as code.
class _FingerprintWell extends StatelessWidget {
  const _FingerprintWell(this.fingerprint, {this.type});

  final String fingerprint;

  /// The key's type over a long SSH fingerprint; a Remote one is short and stands alone, larger.
  final String? type;

  @override
  Widget build(BuildContext context) {
    final colors = DshColors.of(context);
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: colors.codeWellBg,
        shape: Squircle.border(AppShape.md, side: BorderSide(color: colors.codeWellBorder, width: 0.5)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Column(
          crossAxisAlignment: type == null ? CrossAxisAlignment.center : CrossAxisAlignment.start,
          children: [
            if (type case final type?) ...[
              Text(type, style: AppType.monoLabel(color: colors.textTertiary)),
              const SizedBox(height: 4),
            ],
            SelectableText(
              fingerprint,
              style: type == null
                  ? AppType.mono(size: 18, color: colors.codeWellFg, height: 1.3, weight: FontWeight.w500)
                  : AppType.mono(size: 13, color: colors.codeWellFg, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }
}

/// Ensures [config] has a pinned SSH host key (read key → ask → pin), so
/// background reconnects and concurrent Hive membership never need to prompt.
/// Returns false when the person backed out or fetching the key failed.
Future<bool> ensureSshHostKeyPinned(BuildContext context, WidgetRef ref, SshHostConfig config) async {
  if (config.hostKeyFingerprint != null && config.hostKeyFingerprint!.isNotEmpty) return true;
  final hosts = ref.read(hostsProvider.notifier);
  final transportFactory = ref.read(sshTransportFactoryProvider);
  // Desktop sections have their own Navigator. Keep progress and confirmation
  // on one dialog so completing a read never pops a section or another route.
  final cancelled = Completer<void>();
  Future<PresentedHostKey>? reading;
  PresentedHostKey? key;
  final ok = await showAppDialog<bool>(
    context: context,
    builder: (dialog) => FutureBuilder<PresentedHostKey>(
      future: reading ??= fetchHostKey(config, transportFactory: transportFactory, cancelled: cancelled.future),
      builder: (dialog, snapshot) {
        if (snapshot.data case final presented?) {
          key = presented;
          return HostKeyDialog(
            prompt: HostKeyPrompt(hostName: config.name, address: config.address, key: presented),
          );
        }
        if (snapshot.error case final error?) {
          return _KeyReading(
            leading: Icon(AppIcons.error, size: 28, color: DshColors.of(dialog).danger),
            text: error is HostLinkError ? error.message : dialog.l10n.remoteErrReadFingerprint,
            button: dialog.l10n.commonClose,
          );
        }
        return _KeyReading(
          leading: const SizedBox.square(dimension: 22, child: CircularProgressIndicator(strokeWidth: 2.2)),
          text: dialog.l10n.remoteHostKeyReading,
          button: dialog.l10n.commonCancel,
        );
      },
    ),
  );
  cancelled.complete();
  final confirmed = key;
  if (ok != true || confirmed == null || !context.mounted) return false;
  return hosts.pinHostKey(config, confirmed);
}

/// Makes [host] the active host. An SSH host whose key was never confirmed
/// is checked first (read key → ask → pin), so background reconnects never
/// need to ask. Returns false when the person backed out or it failed.
Future<bool> activateHost(BuildContext context, WidgetRef ref, HostRef host) async {
  if (host.kind == HostKind.ssh) {
    final config = ref.read(hostsProvider).sshById(host.id);
    if (config == null) return false;
    if (!await ensureSshHostKeyPinned(context, ref, config)) return false;
  }
  if (host.kind == HostKind.relay) {
    var relay = ref.read(relayAccountProvider).value?.hostById(host.id);
    if (relay != null && relay.trust != RelayTrust.pinned) {
      // Show the key the Server reports right now, not a stale listing.
      await ref.read(relayAccountProvider.notifier).refresh();
      relay = ref.read(relayAccountProvider).value?.hostById(host.id) ?? relay;
    }
    final target = relay;
    if (target != null && target.trust != RelayTrust.pinned && target.trust != RelayTrust.unknown) {
      final changed = target.trust == RelayTrust.keyChanged;
      if (!context.mounted) return false;
      final ok = await showAppDialog<bool>(
        context: context,
        builder: (_) => RelayTrustDialog(host: target, keyChanged: changed),
      );
      if (ok != true) return false;
      final backend = ref.read(relayBackendProvider);
      if (changed) {
        await backend.forgetHost(target);
      } else {
        backend.approveHost(target);
      }
    }
  }
  ref.read(activeHostProvider.notifier).select(host);
  return true;
}

/// First connect to a DSH Remote host (compare the identity fingerprint with
/// the one the computer's remote plugin shows), or re-trust after its key
/// changed.
class RelayTrustDialog extends StatelessWidget {
  const RelayTrustDialog({super.key, required this.host, this.keyChanged = false});

  final RelayHost host;
  final bool keyChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final body = keyChanged ? l10n.remoteRelayKeyChangedBody(host.name) : l10n.remoteRelayKeyFirstBody(host.name);
    return ConfirmDialog(
      title: keyChanged ? l10n.remoteHostKeyChangedTitle : l10n.remoteHostKeyTrustTitle,
      body: keyChanged ? null : body,
      action: keyChanged ? l10n.remoteHostKeyTrustAgain : l10n.remoteHostKeyTrustConnect,
      danger: keyChanged,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [if (keyChanged) _ChangedWarning(body), if (host.fingerprint case final fp?) _FingerprintWell(fp)],
      ),
    );
  }
}

/// Someone may be posing as the host: in the danger colours, above the new fingerprint.
class _ChangedWarning extends StatelessWidget {
  const _ChangedWarning(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final colors = DshColors.of(context);
    return DecoratedBox(
      decoration: ShapeDecoration(color: colors.dangerContainer, shape: Squircle.border(AppShape.md)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(AppIcons.securityWarning, size: 20, color: colors.onDangerContainer),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                text,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: colors.onDangerContainer),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The dialog while the host's key is read, and when it couldn't be.
class _KeyReading extends StatelessWidget {
  const _KeyReading({required this.leading, required this.text, required this.button});

  final Widget leading;
  final String text;
  final String button;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      constraints: const BoxConstraints(minWidth: 280, maxWidth: ConfirmDialog.maxWidth),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 28, 20, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            leading,
            const SizedBox(height: 16),
            Text(text, textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 12),
            TextButton(onPressed: () => Navigator.pop(context, false), child: Text(button)),
          ],
        ),
      ),
    );
  }
}

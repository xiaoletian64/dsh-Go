import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../runtime/runtime_state.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../../state/ssh_retention.dart';
import '../../state/notify_state.dart' show appForegroundProvider;
import '../common/status_dot.dart';
import '../engine/engine_status.dart';
import '../theme/app_icons.dart';

/// Keep presence fresh only while a host list is on screen. Checking the
/// relay directory never opens an SSH connection or changes the active host.
void watchRelayPresence(BuildContext context, WidgetRef ref) {
  if (ModalRoute.isCurrentOf(context) != false) ref.watch(_relayPresenceProvider);
}

final _relayPresenceProvider = Provider.autoDispose<void>((ref) {
  if (!ref.watch(appForegroundProvider)) return;
  void refresh() {
    if (!ref.mounted) return;
    final account = ref.read(relayAccountProvider);
    if (account.isLoading || account.value?.refreshing == true) return;
    unawaited(ref.read(relayAccountProvider.notifier).refresh());
  }

  // A cold account already fetches the directory in its own build.
  if (ref.read(relayAccountProvider).hasValue) {
    WidgetsBinding.instance.addPostFrameCallback((_) => refresh());
  }
  final timer = Timer.periodic(const Duration(seconds: 30), (_) => refresh());
  ref.onDispose(timer.cancel);
});

/// Dot + words for a host's state. Colour is never the only signal.
class HostStatusView {
  const HostStatusView(this.tone, this.label);

  final StatusTone tone;
  final String label;

  static HostStatusView ofLink(HostLinkStatus status) => switch (status.phase) {
    HostLinkPhase.idle => HostStatusView(StatusTone.idle, appL10n.commonNotConnected),
    HostLinkPhase.connecting => HostStatusView(
      StatusTone.busy,
      status.step == null ? appL10n.remoteConnecting : '${status.step!.label}…',
    ),
    HostLinkPhase.connected => HostStatusView(StatusTone.ok, appL10n.remoteConnected),
    HostLinkPhase.reconnecting => HostStatusView(StatusTone.warn, appL10n.remoteReconnecting),
    HostLinkPhase.failed => HostStatusView(StatusTone.error, appL10n.commonConnectionFailed),
  };

  static HostStatusView ofRelayHost(RelayHost host) => host.online
      ? HostStatusView(StatusTone.ok, appL10n.remoteOnline)
      : HostStatusView(StatusTone.idle, appL10n.remoteOffline);
}

/// Only interrupt a pending retry or a recoverable failure. Trust and
/// credential changes still need the host details page.
bool watchHostRetry(WidgetRef ref, HostRef host) =>
    !host.isLocal &&
    !host.isThisComputer &&
    ref.watch(hostLinkStatusProvider(host).select((status) => status.value?.canRetry == true));

HostStatusView? watchInactiveSsh(WidgetRef ref, String id) {
  if (ref.watch(retainSshProvider).value != true) return null;
  return switch (ref.watch(sshPresenceProvider(id))) {
    null => HostStatusView(StatusTone.idle, appL10n.commonNotConnected),
    HostLinkPhase.idle => HostStatusView(StatusTone.error, appL10n.remoteSshReleased),
    final phase => HostStatusView.ofLink(HostLinkStatus(phase)),
  };
}

/// Live status of [host]: the engine for 本机, the link for remote hosts.
HostStatusView watchHostStatus(WidgetRef ref, HostRef host, {bool showRelayPath = false}) {
  if (host.isLocal) {
    final view = EngineStatusView.of(ref.watch(localRuntimeProvider));
    return HostStatusView(view.tone, view.label);
  }
  final snapshot = ref.watch(hostLinkStatusProvider(host));
  final status = (snapshot.isLoading || snapshot.hasError ? null : snapshot.value) ?? HostLinkStatus.idle;
  if (showRelayPath && host.kind == HostKind.relay && status.isConnected) {
    final path = status.network?.path ?? status.path;
    if (path != null) return HostStatusView(StatusTone.ok, path.label);
  }
  return HostStatusView.ofLink(status);
}

IconData hostKindIcon(HostKind kind) => switch (kind) {
  HostKind.local => AppIcons.thisPhone,
  HostKind.ssh => AppIcons.sshHost,
  HostKind.direct => AppIcons.link,
  HostKind.relay || HostKind.computer => AppIcons.computer,
};

/// Identity tint per kind (one of the 8 fixed pairs), so rows read as a set.
int hostKindTint(HostKind kind) => switch (kind) {
  HostKind.local => 0,
  HostKind.ssh => 6,
  HostKind.direct => 4,
  HostKind.relay || HostKind.computer => 1,
};

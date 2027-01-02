import 'package:dsh_remote/dsh_remote.dart' show RemoteDirectTiming;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../remote/link_status.dart';
import '../../state/android_features.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../../state/remote_transport.dart';
import '../common/app_sheet.dart';
import '../common/expand_reveal.dart';
import '../common/list_page_row.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

String transportHint(L10n l10n, RemoteTransportPreference? preference, {bool details = false}) => switch (preference) {
  RemoteTransportPreference.skipTurn => l10n.remoteTransportSkipTurnHint,
  RemoteTransportPreference.turnFirst => l10n.remoteTransportTurnHint,
  RemoteTransportPreference.relayOnly => l10n.remoteTransportRelayHint,
  _ => details ? l10n.remoteNetworkAutomatic : l10n.remoteTransportAutoHint,
};

Future<void> showRemoteNetworkDetails(BuildContext context, HostRef host) =>
    showAppSheet<void>(context, isScrollControlled: true, builder: (_) => RemoteNetworkDetailsSheet(host: host));

/// Only route names, timings and IP/protocol enums reach this surface.
/// Candidate addresses, credentials and raw errors never belong in this sheet.
class RemoteNetworkDetailsSheet extends ConsumerStatefulWidget {
  const RemoteNetworkDetailsSheet({super.key, required this.host});

  final HostRef host;

  @override
  ConsumerState<RemoteNetworkDetailsSheet> createState() => _RemoteNetworkDetailsSheetState();
}

class _RemoteNetworkDetailsSheetState extends ConsumerState<RemoteNetworkDetailsSheet> {
  bool _measuring = false;
  bool _failed = false;

  Future<void> _measure() async {
    final link = ref.read(hostLinkProvider(widget.host));
    if (link is! NetworkInspectableHostLink) {
      setState(() => _failed = true);
      return;
    }
    setState(() {
      _measuring = true;
      _failed = false;
    });
    try {
      final result = await (link as NetworkInspectableHostLink).inspectNetwork();
      if (!mounted || !identical(ref.read(hostLinkProvider(widget.host)), link)) return;
      if (ref.read(hostLinkStatusProvider(widget.host)).value?.isConnected != true) return;
      setState(() => _failed = result == null || result.roundTripTime == null);
    } catch (_) {
      if (mounted && identical(ref.read(hostLinkProvider(widget.host)), link)) {
        setState(() => _failed = true);
      }
    } finally {
      if (mounted) setState(() => _measuring = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context), colors = DshColors.of(context);
    final note = theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary);
    final status = ref.watch(hostLinkStatusProvider(widget.host)).value ?? HostLinkStatus.idle;
    final name = ref.watch(hostNameProvider(widget.host)) ?? l10n.commonRemoteHost;
    final relay = widget.host.kind == HostKind.relay;
    // No WebRTC there (hostsProvider's peer connector): the relay isn't a fallback.
    final ohos = ref.watch(operatingSystemProvider) == 'ohos';
    final policy = relay && !ohos ? ref.watch(remoteTransportProvider).value : null;
    final routeHint = !relay
        ? l10n.hostDetailsSshNetworkHint
        : ohos
        ? l10n.harmonyNetworkRelayOnly
        : [
            transportHint(l10n, policy?.mode, details: true),
            if (policy?.cellularRelay == true) l10n.remoteCellularRelayHint,
          ].join(' ');
    final connected = status.isConnected;
    final network = connected && relay ? status.network : null;
    final path = connected && relay ? network?.path ?? status.path : null;
    final canRetryDirect =
        !ohos &&
        (path == RelayPath.turn || path == RelayPath.relay) &&
        (policy?.mode == RemoteTransportPreference.automatic || policy?.mode == RemoteTransportPreference.skipTurn) &&
        network?.fallbackReason != 'webrtcUnavailable';
    final observedAt = network?.observedAt?.toLocal();
    final material = MaterialLocalizations.of(context);
    final observedLabel = observedAt == null
        ? null
        : '${material.formatCompactDate(observedAt)} ${material.formatTimeOfDay(TimeOfDay.fromDateTime(observedAt), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context))}';
    String timing(Duration? value) =>
        value == null ? l10n.remoteNetworkUnmeasured : l10n.remoteNetworkMilliseconds(value.inMilliseconds);
    String ipVersion(NetworkIpVersion? value) => switch (value) {
      NetworkIpVersion.ipv4 => 'IPv4',
      NetworkIpVersion.ipv6 => 'IPv6',
      null => l10n.remoteNetworkUnknownPath,
    };
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetHeader(
              l10n.remoteNetworkDetails,
              actions: [
                if (status.canRetry)
                  SheetIconButton(
                    icon: AppIcons.reconnecting,
                    tooltip: l10n.shellRetryNow,
                    onPressed: () => ref.read(remoteConnectionProvider(widget.host).notifier).retry(),
                  ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 12),
              child: Text(
                routeHint,
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ),
            SheetGroup(
              children: [
                _NetworkValue(label: l10n.remoteHost, value: name),
                _NetworkValue(label: l10n.hostDetailsConnectionType, value: relay ? 'DSH Remote' : 'SSH'),
                _NetworkValue(label: l10n.commonStatus, value: status.summary),
                if (status.error case final error? when !connected)
                  _NetworkValue(
                    label: l10n.remoteNetworkLastError,
                    value: [
                      error.message,
                      ?error.diagnosticCode?.name,
                      if (error.closeCode case final code?) 'WS $code',
                    ].join(' · '),
                  ),
                if (status.nextRetryAt?.toLocal() case final time?)
                  _NetworkValue(
                    label: l10n.remoteNetworkNextRetry,
                    value: [time.hour, time.minute, time.second].map((n) => n.toString().padLeft(2, '0')).join(':'),
                  ),
                _NetworkValue(
                  label: l10n.remoteNetworkCurrentPath,
                  value: connected && widget.host.kind == HostKind.ssh
                      ? 'SSH'
                      : path?.label ?? l10n.remoteNetworkUnknownPath,
                ),
                _NetworkValue(label: l10n.remoteNetworkConnectDuration, value: timing(network?.connectDuration)),
                _NetworkValue(label: l10n.remoteNetworkRoundTripTime, value: timing(network?.roundTripTime)),
                if (relay && connected && path != null && path != RelayPath.relay) ...[
                  _NetworkValue(label: l10n.remoteNetworkLocalIpVersion, value: ipVersion(network?.localIpVersion)),
                  _NetworkValue(label: l10n.remoteNetworkRemoteIpVersion, value: ipVersion(network?.remoteIpVersion)),
                  _NetworkValue(
                    label: l10n.remoteNetworkIceProtocol,
                    value: network?.iceProtocol?.name.toUpperCase() ?? l10n.remoteNetworkUnknownPath,
                  ),
                ],
                if (observedLabel != null) _NetworkValue(label: l10n.remoteNetworkObservedAt, value: observedLabel),
                if (network?.fallbackReason != null)
                  _NetworkValue(
                    label: l10n.remoteNetworkFallback,
                    value: _fallbackLabel(l10n, network!.fallbackReason!, ohos: ohos),
                  ),
                if (network?.directTiming case final direct?) _DirectDetails(direct),
              ],
            ),
            if (relay)
              Padding(
                padding: const EdgeInsets.fromLTRB(kSheetGutter, 8, kSheetGutter, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!connected || _failed) ...[
                      Text(
                        connected ? l10n.remoteNetworkMeasureFailed : l10n.remoteNetworkDisconnected,
                        textAlign: TextAlign.center,
                        style: note,
                      ),
                      const SizedBox(height: 10),
                    ],
                    Row(
                      spacing: 10,
                      children: [
                        if (connected)
                          Expanded(
                            child: FilledButton.tonal(
                              onPressed: () => ref.read(hostLinkProvider(widget.host))?.retry(),
                              child: Text(l10n.remoteReconnect, textAlign: TextAlign.center),
                            ),
                          ),
                        Expanded(
                          child: FilledButton(
                            onPressed: connected && !_measuring ? _measure : null,
                            child: Text(
                              _measuring ? l10n.remoteNetworkMeasuring : l10n.remoteNetworkMeasure,
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (connected) ...[
                      const SizedBox(height: 14),
                      if (canRetryDirect) ...[
                        Text(l10n.remoteNetworkWifiRetry, style: note),
                        const SizedBox(height: 6),
                      ],
                      Text(l10n.pluginsRemoteNativeHint, style: note),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _DirectDetails extends StatefulWidget {
  const _DirectDetails(this.timing);

  final RemoteDirectTiming timing;

  @override
  State<_DirectDetails> createState() => _DirectDetailsState();
}

class _DirectDetailsState extends State<_DirectDetails> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final timing = widget.timing;
    final start = timing.requestAtEpochMs;
    Widget stage(String label, int? observed) => _NetworkValue(
      label: label,
      value: observed == null || observed < start
          ? l10n.remoteNetworkNotObserved
          : l10n.remoteNetworkMilliseconds(observed - start),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          expanded: _open,
          child: ListPageRow(
            title: l10n.remoteNetworkDirectDetails,
            trailing: AnimatedRotation(
              turns: _open ? 0.5 : 0,
              duration: AppMotion.of(context, AppMotion.collapse),
              curve: AppMotion.collapseCurve,
              child: Icon(AppIcons.expand, size: 18, color: DshColors.of(context).textTertiary),
            ),
            onTap: () => setState(() => _open = !_open),
          ),
        ),
        ExpandReveal(
          open: _open,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              stage(l10n.remoteNetworkAccepted, timing.acceptedAtEpochMs),
              stage(l10n.remoteNetworkOffer, timing.offerAtEpochMs),
              stage(l10n.remoteNetworkLocalCandidate, timing.localHostCandidateAtEpochMs),
              stage(l10n.remoteNetworkAnswer, timing.answerAtEpochMs),
              stage(l10n.remoteNetworkRemoteCandidate, timing.remoteHostCandidateAtEpochMs),
              _NetworkValue(
                label: l10n.remoteNetworkIceLookup,
                value: l10n.remoteNetworkMilliseconds(timing.iceLookupMs),
              ),
              _NetworkValue(
                label: l10n.remoteNetworkDirectBudget,
                value: l10n.remoteNetworkMilliseconds(timing.budgetMs),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Text(
                  l10n.remoteNetworkDirectExplain,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _NetworkValue extends StatelessWidget {
  const _NetworkValue({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Text(label, style: TextStyle(color: DshColors.of(context).textTertiary)),
        ),
        const SizedBox(width: 16),
        Expanded(child: Text(value, textAlign: TextAlign.end)),
      ],
    ),
  );
}

String _fallbackLabel(L10n l10n, String code, {required bool ohos}) => switch (code) {
  'webrtcUnavailable' when ohos => l10n.harmonyNetworkFallbackRelayOnly,
  'webrtcUnavailable' => l10n.remoteNetworkFallbackWebrtcUnavailable,
  'directFailed' => l10n.remoteNetworkFallbackDirectFailed,
  'directTimeout' => l10n.remoteNetworkFallbackDirectTimeout,
  'directRecentlyFailed' => l10n.remoteNetworkFallbackDirectRecentlyFailed,
  'turnUnavailable' => l10n.remoteNetworkFallbackTurnUnavailable,
  'turnFailed' => l10n.remoteNetworkFallbackTurnFailed,
  'turnTimeout' => l10n.remoteNetworkFallbackTurnTimeout,
  'pathUnverified' => l10n.remoteNetworkFallbackPathUnverified,
  _ => l10n.remoteNetworkFallbackUnknown,
};

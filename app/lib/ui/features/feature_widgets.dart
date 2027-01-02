import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/dsh_presence.dart';
import '../../l10n/l10n.dart';
import '../../state/account_state.dart' show accountEngineStarterProvider;
import '../../state/connection_state.dart';
import '../../state/engine_error_text.dart' show engineErrorReason;
import '../../state/hosts_state.dart';
import '../../state/sessions_state.dart';
import '../common/feature_tile.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'feature_format.dart';
import 'feature_kit.dart';

/// Empty / failed / not-connected message inside a feature page: one glyph,
/// one line, at most one button ([EmptyView]).
class FeatureMessage extends StatelessWidget {
  const FeatureMessage({super.key, this.icon, this.tile, required this.title, this.body, this.action})
    : assert(icon != null || tile != null);

  FeatureMessage.error({super.key, required this.title, required Object error, VoidCallback? onRetry})
    : icon = AppIcons.error,
      tile = null,
      body = featureErrorReason(error),
      action = onRetry == null ? null : (appL10n.commonRetry, onRetry);

  final IconData? icon;

  /// The feature's own graphic instead of [icon] (an empty list: 还没有…).
  final FeatureKind? tile;
  final String title;
  final String? body;
  final (String, VoidCallback)? action;

  @override
  Widget build(BuildContext context) => EmptyView(
    icon: icon,
    art: switch (tile) {
      final kind? => FeatureTile(kind, size: FeatureTile.empty),
      null => null,
    },
    title: title,
    message: body,
    actionLabel: action?.$1,
    onAction: action?.$2,
    padding: const EdgeInsets.fromLTRB(32, 40, 32, 24),
  );
}

/// "Not connected" for pages that need the active host: a spinner while
/// connecting, a retry when the connection failed.
class FeatureOffline extends ConsumerWidget {
  const FeatureOffline({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final connection = ref.watch(activeConnectionProvider);
    final host = ref.watch(activeHostProvider);
    final name = host.isLocal ? null : ref.watch(hostNameProvider(host)) ?? l10n.commonRemoteHost;
    if (connection.hasError) {
      if (host.isLocal) {
        return FeatureMessage(
          icon: AppIcons.error,
          title: l10n.commonEngineUnreachable,
          action: (l10n.commonRetry, () => ref.invalidate(localConnectionProvider)),
        );
      }
      final status = ref.watch(hostLinkStatusProvider(host)).value ?? HostLinkStatus.idle;
      return FeatureMessage(
        icon: AppIcons.disconnected,
        title: l10n.featuresHostUnreachable(name ?? l10n.commonRemoteHost),
        body: status.error?.message,
        action: status.error?.retryable ?? true
            ? (l10n.commonRetry, () => ref.read(remoteConnectionProvider(host).notifier).retry())
            : null,
      );
    }
    if (connection.isLoading) {
      return host.isLocal
          ? const QuietSpinner()
          : QuietSpinner(label: l10n.featuresHostConnecting(name ?? l10n.commonRemoteHost));
    }
    return FeatureMessage(icon: AppIcons.offline, title: l10n.commonEngineUnreachable);
  }
}

/// A desktop Agent Host can be connected while DSH itself is stopped.
/// Offer an explicit start only on screens that actually require DSH.
class DshFeatureOffline extends ConsumerStatefulWidget {
  const DshFeatureOffline({super.key, this.fallback = const FeatureOffline()});

  final Widget fallback;

  @override
  ConsumerState<DshFeatureOffline> createState() => _DshFeatureOfflineState();
}

class _DshFeatureOfflineState extends ConsumerState<DshFeatureOffline> {
  bool _starting = false;
  String? _error;

  Future<void> _start() async {
    if (_starting) return;
    setState(() {
      _starting = true;
      _error = null;
    });
    try {
      // useDsh() reuses a running engine or starts it, never installs one.
      await ref.read(accountEngineStarterProvider)();
      if (mounted) ref.invalidate(dshPresenceProvider);
    } catch (error) {
      if (mounted) {
        final l10n = context.l10n;
        _error = error is HostLinkError
            ? error.message
            : engineErrorReason(error) ?? computerDshFailureReason(l10n, error) ?? l10n.commonFailedTryAgain;
      }
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!ref.watch(activeHostProvider).isThisComputer) return widget.fallback;
    final connection = ref.watch(activeConnectionProvider);
    if (connection.isLoading || connection.hasError || connection.value?.hasDsh != false) return widget.fallback;

    final l10n = context.l10n;
    final async = ref.watch(dshPresenceProvider);
    if (_starting || (async.isLoading && !async.hasValue)) return const QuietSpinner();
    final dsh = async.value;
    if (async.hasError || dsh == null || !dsh.installed) {
      return FeatureMessage(
        icon: AppIcons.offline,
        title: !async.hasError && dsh != null ? l10n.computerNoDshTitle : l10n.commonEngineUnreachable,
        body: async.hasError ? engineErrorReason(async.error!) : null,
        action: (l10n.commonRetry, () => ref.invalidate(dshPresenceProvider)),
      );
    }
    return FeatureMessage(
      icon: AppIcons.offline,
      title: dsh.running ? l10n.commonEngineUnreachable : l10n.computerDshIdleTitle,
      body: _error,
      action: (dsh.running ? l10n.remoteReconnect : l10n.computerStartDsh, _start),
    );
  }
}

/// Loading inside a feature page: a small quiet ring.
class FeatureLoading extends StatelessWidget {
  const FeatureLoading({super.key});

  @override
  Widget build(BuildContext context) => const QuietSpinner();
}

/// Footnote under a group: faint, lined up with the rows' content.
class FeatureNote extends StatelessWidget {
  const FeatureNote(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(24, 10, 24, 0),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
    ),
  );
}

/// Opens [sessionId] in the chat: selects it and returns to the home page.
void openSessionInChat(BuildContext context, WidgetRef ref, String? sessionId) {
  ref.read(currentSessionProvider.notifier).select(sessionId);
  Navigator.of(context).popUntil((route) => route.isFirst);
}

/// Full-width, start-aligned content inside a [SheetGroup] (whose column
/// centres narrower children).
class FeatureBlock extends StatelessWidget {
  const FeatureBlock({super.key, required this.padding, required this.child});

  final EdgeInsetsGeometry padding;
  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: padding,
    child: SizedBox(width: double.infinity, child: child),
  );
}

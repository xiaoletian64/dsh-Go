// Shared by the chat usage sheet and the signed-in subscription page.
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/format_units.dart' show formatPercent;
import '../../state/providers_state.dart' show isSubscriptionRoute;
import '../../state/subscriptions_state.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';

class ChannelBalanceUnavailable extends StatelessWidget {
  const ChannelBalanceUnavailable({super.key, required this.name, required this.margin});
  final String name;
  final EdgeInsets margin;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SheetSectionLabel(name, inset: margin.left),
      SheetGroup(
        margin: margin,
        children: [
          Padding(padding: const EdgeInsets.all(16), child: Text(context.l10n.activityChannelQuotaUnsupported)),
        ],
      ),
    ],
  );
}

class SubscriptionQuota extends ConsumerWidget {
  const SubscriptionQuota({
    super.key,
    required this.subscription,
    this.margin = const EdgeInsets.symmetric(horizontal: 16),
  });
  final Subscription subscription;
  final EdgeInsets margin;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final profile = ref.watch(subscriptionProfileProvider(subscription));
    final currentProfile = profile.isLoading || profile.hasError ? null : profile.value;
    if (currentProfile != null && !isSubscriptionRoute(currentProfile)) {
      return ChannelBalanceUnavailable(name: currentProfile.displayName ?? currentProfile.route, margin: margin);
    }
    Widget message(String text) => SheetGroup(
      margin: margin,
      children: [Padding(padding: const EdgeInsets.all(16), child: Text(text))],
    );
    final quota = currentProfile == null ? null : ref.watch(subscriptionUsageProvider(subscription));
    final body = profile.isLoading
        ? message(l10n.activityQuotaLoading)
        : quota == null
        ? message(l10n.activityQuotaUnavailable)
        : quota.when(
            skipLoadingOnRefresh: false,
            skipLoadingOnReload: false,
            loading: () => message(l10n.activityQuotaLoading),
            error: (error, _) => message(
              error is DshRemoteException &&
                      (error.code == 'gateway/method-not-found' ||
                          error.code == 'gateway/not-found' ||
                          error.code == 'gateway/invocation-unavailable')
                  ? l10n.activityQuotaUnsupported
                  : l10n.activityQuotaUnavailable,
            ),
            data: (usage) {
              if (usage == null) return message(l10n.activityQuotaUnavailable);
              if (usage.status == SubscriptionUsageStatus.unavailable) {
                return message(switch (usage.reason) {
                  'expired' || 'auth_required' => l10n.activityQuotaAuthError,
                  'permission_denied' => l10n.activityQuotaPermissionDenied,
                  'network' => l10n.activityQuotaNetworkError,
                  'rate_limited' => l10n.activityQuotaRateLimited,
                  _ => l10n.activityQuotaUnavailable,
                });
              }
              if (usage.status == SubscriptionUsageStatus.unsupported) return message(l10n.activityQuotaUnsupported);
              if (usage.status == SubscriptionUsageStatus.notSignedIn) return message(l10n.activityQuotaSignedOut);
              return SheetGroup(
                margin: margin,
                children: [
                  for (final window in usage.windows)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(_windowLabel(context, window)),
                          Text(l10n.activityQuotaUsed(formatPercent(window.usedPercent / 100))),
                          if (window.resetAt case final reset?) Text(_resetLabel(context, reset)),
                        ],
                      ),
                    ),
                ],
              );
            },
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetSectionLabel(
          '${subscription == Subscription.chatgpt ? 'Codex' : subscriptionLabel(subscription)} · ${l10n.activityQuotaTitle}',
          inset: margin.left,
        ),
        body,
        Align(
          alignment: Alignment.centerRight,
          child: Padding(
            padding: margin,
            child: TextButton(
              onPressed: profile.isLoading || (quota?.isLoading ?? false)
                  ? null
                  : () {
                      if (currentProfile == null) {
                        ref.invalidate(subscriptionProfileProvider(subscription));
                      } else {
                        ref.invalidate(subscriptionUsageProvider(subscription));
                      }
                    },
              child: Text(l10n.activityQuotaRefresh),
            ),
          ),
        ),
        const SizedBox(height: 16),
      ],
    );
  }

  String _resetLabel(BuildContext context, DateTime reset) {
    final local = reset.toLocal();
    final material = MaterialLocalizations.of(context);
    return context.l10n.activityQuotaReset(
      '${material.formatFullDate(local)} ${material.formatTimeOfDay(TimeOfDay.fromDateTime(local))}',
    );
  }

  String _windowLabel(BuildContext context, SubscriptionUsageWindow window) {
    final l10n = context.l10n;
    if (window.id == 'primary' || window.id == 'secondary') {
      if (window.windowSeconds == 18000) return l10n.activityQuotaFiveHour;
      if (window.windowSeconds == 604800) return l10n.activityQuotaSevenDay;
    }
    return switch (window.id) {
      'primary' => l10n.activityQuotaPrimary,
      'secondary' => l10n.activityQuotaSecondary,
      'five_hour' => l10n.activityQuotaFiveHour,
      'seven_day' => l10n.activityQuotaSevenDay,
      'seven_day_sonnet' => l10n.activityQuotaSevenDaySonnet,
      'seven_day_opus' => l10n.activityQuotaSevenDayOpus,
      _ => window.id,
    };
  }
}

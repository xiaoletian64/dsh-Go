import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/chat_state.dart';
import '../common/app_sheet.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// Compares only recorded usage. Missing fields in older SIWC logs are
/// ambiguous, including when the actual number of cached tokens was zero.
class CacheUsageComparison extends ConsumerStatefulWidget {
  const CacheUsageComparison({super.key, required this.sessionId, required this.span});

  final String sessionId;
  final TraceSpan span;

  static bool supports(TraceSpan span) =>
      span.kind == TraceKind.model &&
      span.provider == Subscription.chatgptOfficial.wire &&
      span.model?.isNotEmpty == true &&
      span.seq >= 0 &&
      !span.open &&
      !span.failed &&
      !span.interrupted &&
      !span.cutShort;

  @override
  ConsumerState<CacheUsageComparison> createState() => _CacheUsageComparisonState();
}

class _CacheUsageComparisonState extends ConsumerState<CacheUsageComparison> {
  bool _expanded = false;

  Iterable<(int, TraceSpan)> _recent(List<TurnTrace> turns) sync* {
    final current = widget.span;
    for (final turn in turns.reversed) {
      for (final span in turn.spans.reversed) {
        if (span.seq <= current.seq && span.model == current.model && CacheUsageComparison.supports(span)) {
          yield (turn.turn, span);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    return SheetGroup(
      margin: const EdgeInsets.symmetric(horizontal: AppSpace.gutter),
      children: [
        TextButton.icon(
          icon: Icon(_expanded ? AppIcons.collapse : AppIcons.chart, size: 18),
          label: Text(l10n.activityCacheCompare),
          onPressed: () => setState(() => _expanded = !_expanded),
        ),
        if (_expanded) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Text(l10n.activityCacheCompareHint, style: theme.textTheme.bodySmall),
          ),
          for (final (turn, span) in _recent(ref.watch(chatProvider(widget.sessionId).select((s) => s.turns))).take(5))
            _row(turn, span),
        ],
      ],
    );
  }

  Widget _row(int turn, TraceSpan span) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final usage = span.usage;
    final total = usage == null
        ? null
        : usage.inputTokens + (usage.cacheReadTokens ?? 0) + (usage.cacheWriteTokens ?? 0);
    Widget measure(String label, int? tokens) =>
        Text('${label.trim()} ${tokens ?? l10n.activityCacheUnreported}', style: theme.textTheme.bodySmall);
    return Padding(
      key: ValueKey('cache-usage-${span.seq}'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.activityStepPosition(turn, span.step), style: theme.textTheme.labelLarge),
          const SizedBox(height: 4),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              measure(l10n.activityInput, total),
              measure(l10n.activityStepCacheHit, usage?.cacheReadTokens),
              measure(l10n.activityStepCacheWrite, usage?.cacheWriteTokens),
            ],
          ),
        ],
      ),
    );
  }
}

// The usage sheet, and the figures and colours every context readout shares
// (accent below 60%, warning to 85%, danger above).

import 'dart:math' as math;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/agents_state.dart';
import '../../state/balance_state.dart';
import '../../state/commands_state.dart';
import '../../state/connection_state.dart';
import '../../state/format_units.dart' show formatPercent;
import '../../state/hosts_state.dart';
import '../../state/models_state.dart';
import '../../state/sessions_state.dart' show sessionsProvider;
import '../../state/usage_state.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../providers/subscription_quota.dart';
import '../settings/settings_widgets.dart' show SettingsTile;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'balance_widgets.dart';
import 'token_price_editor.dart';

export '../../state/format_units.dart' show formatPercent;

/// `999` / `1K` / `43K` / `500K` / `1.05M` / `100M`: K is a thousand and M a
/// million in every UI language (no 万/亿), the same units model context
/// windows are quoted in.
String formatTokens(int n) {
  String trimZeros(String text) {
    if (!text.contains('.')) return text;
    var end = text.length;
    while (text[end - 1] == '0') {
      end--;
    }
    if (text[end - 1] == '.') end--;
    return text.substring(0, end);
  }

  final sign = n < 0 ? '-' : '';
  final value = n.abs();
  if (value < 1000) {
    final digits = value.toString();
    final buf = StringBuffer(sign);
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) buf.write(',');
      buf.write(digits[i]);
    }
    return buf.toString();
  }
  if (value < 1000000) {
    final k = value / 1000;
    // 43K and 500K stay whole; below 100 one decimal reads better (8.4K).
    final text = trimZeros(k >= 100 ? k.toStringAsFixed(0) : k.toStringAsFixed(1));
    // 999,900…999,999 would round up to 1000K: show the carry as M instead.
    if (text != '1000') return '$sign${text}K';
  }
  return '$sign${trimZeros((value / 1000000).toStringAsFixed(2))}M';
}

/// 上下文占用的颜色:<60% 主色、60–85% warning、>85% danger。
Color contextTone(BuildContext context, double fraction) {
  final dsh = DshColors.of(context);
  if (fraction > 0.85) return dsh.danger;
  if (fraction >= 0.6) return dsh.warning;
  return Theme.of(context).colorScheme.primary;
}

/// 用量弹层:上下文窗口、本对话的 token、DeepSeek 余额。
Future<void> showUsageSheet(
  BuildContext context, {
  required String sessionId,
  ModelSelection? model,
  List<TurnTrace> turns = const [],
  String? speed,
  ValueChanged<String>? onCompact,
}) {
  final owner = ProviderScope.containerOf(context, listen: false).read(activeHostProvider);
  return showAppSheet<void>(
    context,
    isScrollControlled: true,
    builder: (context) => Consumer(
      builder: (context, ref, child) => ref.watch(activeHostProvider) == owner
          ? child!
          : SafeArea(child: SheetTitleBar(context.l10n.voiceScribeHostChanged)),
      child: UsageSheet(sessionId: sessionId, model: model, turns: turns, speed: speed, onCompact: onCompact),
    ),
  );
}

/// ```
///                    ───
///   用量                                   (×)
///     上下文
///   ╭──────────────────────────────────────╮
///   │ 6%                      61.8K / 1M │
///   │ ▰▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱▱ │
///   │ 系统 1.5K · 工具 5.2K · 消息 54.9K    │
///   ╰──────────────────────────────────────╯
///     本对话 …          DeepSeek 余额 …
/// ```
class UsageSheet extends ConsumerWidget {
  const UsageSheet({super.key, required this.sessionId, this.model, this.turns = const [], this.speed, this.onCompact});

  final List<TurnTrace> turns;

  final ValueChanged<String>? onCompact;

  final String sessionId;
  final ModelSelection? model;

  /// This conversation's decoding speed, its figure only (`117`).
  final String? speed;

  static const _margin = EdgeInsets.symmetric(horizontal: SheetTitleBar.inset);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final usage = ref.watch(sessionUsageProvider(sessionId));
    final commands = onCompact != null && usage.contextNearlyFull
        ? ref.watch(slashCommandsProvider(sessionId))
        : const <SlashCommand>[];
    final compact = compactCommandName(commands);
    final (:pricing, :editable) = watchSessionPrice(ref, turns, usage, model);
    final route = model?.provider;
    final subscription = Subscription.fromWire(route);
    final wallet = chatBalanceSource(
      route,
      onDevice: ref.watch(activeConnectionProvider).asData?.value?.isThisDevice == true,
    );
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            SheetTitleBar(l10n.activityUsage),
            SessionUsageSections(usage: usage, pricing: pricing, speed: speed, sheet: true, margin: _margin),
            if (editable != null) TokenPriceButton(model: editable),
            SubagentUsageSection(sessionId: sessionId, margin: _margin),
            const SizedBox(height: 16),
            if (compact != null)
              SheetGroup(
                children: [
                  SettingsTile(
                    key: const ValueKey('usage-compact'),
                    icon: AppIcons.compact,
                    tinted: false,
                    title: l10n.stateCompactLabel,
                    value: Text('/$compact'),
                    onTap: () {
                      Navigator.pop(context);
                      onCompact!('/$compact');
                    },
                  ),
                ],
              ),
            if (wallet != null)
              BalanceCard(title: l10n.activityUsageBalance, margin: _margin, source: wallet)
            else if (subscription != null && subscription != Subscription.chatgptOfficial)
              SubscriptionQuota(subscription: subscription, margin: _margin)
            else if (subscription == null && route != null)
              ChannelBalanceUnavailable(
                name:
                    ref.watch(currentModelCatalogProvider)?.groups.where((g) => g.id == route).firstOrNull?.name ??
                    route,
                margin: _margin,
              ),
          ],
        ),
      ),
    );
  }
}

/// Reuse the host's session projections. Child usage belongs to that
/// session, never to the parent's selected route or price estimate.
class SubagentUsageSection extends ConsumerWidget {
  const SubagentUsageSection({super.key, required this.sessionId, this.margin});

  final String sessionId;
  final EdgeInsets? margin;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    // Opening a standalone usage view must not start a session list subscription.
    if (!ref.exists(hostSessionsProvider) && !ref.exists(sessionsProvider)) return const SizedBox.shrink();
    final self = ref.watch(hostSessionsProvider.select((all) => all[sessionId]));
    final model = self?.isSubagent == true ? self!.projections.lastUsedModel?.model : null;
    final nodes = ref.watch(subagentLineageProvider(sessionId));
    final rows = [
      for (final root in nodes)
        for (final node in root.flattened)
          if (node.totalTokens != null || node.lastUsedModel != null)
            SettingsTile(
              title: node.label,
              titleMaxLines: 2,
              subtitle: [
                if (node.lastUsedModel case final used?) '${l10n.activityUsageLastRequest} · ${used.model}',
                if (node.totalTokens case final n?) l10n.shellPanelTokensUsed(formatTokens(n)),
              ].join('\n'),
            ),
    ];
    if (model == null && rows.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (model != null)
          Padding(
            padding: margin ?? const EdgeInsets.symmetric(horizontal: 16),
            child: Text('${l10n.activityUsageLastRequest} · $model', style: Theme.of(context).textTheme.bodySmall),
          ),
        if (rows.isNotEmpty) SheetGroup(title: l10n.botsSubagents, margin: margin, children: rows),
      ],
    );
  }
}

/// 上下文窗口 + 本对话 token 两块(用量弹层与对话详情共用)。
///
/// 页面里(默认)沿用 [SheetGroup] 自带的组标题,与页面上其他分组一致;
/// 弹层里传 [margin](20)和 `sheet: true`,组标题换成弹层的小而淡的
/// [SheetSectionLabel],块与块之间 16。
class SessionUsageSections extends StatelessWidget {
  const SessionUsageSections({
    super.key,
    required this.usage,
    this.pricing,
    this.speed,
    this.sheet = false,
    this.margin = const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
  });

  final SessionUsage usage;
  final TokenPricing? pricing;

  /// This conversation's decoding speed, its figure only (`117`); null hides it.
  final String? speed;
  final bool sheet;
  final EdgeInsets margin;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final sections = [
      (l10n.activityUsageContext, _ContextSection(usage: usage)),
      (l10n.activityUsageChat, _TokenSection(usage: usage, pricing: pricing, speed: speed, cacheBar: !sheet)),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (i, (title, body)) in sections.indexed)
          if (sheet) ...[
            if (i > 0) const SizedBox(height: 16),
            SheetSectionLabel(title, inset: margin.left),
            SheetGroup(margin: margin, children: [body]),
          ] else
            SheetGroup(title: title, margin: margin, children: [body]),
      ],
    );
  }
}

/// 一个数:数字是等宽数字,后面的单位(`K`、`M`、`%`)小一号、次要色。
/// `71K` → **71** K;`¥110.00` → ¥ **110.00**。纯文本仍是原字符串。
class UsageFigure extends StatelessWidget {
  const UsageFigure(this.text, {super.key, required this.style, this.color});

  final String text;
  final TextStyle style;
  final Color? color;

  static final _parts = RegExp(r'^([^\d<]*)([<\d][\d.,]*)(.*)$');

  @override
  Widget build(BuildContext context) {
    final unitStyle = TextStyle(
      fontSize: (style.fontSize ?? 20) * 0.6,
      fontWeight: FontWeight.w400,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    final match = _parts.firstMatch(text);
    final strong = AppType.tabular(style.copyWith(color: color));
    if (match == null) return Text(text, style: strong, maxLines: 1);
    final (lead, number, tail) = (match[1]!, match[2]!, match[3]!);
    return Text.rich(
      TextSpan(
        children: [
          if (lead.isNotEmpty) TextSpan(text: lead, style: unitStyle),
          TextSpan(text: number),
          if (tail.isNotEmpty) TextSpan(text: tail, style: unitStyle),
        ],
      ),
      style: strong,
      maxLines: 1,
      softWrap: false,
    );
  }
}

class _ContextSection extends StatelessWidget {
  const _ContextSection({required this.usage});

  final SessionUsage usage;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final window = usage.contextWindow;
    final tokens = usage.contextTokens;
    final fraction = usage.contextFraction;

    final breakdown = [
      if (usage.systemTokens case final n? when n > 0) l10n.activityUsageSystemTokens(formatTokens(n)),
      if (usage.toolsTokens case final n? when n > 0) l10n.activityUsageToolTokens(formatTokens(n)),
      if (usage.messageTokens case final n? when n > 0) l10n.activityUsageMessageTokens(formatTokens(n)),
    ];

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: fraction == null || window == null
          ? Text(l10n.activityUsageWaiting, style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary))
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  usage.projectedTokens != null ? l10n.activityUsageProjected : l10n.activityUsageLastRequest,
                  style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                ),
                const SizedBox(height: 4),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    UsageFigure(
                      formatPercent(fraction),
                      style: theme.textTheme.headlineMedium!.copyWith(fontWeight: FontWeight.w500, height: 1.2),
                      color: fraction >= 0.6 ? contextTone(context, fraction) : colors.onSurface,
                    ),
                    const Spacer(),
                    Text(
                      '${formatTokens(tokens ?? 0)} / '
                      '${formatTokens(window)}',
                      style: AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: colors.onSurfaceVariant)),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                UsageBar(fraction: fraction, color: contextTone(context, fraction)),
                if (breakdown.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    breakdown.join(' · '),
                    style: AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: dsh.textTertiary)),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    l10n.activityUsageBreakdownEstimate,
                    style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                  ),
                ],
                if (usage.contextNearlyFull) ...[
                  const SizedBox(height: 6),
                  Text(l10n.activityUsageContextFull, style: theme.textTheme.bodySmall?.copyWith(color: dsh.warning)),
                ],
              ],
            ),
    );
  }
}

/// 6 高的细条;占用变化时平滑走到新位置。
class UsageBar extends StatelessWidget {
  const UsageBar({super.key, required this.fraction, required this.color});

  final double fraction;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final track = Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.08);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final fill = fraction <= 0 ? 0.0 : math.max(width * fraction, 6.0);
        return Container(
          height: 6,
          decoration: ShapeDecoration(color: track, shape: const StadiumBorder()),
          alignment: Alignment.centerLeft,
          child: AnimatedContainer(
            duration: AppMotion.of(context, AppMotion.standard),
            curve: AppMotion.std,
            width: math.min(fill, width),
            decoration: ShapeDecoration(color: color, shape: const StadiumBorder()),
          ),
        );
      },
    );
  }
}

class _TokenSection extends StatelessWidget {
  const _TokenSection({required this.usage, this.pricing, this.speed, required this.cacheBar});

  final bool cacheBar;

  final SessionUsage usage;
  final TokenPricing? pricing;
  final String? speed;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final hit = usage.cacheHitRate;
    final cache = _Stat(label: l10n.activityCacheHit, value: hit == null ? '—' : formatPercent(hit));
    final pricing = this.pricing;
    final notes = [
      if (usage.turns case final turns? when turns > 0) l10n.activityUsageTurns(turns),
      if (usage.cacheWrite > 0) l10n.activityUsageCacheWriteTokens(formatTokens(usage.cacheWrite)),
      if (pricing != null)
        l10n.activityUsageEstimatedCost(
          pricing.currency == 'USD' ? r'$' : '¥',
          estimateCost(usage, pricing).toStringAsFixed(4),
        ),
      l10n.activityUsageInputIncludesCache,
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (cacheBar && hit != null) ...[
            Row(
              children: [
                cache,
                const SizedBox(width: 16),
                Expanded(
                  child: UsageBar(fraction: hit, color: dsh.success),
                ),
              ],
            ),
            const SizedBox(height: 10),
          ],
          Row(
            children: [
              Expanded(
                child: _Stat(label: l10n.activityUsageCumulativeInput, value: formatTokens(usage.input)),
              ),
              Expanded(
                child: _Stat(label: l10n.activityOutput, value: formatTokens(usage.output)),
              ),
              if (!cacheBar || hit == null) Expanded(child: cache),
              if (speed case final speed?)
                Expanded(
                  child: _Stat(label: l10n.hubSessionTokenSpeed, value: speed),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Text(notes.join(' · '), style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary)),
        ],
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        UsageFigure(
          value,
          style: theme.textTheme.titleLarge!.copyWith(fontSize: 20, height: 1.3, fontWeight: FontWeight.w500),
        ),
        const SizedBox(height: 2),
        Text(label, style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary)),
      ],
    );
  }
}

// The quiet per-turn footnote (duration, steps, cost, tokens) that opens the
// turn's trajectory.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../../plugins/native/native_model.dart' show NativeTurnNotes;
import '../../../state/usage_state.dart';
import '../../plugins/native/native_tone.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../run_info.dart';
import '../usage_sheet.dart' show formatTokens;

/// 一轮结束后的**回合脚注**:`47 秒 · 12 步 · 约 ¥0.03 · 36 万 tokens · 117 tokens/秒 ›`。
///
/// 放不下时依次省掉 tokens、速度、步数、花费,时长总在。点开本轮轨迹。
class TurnFootnote extends StatelessWidget {
  const TurnFootnote({
    super.key,
    required this.trace,
    this.onTap,
    this.notes,
    this.showTokens = true,
    this.pricing,
    this.cumulative,
  });

  final TurnTrace trace;
  final TokenPricing? pricing;
  final CumulativeCost? cumulative;
  final VoidCallback? onTap;

  /// Plugin notes share the line when they fit, otherwise they sit below the metrics.
  final NativeTurnNotes? notes;

  /// Whether to show token count and speed segments (`ui.json` `hide: ["tokenCount"]`).
  final bool showTokens;

  /// 从全到简的几种写法(第一种放得下就用它)。
  static List<String> variants(
    TurnTrace trace, {
    String? note,
    bool showTokens = true,
    TokenPricing? pricing,
    CumulativeCost? cumulative,
  }) {
    final duration = trace.duration;
    final time = duration == null ? appL10n.commonInProgress : formatSpan(duration);
    final steps = trace.steps > 0 ? appL10n.chatTurnSteps(trace.steps) : null;
    final cost = showTokens ? turnCostLabel(trace, price: pricing) : null;
    final total = !showTokens || cumulative == null
        ? null
        : '${cumulative.partial ? appL10n.activityLoadedCost : appL10n.activityCumulativeCost} '
              '${formatCost(cumulative.amount, cumulative.currency)}';
    final tokens = !showTokens || trace.usage.isEmpty ? null : '${formatTokens(trace.usage.total)} tokens';
    final speed = showTokens ? turnSpeedLabel(trace) : null;
    String join(List<String?> parts) => parts.whereType<String>().join(' · ');
    return [
      if (note != null) join([time, steps, cost, total, tokens, speed, note]),
      join([time, steps, cost, total, tokens, speed]),
      if (speed != null) join([time, steps, cost, total, speed]),
      join([time, steps, cost, total]),
      if (total != null) join([time, cost, total]),
      join([time, total ?? cost]),
      if (total != null) join([time, cost]),
      time,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final style = AppType.tabular(
      theme.textTheme.labelSmall!.copyWith(fontSize: 12, color: dsh.textTertiary, height: 1.3),
    );
    final notes = this.notes;
    final options = variants(
      trace,
      note: notes?.text,
      showTokens: showTokens,
      pricing: pricing,
      cumulative: cumulative,
    );
    return Semantics(
      button: onTap != null,
      label: l10n.chatTurnFootnoteSemantics(options.first),
      excludeSemantics: true,
      onTap: onTap,
      child: InkWell(
        onTap: onTap,
        customBorder: Squircle.border(AppShape.sm),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 36),
          // 放进 Bleed(8) 的操作行里:左 8 让文字贴正文左缘;右 4 是光学补偿,
          // 箭头字形在 16 的格子里右侧自带约 5 的空白,补完后笔画贴正文右缘。
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final room = constraints.maxWidth - 16;
                final text = options.firstWhere((o) => _width(context, o, style) <= room, orElse: () => options.last);
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: notes != null
                          ? _noted(text, notes, style, dsh, inline: text == options.first)
                          : Text(text, maxLines: 1, softWrap: false, overflow: TextOverflow.fade, style: style),
                    ),
                    Icon(AppIcons.disclosure, size: 16, color: dsh.textTertiary),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  static Widget _noted(String text, NativeTurnNotes notes, TextStyle style, DshColors dsh, {required bool inline}) =>
      Text.rich(
        TextSpan(
          children: [
            TextSpan(text: inline ? text.substring(0, text.length - notes.text.length) : '$text\n'),
            for (final (i, note) in notes.notes.indexed) ...[
              if (i > 0) const TextSpan(text: ' · '),
              TextSpan(
                text: note.text,
                style: TextStyle(color: nativeToneColor(dsh, note.tone)),
              ),
            ],
          ],
        ),
        maxLines: inline ? 1 : null,
        softWrap: !inline,
        overflow: TextOverflow.fade,
        style: style,
      );

  static double _width(BuildContext context, String text, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }
}

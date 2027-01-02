// An external agent's model and thinking depth: the header's model capsule
// and the sheet it opens, DSH's model sheet with the agent's own models.
//
// ```
//                    ───
//   选择模型                               (×)
//     Claude Agent
//   ╭─────────────────╮  ╭─────────────────╮
//   │ Opus 4.5     (✓)│  │ Sonnet 4.5   ( )│
//   │ 最强，适合复杂任务 │  │ 日常编码        │
//   ╰─────────────────╯  ╰─────────────────╯
//     思考深度
//   (( 默认 )  低    中    高    最高   )
//               Agent 设置 ›
// ```
//
// A model applies at once and the sheet stays; a depth applies and the sheet
// closes once the thumb has landed, as DSH's does. Before the chat has a
// session, they show and set what new chats start on (the agent's settings'
// 新对话默认值), as DSH's sheet does for its new chat.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/agent_backend_state.dart';
import '../../../state/agent_settings_state.dart';
import '../../common/app_sheet.dart';
import '../../common/segmented_pill.dart';
import '../../common/sheet_title_bar.dart';
import '../../common/smooth_size.dart';
import '../../remote/agent_settings_page.dart';
import '../../remote/channels/agent_route_chip.dart';
import '../../remote/channels/channel_bits.dart' show agentHasChannels;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../composer.dart' show Composer;
import '../model_sheet.dart' show ComposerFootPill, ModelCardGrid, effortLabel;

/// A model id the backend gave no label for, without its vendor path and
/// release date: `anthropic/claude-sonnet-4-5-20250929` → `claude-sonnet-4-5`.
String? agentShortModel(String? id) => id?.split('/').last.replaceFirst(RegExp(r'-\d{8}$'), '');

/// What the model capsules say ([agentChatControlsProvider]): the model and
/// the depth; 「默认模型」 where the agent picks it itself (a new chat that
/// leaves it to the agent or knows none yet, an agent that names none).
({String name, String? effort}) _modelLabel(L10n l10n, AgentChatView view) {
  final caps = view.capabilities;
  final model = view.model;
  final name =
      caps.models.where((o) => o.id == model).firstOrNull?.label ??
      agentShortModel(model) ??
      (caps.models.isEmpty || !view.started ? l10n.agentModelDefault : l10n.viewModelSelect);
  final effort = switch (view.effort) {
    final id? => effortLabel(id, caps.efforts.where((o) => o.id == id).firstOrNull?.label),
    null => null,
  };
  return (name: name, effort: effort);
}

/// The header's right capsule: 「Opus 4.5 · 高 ⌄」, the glass, type and
/// insets of DSH's ModelChip. A tap opens [showAgentModelSheet].
class AgentModelChip extends ConsumerWidget {
  const AgentModelChip({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final (name: label, :effort) = _modelLabel(l10n, ref.watch(agentChatControlsProvider).view);
    final theme = Theme.of(context);
    final em = MediaQuery.textScalerOf(context).scale(13);
    void open() => unawaited(showAgentModelSheet(context));
    return GlassSurface(
      tier: GlassTier.chrome,
      style: DshThemeStyle.of(context).headerGlass(theme.colorScheme),
      stadium: true,
      grouped: true,
      onTap: open,
      child: Semantics(
        label: [
          l10n.viewModelLabel(label),
          if (effort != null) l10n.viewModelEffortLabel(effort),
        ].join(l10n.viewListSeparator),
        button: true,
        onTap: open,
        excludeSemantics: true,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            // ModelChip's 12 + the 5 before its words; the chevron's glyph
            // carries its own air on the right.
            padding: const EdgeInsets.fromLTRB(17, 0, 8, 0),
            child: SmoothSize(
              duration: AppMotion.of(context, AppMotion.standard),
              curve: AppMotion.std,
              alignment: Alignment.centerRight,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: AnimatedSwitcher(
                      duration: AppMotion.of(context, AppMotion.quick),
                      layoutBuilder: (current, previous) =>
                          Stack(alignment: Alignment.centerLeft, children: [...previous, ?current]),
                      child: ConstrainedBox(
                        key: ValueKey('$label\u0000$effort'),
                        constraints: BoxConstraints(maxWidth: em * 10),
                        child: Text.rich(
                          TextSpan(
                            children: [
                              TextSpan(text: label),
                              if (effort != null)
                                TextSpan(
                                  text: ' · $effort',
                                  style: TextStyle(
                                    color: theme.colorScheme.onSurfaceVariant,
                                    fontWeight: FontWeight.w400,
                                  ),
                                ),
                            ],
                          ),
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(fontSize: 13),
                        ),
                      ),
                    ),
                  ),
                  Icon(AppIcons.expand, size: 16, color: theme.colorScheme.onSurfaceVariant),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> showAgentModelSheet(BuildContext context) =>
    showAppSheet<void>(context, isScrollControlled: true, builder: (_) => const _ModelSheet());

class _ModelSheet extends ConsumerStatefulWidget {
  const _ModelSheet();

  @override
  ConsumerState<_ModelSheet> createState() => _ModelSheetState();
}

class _ModelSheetState extends ConsumerState<_ModelSheet> {
  AgentLiveSession? _refreshing;
  (AgentLiveSession, String)? _refreshNote;

  Future<void> _refresh(AgentLiveSession session) async {
    setState(() {
      _refreshing = session;
      _refreshNote = null;
    });
    final l10n = context.l10n;
    String? note;
    try {
      final loaded = await ref.read(agentChatProvider.notifier).readModels(refresh: true);
      if (loaded != null) note = loaded ? l10n.agentModelsRefreshed : l10n.agentModelsRefreshEmpty;
    } on DshException {
      note = l10n.agentModelsRefreshFailed;
    } finally {
      if (mounted && identical(_refreshing, session)) {
        setState(() {
          _refreshing = null;
          if (note != null) _refreshNote = (session, note);
        });
      }
    }
  }

  /// Picked here and not yet switched (the check moves at once).
  String? _model;

  /// Picked here and not yet applied; `(null,)` is the agent's default.
  (String?,)? _effort;

  /// Closes the sheet once the depth's thumb has landed.
  Timer? _close;

  @override
  void dispose() {
    _close?.cancel();
    super.dispose();
  }

  Future<void> _pickModel(String id) async {
    Feel.tick();
    setState(() => _model = id);
    await pickAgentModel(ref, id);
    if (mounted) setState(() => _model = null);
  }

  Future<void> _pickEffort(String? effort) async {
    setState(() => _effort = (effort,));
    _close?.cancel();
    final settle = AppMotion.reduced(context) ? Duration.zero : AppMotion.standard + const Duration(milliseconds: 120);
    _close = Timer(settle, () {
      if (mounted) Navigator.of(context).maybePop();
    });
    await pickAgentEffort(ref, effort);
    if (mounted) setState(() => _effort = null);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final (:view, :unknown) = ref.watch(agentPickerControlsProvider);
    final caps = view.capabilities;
    // A cached menu can predate a provider change. Let an empty chat
    // explicitly ask its host again without submitting the draft.
    final canStart =
        view.conversationKey == null &&
        !view.loading &&
        view.pending == null &&
        ref.watch(agentChatDefaultsProvider(view.backendId).select((defaults) => defaults.loaded));
    final (agent, routes, agyGateway, fallback) = ref.watch(
      agentBackendsProvider.select((s) {
        final backend = s.value?.backends.where((b) => b.id == view.backendId).firstOrNull;
        return (
          backend?.label ?? view.backendId,
          agentHasChannels(backend),
          view.backendId == 'acp:agy' && backend?.activeChannel?.transport == 'gateway',
          backend?.activeChannel?.fallbackModel,
        );
      }),
    );
    // An agent that picks its model itself still shows which one it runs.
    final models = caps.models.isNotEmpty
        ? caps.models
        : [if (view.model case final id?) AgentOption(id: id, label: agentShortModel(id) ?? id)];
    final groups = <String?, List<AgentOption>>{};
    // Distinct slots or relay routes may share a display name. Keep
    // both choices identifiable, including when a route is an alias.
    final labels = <String>{};
    final repeated = <String>{};
    for (final option in models) {
      (groups[option.group] ??= []).add(option);
      if (!labels.add(option.label)) repeated.add(option.label);
    }
    final model = _model ?? view.model;
    final efforts = view.started && _model == null ? caps.efforts : caps.effortsFor(model);
    final effort = _effort == null ? view.effort : _effort!.$1;
    final selectedEffort = efforts.any((e) => e.id == effort) ? effort : null;
    final explicitLevels = view.conversationKey != null && view.backendId.startsWith('acp:') && selectedEffort != null;
    bool channelModel(String? id) => id != null && id.startsWith('dsh-go-') && id.contains('/');
    final modelHint = switch (view.backendId) {
      'acp:dsh' => l10n.agentDshAcpModels,
      'acp:pi' when view.started && channelModel(view.model) && caps.models.isNotEmpty => [
        if (caps.models.every((m) => channelModel(m.id))) l10n.agentPiChannelModels,
        if (efforts.isEmpty) l10n.agentPiNoLevels,
      ].join('\n'),
      _ when agyGateway && fallback != null =>
        '${l10n.agentAgyGatewayModels}\n${l10n.agentGatewayFallback} · $fallback',
      _ when agyGateway => l10n.agentAgyGatewayModels,
      _ => null,
    };
    const inset = SheetTitleBar.inset;

    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            SheetTitleBar(
              l10n.viewModelSelect,
              actions: [
                if (view.session case final session?)
                  if (identical(_refreshing, session))
                    const Center(
                      child: SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                    )
                  else
                    SheetIconButton(
                      icon: AppIcons.refresh,
                      tooltip: l10n.agentModelsRefresh,
                      onPressed: () => _refresh(session),
                    ),
              ],
            ),
            if (_refreshNote case (final owner, final note) when identical(owner, view.session))
              Padding(
                padding: const EdgeInsets.fromLTRB(inset, 0, inset, 8),
                child: Semantics(liveRegion: true, child: Text(note, style: Theme.of(context).textTheme.bodySmall)),
              ),
            // What the models below come from; a tap switches it.
            if (routes)
              Padding(
                padding: const EdgeInsets.fromLTRB(inset, 0, inset, 8),
                child: Row(
                  spacing: 8,
                  children: [
                    Text(
                      l10n.channelCurrent,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                    ),
                    Flexible(child: AgentRouteChip(backendId: view.backendId, height: 28)),
                  ],
                ),
              ),
            if (modelHint != null && modelHint.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(inset, 4, inset, 8),
                child: Text(
                  modelHint,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                ),
              ),
            // Nothing to pick from: no session of this agent seen yet, or one
            // that offers no choice.
            if (unknown || (caps.models.isEmpty && efforts.isEmpty))
              Padding(
                padding: const EdgeInsets.fromLTRB(inset, 4, inset, 4),
                child: Text(
                  canStart
                      ? l10n.agentModelStartHint
                      : unknown
                      ? l10n.agentModelLater(agent)
                      : l10n.agentModelOwn(agent),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                ),
              ),
            if (canStart) ...[
              if (view.error case final error?)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: inset, vertical: 4),
                  child: Text(
                    error,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(inset, 12, inset, 0),
                child: FilledButton.tonal(
                  onPressed: view.opening
                      ? null
                      : () => unawaited(ref.read(agentChatProvider.notifier).startForModelSelection()),
                  child: Text(
                    view.opening ? l10n.chatStarting : l10n.agentModelStartEmpty,
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            ],
            for (final (index, group) in groups.values.indexed) ...[
              if (index > 0) const SizedBox(height: 16),
              SheetSectionLabel(group.first.groupName ?? group.first.group ?? agent),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: inset),
                child: ModelCardGrid<String>(
                  entries: [
                    for (final option in group)
                      (
                        value: option.id,
                        key: ValueKey(option.id),
                        name: repeated.contains(option.label) ? '${option.id} · ${option.label}' : option.label,
                        description: switch (option.description?.trim()) {
                          final text? when text.isNotEmpty => text,
                          _ => null,
                        },
                      ),
                  ],
                  selected: model == null ? null : ValueKey(model),
                  onPick: caps.models.isEmpty
                      ? null
                      : (id) {
                          if (id != model) unawaited(_pickModel(id));
                        },
                ),
              ),
            ],
            if (efforts.isNotEmpty) ...[
              if (models.isNotEmpty) const SizedBox(height: 16),
              SheetSectionLabel(l10n.viewModelEffort),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: inset),
                child: explicitLevels && efforts.length == 1
                    ? Text(effortLabel(efforts.single.id, efforts.single.label), textAlign: TextAlign.center)
                    : SegmentedPill<String?>(
                        key: ValueKey((view.conversation, model, efforts)),
                        slider: true,
                        height: 40,
                        segments: [
                          if (!explicitLevels) PillSegment(null, l10n.commonDefault),
                          for (final e in efforts) PillSegment(e.id, effortLabel(e.id, e.label)),
                        ],
                        selected: selectedEffort,
                        onChanged: (next) => unawaited(_pickEffort(next)),
                      ),
              ),
            ],
            const SizedBox(height: 12),
            // As 「管理模型 ›」 under DSH's: the agent's settings, over the sheet.
            Center(
              child: TextButton(
                onPressed: () => unawaited(Navigator.of(context).push(AgentSettingsPage.route(view.backendId))),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(l10n.agentSettingsTitle),
                    const SizedBox(width: 2),
                    const Icon(AppIcons.disclosure, size: 14),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The agent's model at the composer's foot on a phone while typing, where
/// DSH puts its own (a new chat's too: what it will start on).
class AgentComposerModelPill extends ConsumerWidget {
  const AgentComposerModelPill({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final (:name, :effort) = _modelLabel(l10n, ref.watch(agentChatControlsProvider).view);
    return ComposerFootPill(
      label: effort == null ? name : '$name $effort',
      semanticsLabel: [
        l10n.viewModelLabel(name),
        if (effort != null) l10n.viewModelEffortLabel(effort),
      ].join(l10n.viewListSeparator),
      onTap: () {
        Composer.prepareFooterAction(context);
        unawaited(showAgentModelSheet(context));
      },
    );
  }
}

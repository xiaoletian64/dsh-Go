// 全部功能: every official DSH Web feature with a way in — the app's own page
// or the official page inside the app — as a hub of two-column cards in the
// accent; the nine headline features carry their tile in the user's style.
// It holds what you go to do now; settings live in 设置, and the last group
// is a few shortcuts there plus 全部设置 (settings search over the hub).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/agent_backend_state.dart' show activeAgentBackendProvider, agentChatProvider;
import '../../state/agent_workspace.dart';
import '../../state/bots_state.dart';
import '../../state/host_display_order.dart';
import '../../state/sessions_state.dart';
import '../common/app_sheet.dart' show groupTitleStyle;
import '../common/feature_tile.dart';
import '../common/list_page_row.dart';
import '../common/overview_card.dart';
import '../common/pressable.dart';
import '../common/search_capsule.dart';
import '../common/tile_grid.dart';
import '../session/agent_conversation_panel.dart' show openAgentDetail;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../web/dsh_web_launcher.dart';
import '../web/web_target.dart';
import '../plugins/seats/seat_probe.dart';
import '../settings/search/settings_search.dart' show normalizeQuery;
import '../settings/search/settings_search_page.dart';
import '../settings/settings_screen.dart';
import 'feature_catalog.dart';
import 'feature_widgets.dart';

/// Opens DSH Web on a target; tests swap it for a recorder.
typedef DshWebOpener = void Function(BuildContext context, WidgetRef ref, DshWebTarget target);

final dshWebOpenerProvider = Provider<DshWebOpener>(
  (ref) =>
      (context, ref, target) => openDshWeb(context, ref, target: target),
);

/// 全部设置: the settings hub, with search open over it (back lands on the
/// hub, then here).
void openAllSettings(BuildContext context, {String query = ''}) {
  final navigator = Navigator.of(context);
  unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen())));
  unawaited(navigator.push(SettingsSearchPage.route(initialQuery: query)));
}

final _pinned = NotifierProvider<HostDisplayOrder, List<String>>(() => HostDisplayOrder('features.pinned'));
final _collapsed = NotifierProvider<HostDisplayOrder, List<String>>(() => HostDisplayOrder('features.collapsed'));

class AllFeaturesPage extends ConsumerStatefulWidget {
  const AllFeaturesPage({super.key, this.sections});

  /// Defaults to [featureSectionsProvider]: [featureSections] and the
  /// host's plugin panels.
  final List<FeatureSection>? sections;

  @override
  ConsumerState<AllFeaturesPage> createState() => _AllFeaturesPageState();
}

class _AllFeaturesPageState extends ConsumerState<AllFeaturesPage> {
  final _search = TextEditingController();
  bool _searching = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final dshAvailable = ref.watch(dshFeaturesAvailableProvider);
    // An external agent's chat on screen is no DSH conversation to act on.
    final agent = ref.watch(activeAgentBackendProvider);
    final sessionId = dshAvailable && agent == null ? ref.watch(currentSessionProvider) : null;
    final workspace = agent == null ? null : ref.watch(activeAgentWorkspaceProvider);
    final agentTitle = agent == null
        ? null
        : ref.watch(agentChatProvider.select((v) => v.sessionId == null ? null : v.title ?? agent));
    String? target(FeatureItem item) => item.agentFiles ? workspace?.id ?? sessionId : sessionId;
    bool agentDetail(FeatureItem item) => item.id == 'session-detail' && agentTitle != null;
    String? disabled(FeatureItem item) {
      if (agent == null || !item.needsSession) return null;
      if (item.agentFiles) return l10n.botsBrowseUnsupported;
      return item.agentFeature ? null : l10n.catalogDshChatOnly;
    }

    final title = sessionId == null
        ? null
        : ref.watch(sessionsProvider).value?.where((s) => s.sessionId == sessionId).firstOrNull?.projections.title;

    void openWeb(FeatureItem item) => ref.read(dshWebOpenerProvider)(context, ref, item.webFor(sessionId)!);
    void open(FeatureItem item) {
      if (agentDetail(item)) return openAgentDetail(context);
      if (item.native case final page?) {
        Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page(target(item))));
      } else if (item.action case final action?) {
        unawaited(Future.sync(() => action(context, ref, sessionId)));
      } else {
        openWeb(item);
      }
    }

    final List<FeatureSection> all = widget.sections ?? ref.watch(featureSectionsProvider);
    final pins = ref.watch(_pinned);
    final collapsed = ref.watch(_collapsed);
    final byId = {for (final group in all) ?group.id: group};
    final ordered = [
      for (final id in pins) ?byId[id],
      for (final group in all)
        if (!pins.contains(group.id)) group,
    ];
    Widget tiles(List<FeatureItem> items) {
      // Keep the section and disabled explanation, but lead with actions
      // available right now, e.g. skills when no conversation is open.
      final shown = sessionId != null
          ? items
          : [...items.where((i) => !i.needsSession), ...items.where((i) => i.needsSession)];
      return TileGrid(
        children: [
          for (final item in shown)
            FeatureTileFor(
              item: item,
              enabled: !item.needsSession || target(item) != null || agentDetail(item),
              disabledMessage: disabled(item),
              onOpen: () => open(item),
              onOpenWeb: dshAvailable && item.hasNative && item.web != null ? () => openWeb(item) : null,
            ),
        ],
      );
    }

    final query = normalizeQuery(_search.text);
    late final catalogs = [l10n, lookupL10n(AppLocale.zhCN), lookupL10n(AppLocale.en)];
    // Include collapsed groups without changing the host's stored preferences.
    final matches = query.isEmpty
        ? null
        : [
            for (final section in ordered)
              for (final item in section.items)
                if (normalizeQuery(item.id).contains(query) ||
                    catalogs.any(
                      (lang) =>
                          normalizeQuery(item.titleIn(lang)).contains(query) ||
                          normalizeQuery(item.searchAlias?.call(lang) ?? '').contains(query),
                    ))
                  item,
          ];
    final page = AppPage.list(
      key: ValueKey(_searching),
      title: l10n.catalogAllFeatures,
      subtitle: Text(l10n.catalogAllFeaturesSubtitle),
      actions: [
        GlassIconButton(
          key: const ValueKey('all-features-search'),
          icon: _searching ? AppIcons.close : AppIcons.search,
          tooltip: _searching ? l10n.commonClose : l10n.catalogSearchFeatures,
          onPressed: () => setState(() {
            _search.clear();
            _searching = !_searching;
          }),
        ),
      ],
      children: [
        if (_searching)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: SearchCapsule(
              controller: _search,
              autofocus: true,
              hint: l10n.catalogSearchFeatures,
              onChanged: (_) => setState(() {}),
              onClear: () => setState(_search.clear),
            ),
          ),
        if (matches != null)
          matches.isEmpty
              ? FeatureMessage(
                  icon: AppIcons.noResults,
                  title: l10n.catalogNoFeaturesFound,
                  action: (l10n.searchSettingsHint, () => openAllSettings(context, query: _search.text.trim())),
                )
              : tiles(matches),
        if (matches == null && (dshAvailable || agentTitle != null))
          _ConversationCard(
            agent: agentTitle,
            sessionId: sessionId,
            title: (title?.trim().isNotEmpty ?? false) ? title!.trim() : null,
          ),
        if (matches == null)
          for (final section in ordered) ...[
            FeatureGroupLabel(
              section.titleIn(l10n),
              id: section.id,
              pinned: pins.contains(section.id),
              collapsed: collapsed.contains(section.id),
            ),
            if (!collapsed.contains(section.id)) ...[
              tiles(section.items),
              if (section.id == settingsFeatureSection)
                Padding(
                  // The grid's 16 gutters and 12 between cards.
                  padding: const EdgeInsets.only(top: 12),
                  child: ListPageCard(
                    children: [
                      ListPageRow(
                        key: const ValueKey('all-settings'),
                        icon: AppIcons.search,
                        title: l10n.catalogAllSettings,
                        onTap: () => openAllSettings(context),
                      ),
                    ],
                  ),
                ),
              if (section.note case final note?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 10, 24, 0),
                  child: Text(
                    note,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                  ),
                ),
            ],
          ],
      ],
    );
    // Reads which plugins sit where when the engine hasn't said yet; outside
    // the list, so it is built at once and never part of its layout.
    return Stack(
      fit: StackFit.expand,
      children: [
        page,
        if (dshAvailable) const Positioned(left: 0, top: 0, child: SeatProbe()),
      ],
    );
  }
}

class FeatureGroupLabel extends ConsumerWidget {
  const FeatureGroupLabel(this.text, {super.key, required this.id, required this.pinned, required this.collapsed});

  final String text;
  final String? id;
  final bool pinned;
  final bool collapsed;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final title = Text(text, style: groupTitleStyle(context));
    final key = id;
    if (key == null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
        child: Semantics(header: true, child: title),
      );
    }
    void toggle(NotifierProvider<HostDisplayOrder, List<String>> provider) {
      final ids = ref.read(provider);
      unawaited(ref.read(provider.notifier).save(ids.contains(key) ? ([...ids]..remove(key)) : [key, ...ids]));
    }

    final muted = DshColors.of(context).textTertiary;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 8, 10, 0),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              header: true,
              expanded: !collapsed,
              child: Pressable(
                onTap: () => toggle(_collapsed),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Row(
                    spacing: 6,
                    children: [
                      Flexible(child: title),
                      Icon(collapsed ? AppIcons.expand : AppIcons.collapse, size: 16, color: muted),
                    ],
                  ),
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: '${pinned ? l10n.shellUnpin : l10n.commonPin} · $text',
            iconSize: 18,
            color: pinned ? Theme.of(context).colorScheme.primary : muted,
            onPressed: () {
              toggle(_pinned);
              if (!pinned) Scrollable.of(context).position.jumpTo(0);
            },
            icon: Icon(pinned ? AppIcons.pinActive : AppIcons.pin),
          ),
        ],
      ),
    );
  }
}

/// One feature as a card: its [FeatureTile] when it has one, else its icon on
/// an accent circle; 「网页版」 in the corner for items that only live there, a
/// small globe for items that have both.
class FeatureTileFor extends ConsumerWidget {
  const FeatureTileFor({
    super.key,
    required this.item,
    this.tint,
    required this.onOpen,
    this.onOpenWeb,
    this.enabled = true,
    this.disabledMessage,
  });

  final FeatureItem item;

  /// An identity hue for the circle instead of the accent.
  final int? tint;
  final VoidCallback onOpen;

  /// Secondary way in for items that have both.
  final VoidCallback? onOpenWeb;
  final bool enabled;
  final String? disabledMessage;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    final unread = item.id == 'ds-bot' ? ref.watch(dsBotInboxProvider.select((inbox) => inbox.total)) : 0;
    return FeatureCard(
      icon: item.icon,
      art: switch (item.tile) {
        final kind? => FeatureTile(kind, size: FeatureCard.glyph),
        null => null,
      },
      tint: tint,
      title: item.title,
      subtitle: enabled ? item.summary : disabledMessage ?? l10n.catalogOpenChatFirst,
      enabled: enabled,
      // 「网页版」 itself needs no badge saying so.
      badge: unread > 0
          ? (unread > 99 ? '99+' : '$unread')
          : item.webOnly && item.web != const DshWebTarget()
          ? l10n.commonWeb
          : null,
      corner: onOpenWeb == null
          ? null
          : IconButton(
              tooltip: l10n.commonOpenInWeb,
              padding: EdgeInsets.zero,
              iconSize: FeatureCard.cornerIcon,
              onPressed: enabled ? onOpenWeb : null,
              icon: Icon(AppIcons.webApp, color: scheme.onSurfaceVariant),
            ),
      onTap: onOpen,
    );
  }
}

/// The hub's overview: which conversation the 「当前对话」 tiles act on; a tap
/// goes back to it.
class _ConversationCard extends ConsumerWidget {
  const _ConversationCard({required this.sessionId, this.title, this.agent});

  final String? agent;

  final String? sessionId;
  final String? title;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final open = sessionId != null || agent != null;
    return OverviewCard(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      leading: OverviewGlyph(open ? AppIcons.chat : AppIcons.conversations, tint: open ? 0 : 7),
      title: Text(open ? (agent ?? title ?? l10n.commonUntitledChat) : l10n.catalogNoOpenChat),
      subtitle: Text(open ? l10n.catalogOpenChat : l10n.catalogOpenOrCreateChat),
      onTap: sessionId != null ? () => openSessionInChat(context, ref, sessionId) : null,
    );
  }
}

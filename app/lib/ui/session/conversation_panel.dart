// The side panel with a conversation open: 信息 and 插件, the terminal and the full page
// beside them, the shortcuts at its foot.
// Everything else about a conversation is on the page behind its title.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/account_state.dart' show accountBrowserProvider;
import '../../state/android_features.dart' show operatingSystemProvider;
import '../../state/host_display_order.dart';
import '../../state/hosts_state.dart';
import '../../state/quick_panel_state.dart';
import '../../state/settings_state.dart';
import '../common/brief_notice.dart';
import '../common/segmented_pill.dart';
import '../shell/drawer/drawer_destination.dart';
import '../shell/quick_panel.dart';
import '../terminal/terminal_page.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../web/web_navigation.dart';
import '../web/web_view_page.dart';
import '../workspace/text_prompt.dart';
import 'conversation_overview.dart' show openConversationTab;
import 'conversation_panes.dart';

/// Which side is showing, and which plugin; they come back as they were left.
class ConversationPaneController extends Notifier<String> {
  @override
  String build() => ConversationPanel.info;

  void select(String section) => state = section;
}

final conversationPaneProvider = NotifierProvider<ConversationPaneController, String>(ConversationPaneController.new);

class ConversationPluginController extends Notifier<String?> {
  @override
  String? build() => null;

  void select(String id) => state = id;
}

final conversationPluginProvider = NotifierProvider<ConversationPluginController, String?>(
  ConversationPluginController.new,
);

final conversationPluginOrderProvider = NotifierProvider<HostDisplayOrder, List<String>>(
  () => HostDisplayOrder('plugin_panel_order', keepMissing: true),
);

class ConversationPanel extends ConsumerWidget {
  const ConversationPanel({super.key, required this.sessionId, required this.onOpen});

  final String sessionId;
  final ValueChanged<DrawerDestination> onOpen;

  static const info = 'info';
  static const plugins = 'plugins';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final section = ref.watch(conversationPaneProvider);
    final destinations = ref.watch(quickPanelProvider.select((p) => p.items));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Row(
            children: [
              Expanded(
                child: SegmentedPill<String>(
                  segments: [PillSegment(info, l10n.shellPanelOverview), PillSegment(plugins, l10n.hubPlugins)],
                  selected: section,
                  onChanged: ref.read(conversationPaneProvider.notifier).select,
                ),
              ),
              const SizedBox(width: 4),
              const BrowserPanelKey(),
              PanelKey(
                key: const ValueKey('pane-terminal'),
                icon: AppIcons.terminal,
                label: l10n.hubTerminal,
                onTap: () => Navigator.of(context).push(TerminalPage.route(sessionId)),
              ),
              PanelKey(
                key: const ValueKey('pane-open-full'),
                icon: AppIcons.openExternal,
                label: l10n.shellPanelOpenFull,
                onTap: () => openConversationTab(context, sessionId, null),
              ),
            ],
          ),
        ),
        Expanded(
          // Not the chat's scroll controller, which a tap on the status bar goes to.
          child: PrimaryScrollController.none(
            child: AnimatedSwitcher(
              // Stop exposing the old conversation's plugin actions immediately.
              key: ValueKey((ref.watch(activeHostProvider), sessionId)),
              duration: AppMotion.of(context, AppMotion.quick),
              child: KeyedSubtree(
                key: ValueKey('$sessionId/$section'),
                child: section == info
                    ? ConversationPane.overview.build(sessionId)
                    : _Plugins(sessionId: sessionId, onOpen: onOpen),
              ),
            ),
          ),
        ),
        if (destinations.isNotEmpty) PanelShortcuts(destinations: destinations, onOpen: onOpen),
      ],
    );
  }
}

/// The side panel's foot: the shortcuts 快捷入口 lists, as keys.
class PanelShortcuts extends StatelessWidget {
  const PanelShortcuts({super.key, required this.destinations, required this.onOpen});

  final List<DrawerDestination> destinations;
  final ValueChanged<DrawerDestination> onOpen;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Balance the rows instead of leaving one shortcut by itself.
          final capacity = math.max(1, constraints.maxWidth ~/ PanelKey.size);
          final rows = (destinations.length / capacity).ceil();
          int start(int row) => (row * destinations.length / rows).ceil();
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var row = 0; row < rows; row++)
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    for (final destination in destinations.getRange(start(row), start(row + 1)))
                      PanelKey(
                        key: ValueKey('quick-panel-${destination.name}'),
                        icon: destination.icon,
                        label: destination.label(l10n),
                        onTap: () => onOpen(destination),
                      ),
                  ],
                ),
            ],
          );
        },
      ),
    );
  }
}

/// 插件: always there. One panel fills it, several get a row to pick from, none says so
/// and leads to where plugins come from.
class _Plugins extends ConsumerWidget {
  const _Plugins({required this.sessionId, required this.onOpen});

  final String sessionId;
  final ValueChanged<DrawerDestination> onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final available = ConversationPane.pluginsFor(ref, sessionId);
    final panes = inDisplayOrder(available, ref.watch(conversationPluginOrderProvider), (p) => p.id);
    if (panes.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(AppIcons.plugin, size: 28, color: theme.colorScheme.onSurfaceVariant),
              const SizedBox(height: 12),
              Text(
                l10n.shellPanelNoPlugins,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              TextButton(
                key: const ValueKey('pane-find-plugins'),
                onPressed: () => onOpen(DrawerDestination.plugins),
                child: Text(l10n.hubPlugins),
              ),
            ],
          ),
        ),
      );
    }
    final picked = ref.watch(conversationPluginProvider);
    final pane = panes.where((p) => p.id == picked).firstOrNull ?? panes.first;
    final body = KeyedSubtree(key: ValueKey('$sessionId/${pane.id}'), child: pane.build(sessionId));
    // Adding the status chip must not remount a form in the existing panel.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (panes.length > 1)
          SizedBox(
            height: 40,
            child: ReorderableListView.builder(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 0, 10, 8),
              buildDefaultDragHandles: false,
              itemCount: panes.length,
              onReorderStart: (_) => Feel.press(),
              onReorderItem: (from, to) {
                if (from == to) return;
                // The default first panel can move without switching its body.
                ref.read(conversationPluginProvider.notifier).select(pane.id);
                final ids = panes.map((p) => p.id).toList();
                ids.insert(to, ids.removeAt(from));
                unawaited(ref.read(conversationPluginOrderProvider.notifier).save(ids));
              },
              itemBuilder: (context, i) {
                final p = panes[i];
                return ReorderableDelayedDragStartListener(
                  key: ValueKey('panel-chip|${p.id}'),
                  index: i,
                  child: Tooltip(
                    message: l10n.shellDragToReorder,
                    triggerMode: TooltipTriggerMode.manual,
                    child: Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: PanelChip(
                        key: ValueKey('pane-${p.id}'),
                        icon: p.icon,
                        label: p.label(),
                        selected: p.id == pane.id,
                        onTap: () {
                          Feel.tick();
                          ref.read(conversationPluginProvider.notifier).select(p.id);
                        },
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        Expanded(child: body),
      ],
    );
  }
}

/// One of several panes to pick between: a capsule with its glyph and name.
class PanelChip extends StatelessWidget {
  const PanelChip({super.key, required this.icon, required this.label, required this.selected, required this.onTap});

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final content = selected ? colors.onSurface : colors.onSurfaceVariant;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      excludeSemantics: true,
      onTap: onTap,
      child: InkResponse(
        onTap: onTap,
        highlightShape: BoxShape.rectangle,
        borderRadius: BorderRadius.circular(16),
        child: AnimatedContainer(
          duration: AppMotion.of(context, AppMotion.quick),
          curve: AppMotion.std,
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: ShapeDecoration(
            color: colors.onSurface.withValues(alpha: selected ? 0.1 : 0.04),
            shape: const StadiumBorder(),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: content),
              const SizedBox(width: 5),
              Text(label, maxLines: 1, style: theme.textTheme.labelMedium?.copyWith(color: content)),
            ],
          ),
        ),
      ),
    );
  }
}

/// A user-opened browser tab, independent of the host and its agent tools.
class BrowserPanelKey extends ConsumerWidget {
  const BrowserPanelKey({super.key});

  Future<void> _open(BuildContext context, WidgetRef ref) async {
    final l10n = context.l10n;
    final address = await showTextPrompt(
      context,
      title: l10n.agentCmdBrowser,
      hint: l10n.engineFieldHttpUrlHint,
      keyboardType: TextInputType.url,
      confirm: l10n.commonOpen,
      mono: true,
      validate: (value) => sidebarBrowserUrl(value) == null ? l10n.stateProviderUrlInvalid : null,
    );
    if (address == null || !context.mounted) return;
    final url = Uri.parse(address);
    final settings = ref.read(settingsProvider);
    if (settings.sidebarBrowser && hasSidebarWebView(ref.read(operatingSystemProvider))) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => WebViewPage(
            url: url,
            title: l10n.agentCmdBrowser,
            sidebarBrowser: true,
            allowOpenExternal: true,
            hybridComposition: settings.webHybridComposition,
          ),
        ),
      );
      return;
    }
    if (!await ref.read(accountBrowserProvider).open(url) && context.mounted) {
      showBriefNotice(context, l10n.engineAccountBrowserFailed);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) => PanelKey(
    icon: AppIcons.browser,
    label: context.l10n.agentCmdBrowser,
    onTap: () => unawaited(_open(context, ref)),
  );
}

/// A key in the panel's head or foot: a glyph, named by its tooltip.
class PanelKey extends StatelessWidget {
  static const size = 40.0;

  const PanelKey({super.key, required this.icon, required this.label, required this.onTap});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      onTap: onTap,
      child: Tooltip(
        message: label,
        child: InkResponse(
          onTap: onTap,
          radius: 22,
          child: SizedBox.square(
            dimension: size,
            child: Icon(icon, size: 20, color: colors.onSurfaceVariant),
          ),
        ),
      ),
    );
  }
}

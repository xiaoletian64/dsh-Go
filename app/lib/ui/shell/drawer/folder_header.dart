// A folder in the drawer list: its header row and the
// members it reveals.

import 'package:dsh_client/dsh_client.dart' show Workspace;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../desktop/ui/desktop_bits.dart' show DesktopKey;
import '../../../l10n/l10n.dart';
import '../../../state/workspaces_state.dart';
import '../../../state/drawer_view_state.dart';
import '../../../state/quick_panel_state.dart';
import '../../common/expand_reveal.dart';
import '../../common/pressable.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import 'folder_mark.dart';
import 'session_tile.dart';

/// A folder's row: the mark on the 20 line, the name, the member count and a
/// chevron that turns as the folder opens. Same 44 height and 10 edges as a
/// conversation row. Tap: open or close. Long press: the folder's actions.
class DrawerFolderHeader extends StatelessWidget {
  const DrawerFolderHeader({
    super.key,
    required this.folder,
    required this.count,
    required this.onTap,
    required this.onLongPress,
    this.pending = false,
    this.running = false,
    this.unread = 0,
  });

  final DrawerFolder folder;
  final int count;
  final bool pending;
  final bool running;
  final int unread;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  /// Mark slot (members' titles start [SessionTile.folderIndent] in).
  static const mark = 20.0;

  /// Optical shift of the chevron (its glyph carries its own air).
  static const chevronNudge = 4.0;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return _GroupHeader(
      name: folder.name,
      label: [
        count == 0 ? l10n.shellFolderLabel(folder.name) : l10n.shellFolderChatCount(folder.name, count),
        if (pending) l10n.shellPending,
        if (running) l10n.shellCurrentlyRunning,
        if (unread > 0) l10n.shellUnreadCount(unread),
      ].join(' · '),
      status: pending || running || unread > 0
          ? Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4,
              children: [
                if (pending) Icon(AppIcons.toConfirm, size: 16, color: DshColors.of(context).warning),
                if (running) Icon(AppIcons.running, size: 16, color: Theme.of(context).colorScheme.primary),
                if (unread > 0) Badge.count(count: unread),
              ],
            )
          : null,
      icon: (size) => FolderMarkGlyph.of(folder, size: size),
      count: count,
      open: !folder.collapsed,
      onTap: onTap,
      onLongPress: onLongPress,
    );
  }
}

class DrawerPinnedHeader extends StatelessWidget {
  const DrawerPinnedHeader({super.key, required this.block, required this.onTap});

  final PinnedBlock block;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final name = context.l10n.commonPin;
    return _GroupHeader(
      name: name,
      label: '$name, ${block.items.length}',
      icon: (size) => Icon(AppIcons.pin, size: size, color: DshColors.of(context).textTertiary),
      count: block.items.length,
      open: !block.collapsed,
      onTap: onTap,
    );
  }
}

// Two projects can share a folder name on different drives.
final _duplicateProjectTitles = Provider<Set<String>>((ref) {
  final seen = <String>{};
  final duplicates = <String>{};
  for (final workspace in ref.watch(drawerProjectsProvider)) {
    final title = workspaceTitle(workspace);
    if (!seen.add(title)) duplicates.add(title);
  }
  return duplicates;
});

/// Keep room for titles, actions and timestamps on narrow drawers.
double projectIndent(int depth) => 12.0 * depth.clamp(0, 4);

/// Native and external-agent projects share the same expansion state.
class DrawerProjectHeader extends ConsumerWidget {
  const DrawerProjectHeader({
    super.key,
    required this.workspace,
    required this.count,
    required this.collapsed,
    required this.onNewChat,
    this.depth = 0,
    this.onCollapse,
  });

  final Workspace workspace;
  final int count;
  final bool collapsed;
  final VoidCallback? onNewChat;
  final int depth;
  final VoidCallback? onCollapse;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = workspace.workspaceId;
    final title = workspaceTitle(workspace);
    final prefs = ref.read(workspacePrefsProvider.notifier);
    final selected = ref.watch(workspacePrefsProvider.select((p) => p.selected == id));
    return Row(
      children: [
        if (depth > 0) SizedBox(width: projectIndent(depth)),
        Expanded(
          child: Tooltip(
            message: workspace.path,
            child: _GroupHeader(
              name: ref.watch(_duplicateProjectTitles).contains(title) ? workspace.path : title,
              label: context.l10n.shellFolderChatCount(workspace.path, count),
              icon: (size) => Icon(
                AppIcons.workspace,
                size: size,
                color: selected ? Theme.of(context).colorScheme.primary : DshColors.of(context).textTertiary,
              ),
              count: count,
              open: !collapsed,
              onTap: () {
                if (!collapsed) onCollapse?.call();
                prefs.toggleProject(id);
              },
            ),
          ),
        ),
        if (onNewChat != null)
          DesktopKey(
            key: ValueKey('project-chat-$id'),
            icon: AppIcons.add,
            tooltip: '${context.l10n.commonNewChat} · ${workspace.path}',
            onPressed: () {
              prefs.showProjects(startIn: id);
              onNewChat!();
            },
          ),
      ],
    );
  }
}

class _GroupHeader extends ConsumerWidget {
  const _GroupHeader({
    required this.name,
    required this.label,
    required this.icon,
    required this.count,
    required this.open,
    required this.onTap,
    this.onLongPress,
    this.status,
  });

  final String name;
  final String label;
  final Widget? status;
  final Widget Function(double size) icon;
  final int count;
  final bool open;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final small = ref.watch(quickPanelProvider.select((prefs) => prefs.smallGroupIcons));
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    return Semantics(
      header: true,
      button: true,
      expanded: open,
      label: label,
      onTap: onTap,
      onLongPress: onLongPress,
      excludeSemantics: true,
      child: Pressable(
        scale: 0.985,
        behavior: HitTestBehavior.translucent,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onTap,
            onLongPress: onLongPress,
            // The long press feels its own way; InkWell's would buzz a second time.
            enableFeedback: false,
            splashFactory: rowSplash(context),
            customBorder: Squircle.border(AppShape.md),
            child: SizedBox(
              height: SessionTile.height,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Row(
                  children: [
                    SizedBox.square(
                      dimension: DrawerFolderHeader.mark,
                      child: Center(child: icon(small ? 16 : DrawerFolderHeader.mark)),
                    ),
                    const SizedBox(width: SessionTile.folderIndent - DrawerFolderHeader.mark),
                    Expanded(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyLarge?.copyWith(
                          fontSize: 15,
                          height: 1.4,
                          color: theme.colorScheme.onSurface,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    if (status case final markers?) ...[const SizedBox(width: 8), markers],
                    if (count > 0) ...[
                      const SizedBox(width: 8),
                      Text(
                        '$count',
                        style: AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: colors.textTertiary)),
                      ),
                    ],
                    const SizedBox(width: 4),
                    // The chevron's glyph sits ~5 inside its box; 4 out puts its
                    // ink on the line where the rows' markers end.
                    Transform.translate(
                      offset: const Offset(DrawerFolderHeader.chevronNudge, 0),
                      child: AnimatedRotation(
                        turns: open ? 0 : -0.25,
                        duration: AppMotion.of(context, AppMotion.collapse),
                        curve: AppMotion.collapseCurve,
                        child: Icon(AppIcons.expand, size: 18, color: colors.textTertiary),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A folder's members under its header, opening and closing with
/// [ExpandReveal]. An empty folder says so on the members' line.
class DrawerFolderBody extends StatelessWidget {
  const DrawerFolderBody({super.key, required this.open, required this.childrenBuilder});

  final bool open;
  final List<Widget> Function() childrenBuilder;

  @override
  Widget build(BuildContext context) {
    return ExpandReveal(
      open: open,
      // ExpandReveal removes this subtree once closed. Defer constructing the
      // member tiles too, including folders that start collapsed.
      child: Builder(
        builder: (_) {
          final children = childrenBuilder();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: children.isEmpty ? const [_EmptyFolderLine()] : children,
          );
        },
      ),
    );
  }
}

class _EmptyFolderLine extends StatelessWidget {
  const _EmptyFolderLine();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    return SizedBox(
      height: 36,
      child: Padding(
        // The list sits on the 10 line; rows add 10 more, members the indent.
        padding: const EdgeInsets.only(left: 10 + SessionTile.folderIndent),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(
            l10n.shellNoChatsYet,
            style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
          ),
        ),
      ),
    );
  }
}

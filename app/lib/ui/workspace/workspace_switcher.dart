// The drawer's workspace switcher: one quiet row above the conversations
// (「全部对话 ⌄」 / 「dsh-app ⌄」) that opens a sheet of the host's workspaces —
// pinned first, then groups, then the rest — with 「添加工作区」 and
// 「管理工作区」. Picking one filters the drawer and new conversations start
// there (official sidebar: `dsh-client-ui-workspace`).

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/platform.dart';
import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/agent_backend_state.dart';
import '../../state/connection_state.dart';
import '../../state/drawer_view_state.dart';
import '../../state/session_search.dart' show folderLabel;
import '../../state/workspaces_state.dart';
import '../chat/agent/agent_mark.dart';
import '../common/app_sheet.dart';
import '../common/empty_view.dart';
import '../common/list_page_row.dart';
import '../common/row_marks.dart';
import '../common/search_capsule.dart';
import '../common/sheet_navigator.dart';
import '../common/sheet_title_bar.dart';
import '../shell/drawer/agent_session_list.dart' show agentSessionRowsProvider;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'ungrouped_chats.dart';
import 'workspace_actions.dart';
import 'workspace_format.dart';
import 'workspace_group_header.dart';

/// Includes directories from the current agent's history on agents-only Hosts.
bool hasAgentFolders(WidgetRef ref) =>
    ref.watch(activeAgentBackendProvider) != null &&
    ref.watch(agentHistoryFoldersProvider.select((s) => s.counts.isNotEmpty || s.selected != null));

/// The row in the drawer. Also available without DSH's workspace registry.
class WorkspaceSwitcher extends ConsumerWidget {
  const WorkspaceSwitcher({super.key, required this.onManage, this.onChatShown});

  /// Opens the management page (the drawer closes behind it).
  final VoidCallback onManage;
  final VoidCallback? onChatShown;

  /// Row height; the label sits on the drawer's 20 text line, the pressed
  /// highlight on its 10 edge line.
  static const height = 36.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final agentFolders = hasAgentFolders(ref);
    final path = agentFolders ? ref.watch(agentHistoryFoldersProvider.select((s) => s.selected)) : null;
    final ready = agentFolders || ref.watch(workspacesProvider.select((s) => s.ready));
    final scope = !ready && ref.watch(activeAgentBackendProvider) == null ? ref.watch(drawerScopeProvider) : null;
    final retained = scope?.readOnly == true ? scope : null;
    if (!ready && retained == null) return const SizedBox(width: double.infinity);
    final selected = ref.watch(selectedWorkspaceProvider);
    final (projects, nested) = ref.watch(workspacePrefsProvider.select((p) => (p.byProject, p.nestedProjects)));
    final theme = Theme.of(context);
    final tertiary = DshColors.of(context).textTertiary;
    final retainedLabel = retained?.workspaceLabel;
    final label = path != null
        ? folderLabel(path) ?? path
        : retainedLabel != null
        ? retainedLabel == 'default-workspace'
              ? defaultWorkspaceTitle
              : retainedLabel
        : projects
        ? nested
              ? l10n.remoteWorkspaceTree
              : l10n.agentScopeProject
        : selected == null
        ? l10n.remoteWorkspaceAllChats
        : workspaceTitle(selected);
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 0),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Semantics(
          button: true,
          enabled: ready,
          label: l10n.remoteWorkspaceSwitcherSemantics(label),
          excludeSemantics: true,
          child: InkWell(
            onTap: ready ? () => showWorkspaceSheet(context, onManage: onManage, onChatShown: onChatShown) : null,
            customBorder: Squircle.border(AppShape.md),
            child: SizedBox(
              height: height,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      path == null && selected == null && retained?.scoped != true
                          ? AppIcons.conversations
                          : AppIcons.workspace,
                      size: 18,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall,
                      ),
                    ),
                    const SizedBox(width: 2),
                    Icon(AppIcons.expand, size: 18, color: tertiary),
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

enum _SheetAction { add, typePath, manage }

/// 「工作区」: 全部对话, the host's workspaces, 「添加工作区」, 「管理工作区」.
Future<void> showWorkspaceSheet(
  BuildContext context, {
  required VoidCallback onManage,
  VoidCallback? onChatShown,
}) async {
  final action = await showAppSheet<_SheetAction>(
    context,
    isScrollControlled: true,
    builder: (_) => onChatShown == null
        ? const WorkspaceSheet()
        : SheetNavigator(root: (_) => WorkspaceSheet(onChatShown: onChatShown)),
  );
  if (!context.mounted) return;
  switch (action) {
    case _SheetAction.add:
      await addWorkspace(context, entry: isDesktop ? WorkspaceEntry.sidebar : WorkspaceEntry.browser);
    case _SheetAction.typePath:
      await addWorkspace(context, entry: WorkspaceEntry.typePath);
    case _SheetAction.manage:
      onManage();
    case null:
      break;
  }
}

class WorkspaceSheet extends ConsumerStatefulWidget {
  const WorkspaceSheet({super.key, this.onChatShown});

  /// Only drawers can open a conversation. A folder picker cannot.
  final VoidCallback? onChatShown;

  @override
  ConsumerState<WorkspaceSheet> createState() => _WorkspaceSheetState();
}

class _WorkspaceSheetState extends ConsumerState<WorkspaceSheet> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final workspaces = ref.watch(workspacesProvider.select((s) => s.workspaces));
    final history = hasAgentFolders(ref) ? ref.watch(agentHistoryFoldersProvider) : null;
    final registered = {for (final w in workspaces) normalizeWorkspacePath(w.path)};
    final historyPaths = {
      if (history != null)
        for (final path in history.counts.keys) normalizeWorkspacePath(path),
    };
    final folders = [
      if (history != null)
        for (final path in history.counts.keys)
          if (!registered.contains(normalizeWorkspacePath(path))) path,
    ];
    final searchable = workspaces.length + folders.length >= 5 || _search.text.isNotEmpty;
    final query = _search.text.trim().toLowerCase();
    if (query.isNotEmpty) folders.removeWhere((path) => !path.toLowerCase().contains(query));
    var sections = ref.watch(query.isEmpty ? visibleWorkspaceSectionsProvider : workspaceSectionsProvider);
    final selected = ref.watch(selectedWorkspaceProvider)?.workspaceId;
    final (projects, nested) = ref.watch(workspacePrefsProvider.select((p) => (p.byProject, p.nestedProjects)));
    final counts = _switcherCounts(ref);
    final onChatShown = widget.onChatShown;
    final ungrouped = onChatShown != null && ref.watch(activeAgentBackendProvider) == null
        ? ref.watch(ungroupedChatsProvider).length
        : 0;
    final registry = history == null || ref.watch(workspacesProvider.select((s) => s.ready));
    final local = workspaces.isNotEmpty && ref.watch(activeConnectionProvider.select((c) => c.value?.isLocal ?? true));
    final scope = history == null ? null : ref.watch(agentHistoryScopeProvider);
    final backend = scope?.backend;
    final label = backend != null && ref.exists(agentBackendsProvider)
        ? ref.watch(agentBackendsProvider).value?.backends.where((b) => b.id == backend).firstOrNull?.label ?? backend
        : backend;
    final prefs = ref.read(workspacePrefsProvider.notifier);

    if (query.isNotEmpty) {
      // Filtering before grouping could reorder groups. Pinned rows still match their saved group.
      final groups = ref.watch(workspacePrefsProvider);
      bool matches(String? text) => text?.toLowerCase().contains(query) ?? false;
      final filtered = <WorkspaceSection>[];
      for (final section in sections) {
        final items = [
          for (final w in section.items)
            if (matches(workspaceTitle(w)) ||
                matches(w.path) ||
                matches(displayPath(w.path, local: local)) ||
                matches(groups.groupFor(w.workspaceId)?.label))
              w,
        ];
        if (items.isNotEmpty) {
          filtered.add(WorkspaceSection(section.kind, section.group?.label ?? section.title, items));
        }
      }
      sections = filtered;
    }

    void pick(String? id) {
      if (history != null) ref.read(agentHistoryFoldersProvider.notifier).select(null);
      if (registry) prefs.select(id);
      Navigator.of(context).pop();
    }

    const margin = EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12);
    final height = MediaQuery.sizeOf(context).height * 0.85;
    return SafeArea(
      top: false,
      minimum: EdgeInsets.only(bottom: searchable ? MediaQuery.viewInsetsOf(context).bottom : 0),
      child: ConstrainedBox(
        // Keep the field still as the result list shrinks.
        constraints: BoxConstraints(minHeight: searchable ? height : 0, maxHeight: height),
        child: SingleChildScrollView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar(l10n.remoteWorkspace),
              if (searchable)
                Padding(
                  padding: margin,
                  child: SearchCapsule(
                    controller: _search,
                    hint: MaterialLocalizations.of(context).searchFieldLabel,
                    onChanged: (_) => setState(() {}),
                    onClear: () => setState(_search.clear),
                  ),
                ),
              if (query.isEmpty)
                SheetGroup(
                  margin: margin,
                  children: [
                    _ChoiceRow(
                      icon: AppIcons.conversations,
                      title: l10n.remoteWorkspaceAllChats,
                      count: counts[null]!,
                      selected: history?.selected == null && !projects && selected == null,
                      onTap: () => pick(null),
                    ),
                    if (ungrouped > 0 && onChatShown != null)
                      ListPageRow(
                        icon: AppIcons.workspaceGroup,
                        title: l10n.remoteWorkspaceUngrouped,
                        meta: '$ungrouped',
                        onTap: () => SheetNavigator.of(context).push((_) => UngroupedChats(onChatShown: onChatShown)),
                      ),
                    if (workspaces.isNotEmpty)
                      for (final tree in [
                        false,
                        if (nested || ref.watch(workspaceProjectParentsProvider).isNotEmpty) true,
                      ])
                        _ChoiceRow(
                          icon: tree ? AppIcons.timeline : AppIcons.workspaceGroup,
                          title: tree ? l10n.remoteWorkspaceTree : l10n.agentScopeProject,
                          count: counts[null]!,
                          selected: history?.selected == null && projects && nested == tree,
                          onTap: () {
                            if (history != null) ref.read(agentHistoryFoldersProvider.notifier).select(null);
                            prefs.showProjects(nested: tree);
                            Navigator.of(context).pop();
                          },
                        ),
                  ],
                )
              else if (sections.isEmpty && folders.isEmpty)
                EmptyView(
                  icon: AppIcons.noResults,
                  title: l10n.botsNoResults,
                  compact: true,
                  padding: const EdgeInsets.symmetric(vertical: 24),
                ),
              for (final section in sections)
                SheetGroup(
                  title: section.group == null ? section.title : null,
                  margin: margin.copyWith(left: margin.left + groupIndent(section.group)),
                  children: [
                    if (section.group case final group?) WorkspaceGroupHeader(group),
                    for (final w in section.items)
                      _ChoiceRow(
                        icon: AppIcons.workspace,
                        badge: backend != null && label != null && historyPaths.contains(normalizeWorkspacePath(w.path))
                            ? AgentGlyph(id: backend, label: label)
                            : null,
                        title: workspaceTitle(w),
                        subtitle: displayPath(w.path, local: local),
                        count: counts[w.workspaceId] ?? 0,
                        selected: history?.selected != null
                            ? sameWorkspacePath(history!.selected!, w.path)
                            : !projects && selected == w.workspaceId,
                        onTap: () => pick(w.workspaceId),
                        onLongPress: feelPress(() => showWorkspaceActions(context, w)),
                      ),
                  ],
                ),
              if (folders.isNotEmpty && history != null && backend != null && label != null)
                SheetGroup(
                  title: l10n.agentBackendHistoryTitle(label),
                  margin: margin,
                  children: [
                    for (final path in folders)
                      _ChoiceRow(
                        leading: AgentMark(id: backend, label: label, size: 24),
                        title: folderLabel(path) ?? path,
                        subtitle: path,
                        count: history.counts[path]!,
                        selected: history.selected == path,
                        onTap: () {
                          if (ref.read(agentHistoryScopeProvider) != scope) return;
                          ref.read(agentHistoryFoldersProvider.notifier).select(path);
                          Navigator.of(context).pop();
                        },
                      ),
                  ],
                ),
              if (registry)
                SheetGroup(
                  margin: margin,
                  children: [
                    ListPageRow(
                      icon: AppIcons.newFolder,
                      title: l10n.remoteWorkspaceAdd,
                      chevron: false,
                      onTap: () => Navigator.of(context).pop(_SheetAction.add),
                    ),
                    if (isDesktop && ref.watch(activeConnectionProvider).value?.isThisComputer == true)
                      ListPageRow(
                        icon: AppIcons.enterPath,
                        title: l10n.remoteDirectoryEnterPath,
                        chevron: false,
                        onTap: () => Navigator.of(context).pop(_SheetAction.typePath),
                      ),
                    if (workspaces.isNotEmpty)
                      ListPageRow(
                        icon: AppIcons.configure,
                        title: l10n.remoteWorkspaceManage,
                        onTap: () => Navigator.of(context).pop(_SheetAction.manage),
                      ),
                  ],
                ),
              const SizedBox(height: 4),
            ],
          ),
        ),
      ),
    );
  }
}

/// Use only the agent catalog the drawer already has. Opening a switcher
/// must not start an ACP process or show counts from an unrelated backend.
Map<String?, int> _switcherCounts(WidgetRef ref) {
  if (!ref.exists(activeAgentBackendProvider) || ref.watch(activeAgentBackendProvider) == null) {
    return ref.watch(workspaceCountsProvider);
  }
  final all = agentSessionRowsProvider(null);
  if (ref.exists(all)) {
    final rows = ref.watch(all);
    final groups = projectRows(ref.watch(workspacesProvider).workspaces, rows, cwd: (row) => row.session.cwd);
    return {
      null: rows.length,
      for (final MapEntry(key: project, value: items) in groups.entries)
        if (project != null) project.workspaceId: items.length,
    };
  }
  final selected = ref.watch(selectedWorkspaceProvider);
  final scoped = agentSessionRowsProvider(selected?.path);
  return {null: 0, if (selected != null && ref.exists(scoped)) selected.workspaceId: ref.watch(scoped).length};
}

/// A row of the switcher: glyph, title (+ path), conversation count, and a
/// check on the one shown.
class _ChoiceRow extends StatelessWidget {
  const _ChoiceRow({
    this.icon,
    this.leading,
    this.badge,
    required this.title,
    required this.count,
    required this.selected,
    required this.onTap,
    this.subtitle,
    this.onLongPress,
  });

  final IconData? icon;
  final Widget? leading;
  final Widget? badge;
  final String title;
  final String? subtitle;
  final int count;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      child: GestureDetector(
        onLongPress: onLongPress,
        child: ListPageRow(
          icon: icon,
          leading: leading,
          badge: badge,
          title: title,
          subtitle: subtitle,
          meta: count == 0 ? null : '$count',
          // The ✓'s ink ends on the edge 「管理工作区」's › ends on.
          trailing: RowCheck(visible: selected),
          onTap: onTap,
        ),
      ),
    );
  }
}

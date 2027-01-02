// 「工作区」 (a list page): the host's workspaces as the official sidebar
// keeps them — pinned first, then groups, then the rest — each with its
// folder and how many conversations it holds. A row opens the workspace's
// sheet (rename, pin, group, new conversation there, remove); 「＋」 adds one.

import 'package:dsh_client/dsh_client.dart' show Workspace;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../../state/workspaces_state.dart';
import '../common/feature_tile.dart';
import '../common/list_page_row.dart';
import '../features/feature_kit.dart';
import '../features/feature_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import 'workspace_actions.dart';
import 'workspace_format.dart';
import 'workspace_group_header.dart';

class WorkspacesPage extends ConsumerStatefulWidget {
  const WorkspacesPage({super.key});

  @override
  ConsumerState<WorkspacesPage> createState() => _WorkspacesPageState();
}

class _WorkspacesPageState extends ConsumerState<WorkspacesPage> {
  bool _byFolder = false;
  final _collapsed = <String>{};

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final state = ref.watch(workspacesProvider);
    final byFolder = _byFolder && state.workspaces.length > 1;
    final sections = ref.watch(byFolder ? workspaceSectionsProvider : visibleWorkspaceSectionsProvider);
    final counts = ref.watch(workspaceCountsProvider);
    final local = ref.watch(activeConnectionProvider.select((c) => c.value?.isLocal ?? true));

    void add() => addWorkspace(context);

    final List<Widget> body;
    switch (state.status) {
      case WorkspacesStatus.offline:
        body = const [DshFeatureOffline()];
      case WorkspacesStatus.failed:
        body = [
          FeatureMessage(
            icon: AppIcons.error,
            title: l10n.remoteWorkspaceErrLoad,
            action: (l10n.commonRetry, () => ref.invalidate(workspacesProvider)),
          ),
        ];
      case WorkspacesStatus.loading:
        body = const [FeatureLoading()];
      case WorkspacesStatus.ready when state.workspaces.isEmpty:
        body = [
          FeatureMessage(
            tile: FeatureKind.workspace,
            title: l10n.remoteWorkspaceEmpty,
            body: l10n.remoteWorkspaceEmptyHint,
            action: (l10n.remoteWorkspaceAdd, add),
          ),
        ];
      case WorkspacesStatus.ready:
        var index = 0;
        Widget row(Workspace w) => FadeSlideIn(
          key: ValueKey(w.workspaceId),
          index: index++,
          child: ListPageRow(
            icon: AppIcons.workspace,
            title: workspaceTitle(w),
            subtitle: displayPath(w.path, local: local),
            meta: conversationCountLabel(counts[w.workspaceId] ?? 0),
            onTap: () => showWorkspaceActions(
              context,
              w,
              onNewConversation: () {
                startConversationIn(ref, w.workspaceId);
                Navigator.of(context).popUntil((route) => route.isFirst);
              },
            ),
          ),
        );
        final normal = sections.where((s) => s.kind != WorkspaceSectionKind.pinned);
        body = [
          for (final section in sections)
            if (!byFolder || section.kind == WorkspaceSectionKind.pinned)
              Padding(
                padding: const EdgeInsets.only(bottom: 24),
                child: ListPageCard(
                  title: section.group == null ? section.title : null,
                  margin: EdgeInsets.only(left: 16 + groupIndent(section.group), right: 16),
                  children: [
                    if (section.group case final group?) WorkspaceGroupHeader(group),
                    if (section.group != null && section.items.length > 1)
                      _orderedRows(section, row)
                    else
                      for (final item in section.items) row(item),
                  ],
                ),
              ),
          if (byFolder && normal.isNotEmpty)
            ListPageCard(children: _folderRows(normal.expand((s) => s.items), row, local: local)),
        ];
    }

    return AppPage.list(
      title: l10n.remoteWorkspace,
      subtitle: state.ready && state.workspaces.isNotEmpty
          ? Text(l10n.remoteWorkspaceCount(state.workspaces.length))
          : null,
      actions: [
        if (state.ready && state.workspaces.length > 1)
          GlassIconButton(
            icon: _byFolder ? AppIcons.workspaceGroup : AppIcons.folderOpen,
            tooltip: _byFolder ? l10n.remoteWorkspaceManualGroups : l10n.remoteWorkspacePathTree,
            onPressed: () => setState(() => _byFolder = !_byFolder),
          ),
        // The empty state carries its own 「添加工作区」.
        if (state.ready && state.workspaces.isNotEmpty)
          GlassIconButton(icon: AppIcons.add, tooltip: l10n.remoteWorkspaceAdd, onPressed: add),
      ],
      children: body,
    );
  }

  Widget _orderedRows(WorkspaceSection section, Widget Function(Workspace) row) {
    final items = section.items;
    return ReorderableListView(
      key: ValueKey((ref.watch(activeHostProvider), section.group!.key)),
      shrinkWrap: true,
      primary: false,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      buildDefaultDragHandles: false,
      onReorderItem: (from, to) {
        if (from == to) return;
        final ids = [for (final item in items) item.workspaceId];
        ids.insert(to, ids.removeAt(from));
        ref.read(workspacePrefsProvider.notifier).orderGroup(ids);
      },
      children: [
        for (final (i, item) in items.indexed)
          Row(
            key: ValueKey(item.workspaceId),
            children: [
              Expanded(child: row(item)),
              ReorderableDragStartListener(
                key: ValueKey('workspace-order-${item.workspaceId}'),
                index: i,
                child: Tooltip(
                  message: context.l10n.shellDragToReorder,
                  child: const SizedBox.square(dimension: 44, child: Icon(AppIcons.dragHandle, size: 20)),
                ),
              ),
            ],
          ),
      ],
    );
  }

  /// Only group registered workspace paths. Never walk the host filesystem
  /// or change the user's manual groups when switching views.
  List<Widget> _folderRows(Iterable<Workspace> workspaces, Widget Function(Workspace) row, {required bool local}) {
    final root = _Folder();
    for (final workspace in workspaces) {
      final parents = <String>[];
      for (var path = parentFolder(workspace.path); path != null; path = parentFolder(path)) {
        parents.add(path);
      }
      var folder = root;
      for (final path in parents.reversed) {
        folder = folder.children.putIfAbsent(path, _Folder.new);
      }
      folder.items.add(workspace);
    }

    final rows = <Widget>[];
    void visit(_Folder folder, double inset) {
      final pad = EdgeInsets.only(left: inset);
      for (final workspace in folder.items) {
        rows.add(Padding(padding: pad, child: row(workspace)));
      }
      for (final entry in folder.children.entries) {
        final child = entry.value;
        // Collapse a single path prefix into its first useful label.
        if (child.items.isEmpty && child.children.length == 1) {
          visit(child, inset);
          continue;
        }
        final path = entry.key;
        final closed = _collapsed.contains(path);
        rows.add(
          Padding(
            padding: pad,
            child: ListPageRow(
              icon: closed ? AppIcons.folder : AppIcons.folderOpen,
              title: displayPath(path, local: local),
              titleMaxLines: 2,
              trailing: Icon(closed ? AppIcons.expand : AppIcons.collapse, size: 18),
              chevron: false,
              onTap: () => setState(() => closed ? _collapsed.remove(path) : _collapsed.add(path)),
            ),
          ),
        );
        if (!closed) visit(child, (inset + 12).clamp(0, 48));
      }
    }

    visit(root, 0);
    return rows;
  }
}

class _Folder {
  final items = <Workspace>[];
  final children = <String, _Folder>{};
}

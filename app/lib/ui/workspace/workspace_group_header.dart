import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/workspaces_state.dart';
import '../common/list_page_row.dart';
import '../theme/app_icons.dart';

/// Shared by Manage Workspaces and the drawer switcher.
class WorkspaceGroupHeader extends ConsumerWidget {
  const WorkspaceGroupHeader(this.group, {super.key});

  final WorkspaceGroup group;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final closed = ref.watch(workspacePrefsProvider.select((p) => p.collapsedGroups.contains(group.key)));
    return Semantics(
      header: true,
      expanded: !closed,
      child: ListPageRow(
        icon: closed ? AppIcons.folder : AppIcons.folderOpen,
        title: group.name,
        titleMaxLines: 2,
        trailing: Icon(closed ? AppIcons.expand : AppIcons.collapse, size: 18),
        chevron: false,
        onTap: () => ref.read(workspacePrefsProvider.notifier).toggleGroup(group),
      ),
    );
  }
}

double groupIndent(WorkspaceGroup? group) => ((group?.parents.length ?? 0) * 12.0).clamp(0.0, 48.0);

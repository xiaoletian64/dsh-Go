import 'package:dsh_client/dsh_client.dart' show Workspace;
import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../../state/drawer_view_state.dart';
import '../../../state/workspaces_state.dart' show workspaceTitle;
import '../../common/app_sheet.dart';
import '../../common/list_page_row.dart';
import '../../common/sheet_title_bar.dart';
import '../../theme/app_icons.dart';

/// Dismissal leaves the rule intact. Selecting the first row clears it.
Future<({String? id})?> showFolderWorkspaceSheet(
  BuildContext context,
  DrawerFolder folder,
  DrawerView view,
  List<Workspace> workspaces,
) => showAppSheet<({String? id})>(
  context,
  isScrollControlled: true,
  builder: (sheet) {
    final l10n = sheet.l10n;
    final linked = {
      for (final f in view.folders)
        if (f.autoFile case final rule?) rule.id: f.name,
    };
    Widget choice(Workspace? workspace) {
      final id = workspace?.workspaceId;
      final selected = folder.autoFile?.id == id;
      return ListPageRow(
        icon: workspace == null ? AppIcons.disconnected : AppIcons.workspace,
        title: workspace == null ? l10n.shellLinkWorkspaceOff : workspaceTitle(workspace),
        subtitle: workspace?.path,
        meta: selected ? null : linked[id],
        trailing: selected ? Icon(AppIcons.selected, size: 20, color: Theme.of(sheet).colorScheme.primary) : null,
        chevron: false,
        onTap: () => Navigator.of(sheet).pop((id: id)),
      );
    }

    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(l10n.shellLinkWorkspace, maxLines: 2),
            Padding(
              padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
              child: Text(l10n.shellLinkWorkspaceHint, style: Theme.of(sheet).textTheme.bodySmall),
            ),
            SheetGroup(children: [choice(null), for (final workspace in workspaces) choice(workspace)]),
          ],
        ),
      ),
    );
  },
);

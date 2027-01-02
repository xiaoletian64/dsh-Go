part of 'drawer_view_state.dart';

/// Only run while a folder opts in. Wait for both live lists: a workspace
/// edge can precede the session itself, or arrive after its first message.
final drawerWorkspaceFilingProvider = Provider.autoDispose<void>((ref) {
  final view = ref.watch(drawerViewProvider);
  final titles = view.folders.any((f) => f.byTitle != null);
  if (!titles && !view.folders.any((f) => f.autoFile != null)) return;
  final chats = _workspaceChats(ref);
  if (chats == null) return;
  final (:rows, :registry) = chats;
  final bot = ref.watch(dsBotSessionFilterProvider);
  final host = ref.watch(activeHostProvider);
  final versions = titles ? ref.watch(drawerReplyVersionsProvider) : null;
  if (titles && view.groupVersions && versions == null) return;
  final visible = {
    for (final s in rows)
      if (!bot(host, s.sessionId)) s.sessionId: s,
  };
  unawaited(ref.read(drawerViewProvider.notifier)._fileNewChats(registry, visible, versions));
});

extension DrawerWorkspaceFiling on DrawerViewController {
  /// One destination per workspace. Changing or removing a rule never moves
  /// existing members. A manually moved chat stays wherever the person put it.
  Future<void> linkWorkspace(String folderId, Workspace? workspace, {bool Function()? isCurrent}) => _update((view) {
    final folder = view.byId(folderId);
    if (folder == null || folder.autoFile?.id == workspace?.workspaceId) return view;
    final rule = workspace == null ? null : (id: workspace.workspaceId, seen: workspace.sessionIds.toSet());
    return view.copyWith(
      folders: [
        for (final f in view.folders)
          if (f.id == folderId)
            f.copyWith(autoFile: () => rule)
          else if (rule != null && f.autoFile?.id == rule.id)
            f.copyWith(autoFile: () => null)
          else
            f,
      ],
    );
  }, isCurrent: isCurrent);

  Future<void> setTitlePrefix(String folderId, String text, {bool Function()? isCurrent}) => _update((view) {
    final folder = view.byId(folderId);
    final prefix = text.trim();
    if (folder == null || (folder.byTitle?.prefix ?? '') == prefix) return view;
    return view.copyWith(
      folders: [
        for (final f in view.folders)
          if (f.id == folderId)
            f.copyWith(byTitle: () => prefix.isEmpty ? null : (prefix: prefix, seen: <String>{}))
          else if (f.byTitle?.prefix == prefix)
            f.copyWith(byTitle: () => null)
          else
            f,
      ],
    );
  }, isCurrent: isCurrent);

  Future<void> _fileNewChats(
    WorkspacesState registry,
    Map<String, SessionSummary> visible,
    ReplyVersionsState? versions,
  ) => _update((view) {
    String group(String id) => versions?.drawerGroupId(id) ?? id;
    final occupied = view.folderOf.keys.map(group).toSet();
    bool claim(String id) => occupied.add(group(id));
    final folders = [...view.folders];
    var changed = false;
    for (final (i, folder) in view.folders.indexed) {
      final rule = folder.autoFile;
      if (rule == null) continue;
      final workspace = registry.byId(rule.id);
      if (workspace == null) continue;
      final fresh = {
        for (final id in workspace.sessionIds)
          if (visible.containsKey(id) && !rule.seen.contains(id)) id,
      };
      if (fresh.isEmpty) continue;
      changed = true;
      folders[i] = folder.copyWith(
        autoFile: () => (id: rule.id, seen: {...rule.seen, ...fresh}),
        sessionIds: [...fresh.where(claim), ...folder.sessionIds],
      );
    }
    // Explicit assignments and workspace rules take precedence. A late title
    // can qualify a chat, but subsequent title edits never move it again.
    for (final (i, folder) in folders.indexed) {
      final rule = folder.byTitle;
      if (rule == null) continue;
      final fresh = {
        for (final row in visible.values)
          if (!rule.seen.contains(row.sessionId) && (row.title?.trimLeft().startsWith(rule.prefix) ?? false))
            row.sessionId,
      };
      if (fresh.isEmpty) continue;
      changed = true;
      folders[i] = folder.copyWith(
        byTitle: () => (prefix: rule.prefix, seen: {...rule.seen, ...fresh}),
        sessionIds: [...fresh.where(claim), ...folder.sessionIds],
      );
    }
    return changed ? view.copyWith(folders: folders) : view;
  });
}

// Workspaces of the active host, mirroring the official sidebar
// (`dsh-client-ui-workspace` over `dsh-api-workspace-controller`):
//
// * the Host owns the registry: folders, titles, order, which conversations
//   belong where (`Workspace.sessionIds`) and the pinned conversations
//   (`workspace/follow`, a baseline then increments);
// * the phone keeps its own view of it per host (`WorkspacePrefs`): the
//   workspace the drawer shows, pinned workspaces, groups and the folders
//   picked recently. The Host has no pin or group for a workspace, so these
//   stay on this phone.

import '../runtime/container_paths.dart';

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/l10n.dart';
import 'host_display_order.dart' show inDisplayOrder;
import 'hosts_state.dart';
import 'new_chat_modes.dart' show presetInsteadOfMissing;
import 'read_list_cache.dart';
import 'read_list_identity.dart';
import 'workspace_tree.dart';

// ── Host registry ────────────────────────────────────────────────────────────

enum WorkspacesStatus {
  /// No connection to a host.
  offline,

  /// Connected, waiting for the first baseline.
  loading,
  ready,

  /// The follow stream failed or closed before any baseline.
  failed,
}

/// What the active host reports about its workspaces.
class WorkspacesState {
  const WorkspacesState({
    this.status = WorkspacesStatus.offline,
    this.workspaces = const [],
    this.pinnedSessionIds = const [],
    this.archivedSessionIds = const [],
  });

  final WorkspacesStatus status;

  /// Registry order (newest first unless reordered elsewhere).
  final List<Workspace> workspaces;

  /// Pinned conversations, most recently pinned first.
  final List<String> pinnedSessionIds;
  final List<String> archivedSessionIds;

  bool get ready => status == WorkspacesStatus.ready;

  Workspace? byId(String? id) {
    if (id == null) return null;
    for (final w in workspaces) {
      if (w.workspaceId == id) return w;
    }
    return null;
  }

  WorkspacesState copyWith({
    WorkspacesStatus? status,
    List<Workspace>? workspaces,
    List<String>? pinnedSessionIds,
    List<String>? archivedSessionIds,
  }) => WorkspacesState(
    status: status ?? this.status,
    workspaces: workspaces ?? this.workspaces,
    pinnedSessionIds: pinnedSessionIds ?? this.pinnedSessionIds,
    archivedSessionIds: archivedSessionIds ?? this.archivedSessionIds,
  );
}

/// Follows `workspace/follow` on the active connection and runs the
/// registry mutations. Like the official client model: a newer row (by
/// `updatedAt`) wins over an older one, the stream's order wins over unary
/// replies, and a removed workspace never comes back from late data.
class WorkspacesController extends Notifier<WorkspacesState> {
  final Map<String, Workspace> _rows = {};
  List<String> _order = const [];
  final Set<String> _removed = {};
  DshClient? _client;
  ReadListIdentity? _identity;

  @override
  WorkspacesState build() {
    final r = ref;
    _rows.clear();
    _order = const [];
    _removed.clear();
    final conn = r.watch(readListLiveConnectionProvider);
    _client = conn?.client;
    _identity = conn == null ? null : r.watch(readListIdentityProvider);
    if (conn == null) return const WorkspacesState();
    void failedBeforeBaseline() {
      if (r.mounted && state.status == WorkspacesStatus.loading) state = state.copyWith(status: WorkspacesStatus.failed);
    }

    final sub = conn.client.watchWorkspaces().listen(
      (update) {
        if (r.mounted) _onFrame(update);
      },
      onError: (Object _) => failedBeforeBaseline(),
      onDone: failedBeforeBaseline,
    );
    ref.onDispose(() => unawaited(sub.cancel()));
    return const WorkspacesState(status: WorkspacesStatus.loading);
  }

  void _onFrame(WorkspaceUpdate update) {
    final full = update is WorkspaceBaseline ? update : workspaceReplaceFrame(update);
    if (full != null) {
      _rows
        ..clear()
        ..addEntries(full.workspaces.map((w) => MapEntry(w.workspaceId, w)));
      _order = [for (final w in full.workspaces) w.workspaceId];
      _emit(status: WorkspacesStatus.ready, pinned: full.pinnedSessionIds, archived: full.archivedSessionIds);
      return;
    }
    switch (update) {
      case WorkspaceUpsert(:final workspace):
        _upsert(workspace, fromStream: true);
      case WorkspaceRemoved(:final workspaceId):
        _drop(workspaceId);
      case WorkspaceOrder(:final workspaceIds):
        _order = List.of(workspaceIds);
      case WorkspacePinnedUpdate(:final pinnedSessionIds):
        return _emit(pinned: pinnedSessionIds);
      case WorkspaceArchivedUpdate(:final archivedSessionIds):
        return _emit(archived: archivedSessionIds);
      default:
        return;
    }
    _emit();
  }

  void _upsert(Workspace w, {bool fromStream = false}) {
    if (w.workspaceId.isEmpty || _removed.contains(w.workspaceId)) return;
    final old = _rows[w.workspaceId];
    if (old != null && !fromStream && _isOlder(w, old)) return;
    _rows[w.workspaceId] = w;
    // New registrations go to the front, like the Host's own order frame.
    if (!_order.contains(w.workspaceId)) _order = [w.workspaceId, ..._order];
  }

  static bool _isOlder(Workspace a, Workspace b) =>
      a.updatedAt != null && b.updatedAt != null && a.updatedAt!.isBefore(b.updatedAt!);

  void _drop(String id) {
    _removed.add(id);
    _rows.remove(id);
    _order = [
      for (final o in _order)
        if (o != id) o,
    ];
  }

  void _emit({WorkspacesStatus? status, List<String>? pinned, List<String>? archived}) {
    final ordered = [
      for (final id in _order) ?_rows[id],
      // Rows the order hasn't caught up with yet.
      for (final w in _rows.values)
        if (!_order.contains(w.workspaceId)) w,
    ];
    final next = state.copyWith(
      status: status,
      workspaces: ordered,
      pinnedSessionIds: pinned,
      archivedSessionIds: archived,
    );
    state = ref.read(readListCacheProvider).stamp(next, _identity, _requireClient);
  }

  DshClient get _requireClient => _client ?? (throw const DshTransportException('not connected'));

  /// Registers [path] (an existing absolute folder) or returns the workspace
  /// that already has it.
  Future<Workspace> add(String path) async {
    final r = ref;
    final result = await _requireClient.createWorkspace(path);
    if (!r.mounted) return result.workspace;
    _removed.remove(result.workspace.workspaceId);
    _upsert(result.workspace);
    _emit();
    return result.workspace;
  }

  Future<Workspace> rename(String workspaceId, String title) async {
    final r = ref;
    final w = await _requireClient.renameWorkspace(workspaceId, title);
    if (!r.mounted) return w;
    _upsert(w);
    _emit();
    return w;
  }

  /// Unregisters a workspace; its folder and conversations stay.
  Future<void> remove(String workspaceId) async {
    final r = ref;
    await _requireClient.deleteWorkspace(workspaceId);
    if (!r.mounted) return;
    _drop(workspaceId);
    _emit();
    await ref.read(workspacePrefsProvider.notifier).forget(workspaceId);
  }

  Future<void> pinSession(String sessionId) async {
    final r = ref;
    final pinned = await _requireClient.pinSession(sessionId);
    if (r.mounted) _emit(pinned: pinned);
  }

  Future<void> unpinSession(String sessionId) async {
    final r = ref;
    final pinned = await _requireClient.unpinSession(sessionId);
    if (r.mounted) _emit(pinned: pinned);
  }
}

final workspacesProvider = NotifierProvider<WorkspacesController, WorkspacesState>(WorkspacesController.new);

// ── This phone's view, per host ──────────────────────────────────────────────

class WorkspacePrefs {
  const WorkspacePrefs({
    this.loaded = false,
    this.selected,
    this.byProject = false,
    this.nestedProjects = false,
    this.collapsed = const {},
    this.pinned = const [],
    this.groups = const {},
    this.groupParents = const {},
    this.collapsedGroups = const {},
    this.groupOrder = const [],
    this.recent = const [],
  });

  factory WorkspacePrefs.fromJson(Object? json) {
    final map = json is Map ? json : const {};
    final groups = map['groups'];
    final parents = map['groupParents'];
    return WorkspacePrefs(
      loaded: true,
      selected: map['selected'] is String ? map['selected'] as String : null,
      byProject: map['byProject'] == true,
      nestedProjects: map['nestedProjects'] == true,
      collapsed: _strings(map['collapsed']).toSet(),
      pinned: _strings(map['pinned']),
      groups: {
        if (groups is Map)
          for (final MapEntry(:key, :value) in groups.entries)
            if (key is String && value is String && value.trim().isNotEmpty) key: value.trim(),
      },
      groupParents: {
        if (parents is Map)
          for (final MapEntry(:key, :value) in parents.entries)
            if (key is String && value is List) key: _strings(value),
      },
      collapsedGroups: _strings(map['collapsedGroups']).toSet(),
      groupOrder: _strings(map['groupOrder']),
      recent: _strings(map['recent']),
    );
  }

  static List<String> _strings(Object? v) => v is List ? v.whereType<String>().toList() : const [];

  final bool loaded;

  /// Where new chats start. In project view this does not narrow the list.
  final String? selected;
  final bool byProject;
  final bool nestedProjects;
  final Set<String> collapsed;
  String? get filterId => byProject ? null : selected;

  /// Pinned workspace ids, most recently pinned first.
  final List<String> pinned;

  /// Existing names, including slashes, are literal. Only a user-created
  /// subgroup has a parent path, stored separately from the leaf name.
  final Map<String, String> groups;
  final Map<String, List<String>> groupParents;
  final Set<String> collapsedGroups;
  final List<String> groupOrder;

  WorkspaceGroup? groupFor(String id) {
    final name = groups[id];
    return name == null ? null : WorkspaceGroup(name, parents: groupParents[id] ?? const []);
  }

  WorkspacePrefs _assignGroup(String id, WorkspaceGroup? group) {
    if (groupFor(id)?.key == group?.key) return this;
    final names = Map.of(groups)..remove(id);
    final parents = Map.of(groupParents)..remove(id);
    if (group != null) {
      names[id] = group.name;
      if (group.parents.isNotEmpty) parents[id] = group.parents;
    }
    final next = copyWith(groups: names, groupParents: parents, groupOrder: [...groupOrder]..remove(id));
    if (collapsedGroups.isEmpty) return next;
    // A group's name lives only as long as it has members or subgroups.
    final live = <String>{};
    for (final key in names.keys) {
      final path = next.groupFor(key)!.path;
      for (var i = 1; i <= path.length; i++) {
        live.add(jsonEncode(path.sublist(0, i)));
      }
    }
    return next.copyWith(collapsedGroups: collapsedGroups.intersection(live));
  }

  /// Folders picked recently, newest first.
  final List<String> recent;

  static const maxRecent = 4;

  Map<String, Object?> toJson() => {
    'selected': ?selected,
    if (byProject) 'byProject': true,
    if (nestedProjects) 'nestedProjects': true,
    if (collapsed.isNotEmpty) 'collapsed': collapsed.toList(),
    'pinned': pinned,
    'groups': groups,
    if (groupParents.isNotEmpty) 'groupParents': groupParents,
    if (collapsedGroups.isNotEmpty) 'collapsedGroups': collapsedGroups.toList(),
    if (groupOrder.isNotEmpty) 'groupOrder': groupOrder,
    'recent': recent,
  };

  WorkspacePrefs copyWith({
    String? Function()? selected,
    bool? byProject,
    bool? nestedProjects,
    Set<String>? collapsed,
    List<String>? pinned,
    Map<String, String>? groups,
    Map<String, List<String>>? groupParents,
    Set<String>? collapsedGroups,
    List<String>? groupOrder,
    List<String>? recent,
  }) => WorkspacePrefs(
    loaded: loaded,
    selected: selected == null ? this.selected : selected(),
    byProject: byProject ?? this.byProject,
    nestedProjects: nestedProjects ?? this.nestedProjects,
    collapsed: collapsed ?? this.collapsed,
    pinned: pinned ?? this.pinned,
    groups: groups ?? this.groups,
    groupParents: groupParents ?? this.groupParents,
    collapsedGroups: collapsedGroups ?? this.collapsedGroups,
    groupOrder: groupOrder ?? this.groupOrder,
    recent: recent ?? this.recent,
  );
}

/// [WorkspacePrefs] of the active host, in shared preferences.
class WorkspacePrefsController extends Notifier<WorkspacePrefs> {
  var _pending = <WorkspacePrefs Function(WorkspacePrefs)>[];
  FutureOr<String> _key = '';
  Future<void> _loading = Future.value();

  /// Preferences key of [host]'s view.
  static String keyFor(HostRef host) => 'workspaces.${host.kind.name}.${host.id}';

  @override
  WorkspacePrefs build() {
    final key = hostViewKey(ref, keyFor);
    _key = key;
    _pending = [];
    _loading = _load(key, ref.read(activeHostProvider).isLocal, _pending);
    return const WorkspacePrefs();
  }

  /// The selected workspace id once the stored view has loaded.
  Future<String?> selection() async {
    await _loading;
    return state.selected;
  }

  Future<void> _load(Future<String> key, bool local, List<WorkspacePrefs Function(WorkspacePrefs)> pending) async {
    var restored = const WorkspacePrefs(loaded: true);
    String? raw;
    try {
      final prefs = await SharedPreferences.getInstance();
      raw = prefs.getString(await key);
      if (raw != null) restored = WorkspacePrefs.fromJson(jsonDecode(raw));
      if (local && ContainerPaths.enabled) restored = _relocated(restored, await ContainerPaths.load());
    } catch (_) {
      // No preferences backend (tests) or a damaged entry: start empty.
    }

    // Replay early edits on this host's stored view even if the user has
    // since switched hosts. Only publish into the originating view.
    final next = pending.fold(restored, (view, change) => change(view));
    final current = ref.mounted && identical(pending, _pending);
    if (current) state = next;
    if (pending.isNotEmpty ||
        (current && local && ContainerPaths.enabled && raw != null && jsonEncode(next.toJson()) != raw)) {
      pending.clear();
      await _save(key, next);
    }
  }

  static WorkspacePrefs _relocated(WorkspacePrefs restored, ContainerPaths paths) {
    // Retained workspace settings win; aliases only fill missing groups.
    final sources = {
      for (final id in restored.groups.keys)
        if (paths.workspaceId(id) == id) id: id,
    };
    for (final id in restored.groups.keys) {
      sources.putIfAbsent(paths.workspaceId(id), () => id);
    }
    return restored.copyWith(
      selected: () => restored.selected == null ? null : paths.workspaceId(restored.selected!),
      collapsed: restored.collapsed.map(paths.workspaceId).toSet(),
      pinned: {for (final id in restored.pinned) paths.workspaceId(id)}.toList(),
      groups: {for (final entry in sources.entries) entry.key: restored.groups[entry.value]!},
      groupParents: {for (final entry in sources.entries) entry.key: ?restored.groupParents[entry.value]},
      groupOrder: {for (final id in restored.groupOrder) paths.workspaceId(id)}.toList(),
      recent: [for (final path in restored.recent) paths.guestPath(path)],
    );
  }

  /// Apply the newly committed marker before the local connection is published.
  Future<void> relocate(ContainerPaths paths) async {
    final key = _key;
    await _loading;
    if (!ref.mounted || _key != key || !ref.read(activeHostProvider).isLocal) return;
    final next = _relocated(state, paths);
    state = next;
    await _save(key, next);
  }

  Future<void> _update(WorkspacePrefs Function(WorkspacePrefs) change) {
    if (!state.loaded) {
      _pending.add(change);
      state = change(state);
      return _loading;
    }
    final key = _key;
    final next = change(state);
    state = next;
    return _save(key, next);
  }

  Future<void> _save(FutureOr<String> key, WorkspacePrefs next) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(await key, jsonEncode(next.toJson()));
    } catch (_) {
      // Kept in memory for this run.
    }
  }

  /// Shows [workspaceId]'s conversations in the drawer (null: all) and starts
  /// new conversations there.
  Future<void> select(String? workspaceId) =>
      _update((view) => view.copyWith(selected: () => workspaceId, byProject: false, nestedProjects: false));

  Future<void> showProjects({String? startIn, bool? nested}) {
    // Capture the originating host's parents before pending edits are replayed.
    final parents = startIn != null && ref.exists(workspacesProvider)
        ? ref.read(workspaceProjectParentsProvider)
        : const <String, String>{};
    return _update((view) {
      final tree = nested ?? view.nestedProjects;
      final collapsed = Set.of(view.collapsed);
      for (var id = startIn; id != null; id = tree ? parents[id] : null) {
        collapsed.remove(id);
      }
      return view.copyWith(byProject: true, nestedProjects: tree, selected: () => startIn, collapsed: collapsed);
    });
  }

  Future<void> toggleProject(String id) => _update((view) {
    final collapsed = Set.of(view.collapsed);
    if (!collapsed.remove(id)) collapsed.add(id);
    return view.copyWith(collapsed: collapsed);
  });

  Future<void> setPinned(String workspaceId, bool pinned) => _update(
    (view) => view.copyWith(
      pinned: [
        if (pinned) workspaceId,
        for (final id in view.pinned)
          if (id != workspaceId) id,
      ],
    ),
  );

  /// Puts [workspaceId] in [group] (trimmed); null or blank ungroups it.
  Future<void> setGroup(String workspaceId, String? group, {List<String> parents = const []}) {
    final name = group?.trim() ?? '';
    final next = name.isEmpty ? null : WorkspaceGroup(name, parents: parents);
    return _update((view) => view._assignGroup(workspaceId, next));
  }

  Future<void> toggleGroup(WorkspaceGroup group) => _update((view) {
    final closed = Set.of(view.collapsedGroups);
    if (!closed.remove(group.key)) closed.add(group.key);
    return view.copyWith(collapsedGroups: closed);
  });

  /// Reorder only these siblings. Leave hidden and other groups' ids alone.
  Future<void> orderGroup(List<String> ids) => _update((view) {
    final moved = ids.toSet();
    var next = 0;
    return view.copyWith(
      groupOrder: [
        for (final id in {...view.groupOrder, ...ids}) moved.contains(id) ? ids[next++] : id,
      ],
    );
  });

  /// Remembers a folder the user picked from.
  Future<void> remember(String folder) => _update(
    (view) => view.copyWith(
      recent: [
        folder,
        for (final p in view.recent)
          if (p != folder) p,
      ].take(WorkspacePrefs.maxRecent).toList(),
    ),
  );

  /// Drops everything about a removed workspace.
  Future<void> forget(String workspaceId) => _update(
    (view) => view
        ._assignGroup(workspaceId, null)
        .copyWith(
          selected: () => view.selected == workspaceId ? null : view.selected,
          pinned: [
            for (final id in view.pinned)
              if (id != workspaceId) id,
          ],
          collapsed: Set.of(view.collapsed)..remove(workspaceId),
        ),
  );
}

final workspacePrefsProvider = NotifierProvider<WorkspacePrefsController, WorkspacePrefs>(WorkspacePrefsController.new);

// ── Derived views ────────────────────────────────────────────────────────────

/// The workspace the drawer shows and new conversations start in; null for
/// 全部对话 (or while the selection isn't on the host's list).
final selectedWorkspaceProvider = Provider<Workspace?>((ref) {
  final selected = ref.watch(workspacePrefsProvider.select((p) => p.selected));
  if (selected == null) return null;
  return ref.watch(workspacesProvider).byId(selected);
});

/// Whether the drawer should wait before listing: a workspace is selected but
/// the host's registry hasn't arrived yet (avoids flashing every conversation).
final workspaceFilterPendingProvider = Provider<bool>((ref) {
  final prefs = ref.watch(workspacePrefsProvider);
  final status = ref.watch(workspacesProvider.select((s) => s.status));
  if (!prefs.loaded) return status != WorkspacesStatus.offline;
  return prefs.filterId != null && status == WorkspacesStatus.loading;
});

/// Only the displayed breadcrumb joins labels. Identity keeps each segment.
class WorkspaceGroup {
  const WorkspaceGroup(this.name, {this.parents = const []});

  final String name;
  final List<String> parents;
  List<String> get path => [...parents, name];
  String get key => jsonEncode(path);
  String get label => path.join(' › ');
}

class _GroupBranch {
  final children = <String, _GroupBranch>{};
  final items = <Workspace>[];
}

enum WorkspaceSectionKind { pinned, group, rest }

/// One block of the workspace list: 置顶, a group, or the rest.
class WorkspaceSection {
  const WorkspaceSection(this.kind, this.title, this.items, {this.group});

  final WorkspaceGroup? group;

  final WorkspaceSectionKind kind;

  /// Null for the untitled block when there are no pins or groups.
  final String? title;
  final List<Workspace> items;
}

/// Pinned first, then each group (in the order its first member appears),
/// then the rest. Group members start in the host's order.
List<WorkspaceSection> workspaceSections(List<Workspace> workspaces, WorkspacePrefs prefs) {
  final pinnedIds = prefs.pinned.toSet();
  final pinned = [
    for (final w in workspaces)
      if (pinnedIds.contains(w.workspaceId)) w,
  ];
  final root = _GroupBranch();
  final rest = <Workspace>[];
  for (final w in workspaces) {
    if (pinnedIds.contains(w.workspaceId)) continue;
    final group = prefs.groupFor(w.workspaceId);
    if (group == null) {
      rest.add(w);
    } else {
      var branch = root;
      for (final name in group.path) {
        branch = branch.children.putIfAbsent(name, _GroupBranch.new);
      }
      branch.items.add(w);
    }
  }
  Iterable<WorkspaceSection> sections(_GroupBranch parent, List<String> path) sync* {
    for (final MapEntry(key: name, value: branch) in parent.children.entries) {
      final group = WorkspaceGroup(name, parents: path);
      final items = inDisplayOrder(branch.items, prefs.groupOrder, (w) => w.workspaceId);
      yield WorkspaceSection(WorkspaceSectionKind.group, name, items, group: group);
      yield* sections(branch, group.path);
    }
  }

  final titled = pinned.isNotEmpty || root.children.isNotEmpty;
  return [
    if (pinned.isNotEmpty) WorkspaceSection(WorkspaceSectionKind.pinned, appL10n.commonPin, pinned),
    ...sections(root, const []),
    if (rest.isNotEmpty) WorkspaceSection(WorkspaceSectionKind.rest, titled ? appL10n.commonOther : null, rest),
  ];
}

final workspaceSectionsProvider = Provider<List<WorkspaceSection>>((ref) {
  return workspaceSections(ref.watch(workspacesProvider).workspaces, ref.watch(workspacePrefsProvider));
});

/// All projects in switcher order, including those waiting for their first chat.
final drawerProjectsProvider = Provider<List<Workspace>>((ref) {
  if (!ref.watch(workspacePrefsProvider.select((p) => p.byProject)) ||
      !ref.watch(workspacesProvider.select((s) => s.ready))) {
    return const [];
  }
  return [for (final section in ref.watch(workspaceSectionsProvider)) ...section.items];
});

final workspaceProjectParentsProvider = Provider(
  (ref) => registeredProjectParents(ref.watch(workspacesProvider.select((s) => s.workspaces))),
);

final drawerProjectParentsProvider = Provider<Map<String, String>>(
  (ref) => ref.watch(workspacePrefsProvider.select((p) => p.byProject && p.nestedProjects))
      ? ref.watch(workspaceProjectParentsProvider)
      : const {},
);

/// Include parents even if all of their own members are pinned.
final workspaceGroupsProvider = Provider<List<WorkspaceGroup>>((ref) {
  final prefs = ref.watch(workspacePrefsProvider);
  final all = workspaceSections(ref.watch(workspacesProvider).workspaces, prefs.copyWith(pinned: const []));
  return [for (final section in all) ?section.group];
});

/// Hiding descendants is a local presentation choice. Neither the project
/// list nor a search result loses its workspace because a group was closed.
final visibleWorkspaceSectionsProvider = Provider<List<WorkspaceSection>>((ref) {
  final closed = ref.watch(workspacePrefsProvider.select((p) => p.collapsedGroups));
  final sections = ref.watch(workspaceSectionsProvider);
  if (closed.isEmpty) return sections;
  final visible = <WorkspaceSection>[];
  int? hiddenBelow;
  for (final section in sections) {
    final group = section.group;
    final depth = group?.parents.length ?? 0;
    if (hiddenBelow != null && depth > hiddenBelow) continue;
    hiddenBelow = group != null && closed.contains(group.key) ? depth : null;
    visible.add(hiddenBelow == null ? section : WorkspaceSection(section.kind, section.title, const [], group: group));
  }
  return visible;
});

// ── Helpers ──────────────────────────────────────────────────────────────────

/// Title the official client shows for the first-use workspace it creates
/// (`DEFAULT_WORKSPACE_DIRECTORY`), in Chinese.
String get defaultWorkspaceTitle => appL10n.stateDefaultWorkspace;

/// A workspace's display title: the stored title, the localized default for
/// the first-use workspace, else the folder's name.
String workspaceTitle(Workspace w) {
  final title = w.title.trim();
  if (title == 'default-workspace') return defaultWorkspaceTitle;
  if (title.isNotEmpty) return title;
  final parts = w.path.replaceAll(r'\', '/').split('/').where((p) => p.isNotEmpty);
  return parts.isEmpty ? w.path : parts.last;
}

/// The workspace used last: the one whose conversation moved most recently,
/// else the one created last. The official client's `recentWorkspace`.
Workspace? recentWorkspace(List<Workspace> workspaces, Iterable<SessionSummary> sessions) {
  final updated = {for (final s in sessions) s.sessionId: s.updatedAt};
  Workspace? recent;
  DateTime? recentTime;
  for (final w in workspaces) {
    DateTime? latest;
    for (final id in w.sessionIds) {
      final at = updated[id];
      if (at != null && (latest == null || at.isAfter(latest))) latest = at;
    }
    latest ??= w.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
    if (recentTime == null || latest.isAfter(recentTime)) {
      recent = w;
      recentTime = latest;
    }
  }
  return recent;
}

/// The workspace a new conversation starts in: the drawer's selection,
/// checked against the host's list once that has arrived.
Future<String?> workspaceForNewSession(Ref ref) async {
  final selected = await ref.read(workspacePrefsProvider.notifier).selection();
  if (selected == null || !ref.mounted) return null;
  final registry = ref.read(workspacesProvider);
  return registry.ready ? registry.byId(selected)?.workspaceId : selected;
}

/// Called when a new conversation could not start in the preset it asked for
/// ([missing]; null: the Host has no default) and started in [used] instead.
typedef PresetFallback = void Function(String? missing, String used);

/// Creates a conversation in [workspaceId] when one is selected, else in
/// [cwd] (null lets the host pick), under [agentPreset] (null: the Host's
/// default). Falls back to [cwd] if the workspace was removed in the
/// meantime. A preset the Host no longer has — its default too, when the
/// plugin that declared it did not load (#3685) — would fail every new
/// conversation: it starts in the preset the Host still offers instead, and
/// [onPresetFallback] hears which.
Future<SessionCreated> createSessionInWorkspace(
  DshClient client,
  String? workspaceId, {
  String? cwd,
  String? agentPreset,
  void Function()? checkCurrent,
  PresetFallback? onPresetFallback,
}) async {
  try {
    return await _createSessionIn(client, workspaceId, cwd, agentPreset, checkCurrent);
  } on DshRemoteException catch (e) {
    if (e.code != 'agent-preset/not-found' && e.code != 'agent-preset/no-default') rethrow;
    checkCurrent?.call();
    final named = e.details['agentPreset'];
    final missing = e.code == 'agent-preset/no-default' ? null : (named is String ? named : agentPreset);
    final instead = presetInsteadOfMissing(await client.listAgentPresets());
    if (instead == null || instead.id == missing) rethrow;
    final created = await _createSessionIn(client, workspaceId, cwd, instead.id, checkCurrent);
    onPresetFallback?.call(missing, instead.id);
    return created;
  }
}

Future<SessionCreated> _createSessionIn(
  DshClient client,
  String? workspaceId,
  String? cwd,
  String? agentPreset,
  void Function()? checkCurrent,
) async {
  checkCurrent?.call();
  if (workspaceId == null) return client.createSession(cwd: cwd, agentPreset: agentPreset);
  try {
    return await client.createSession(workspaceId: workspaceId, agentPreset: agentPreset);
  } on DshRemoteException catch (e) {
    if (e.code != WorkspaceErrors.notFound) rethrow;
    checkCurrent?.call();
    return client.createSession(cwd: cwd, agentPreset: agentPreset);
  }
}

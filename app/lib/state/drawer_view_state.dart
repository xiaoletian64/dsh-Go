// How the drawer organises a host's conversations: user folders (with a
// colour or emoji mark, collapsible, reorderable), a sort order, quiet status
// filters and multi-select.
//
// The official DSH has nothing to hang folders on: `session/*` carries
// titles, `workspace/*` directory workspaces, pins and the archived set, and
// the settings document is a validated schema. So folders live on this phone,
// per host, in shared preferences — like the workspace pins and groups in
// workspaces_state.dart. A conversation is in at most one folder.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/l10n.dart';
import 'agent_backend_state.dart' show activeAgentBackendProvider;
import 'bots_state.dart';
import 'hosts_state.dart';
import 'read_list_cache.dart';
import 'read_list_identity.dart';
import 'reply_versions_state.dart';
import 'session_attention_state.dart';
import 'session_created_state.dart';
import 'session_list_snapshot.dart';
import 'sessions_state.dart';
import 'workspace_tree.dart';
import 'workspaces_state.dart';

export 'workspace_tree.dart' show normalizeWorkspacePath;

part 'drawer_workspace_filing.dart';

// ── Folders ──────────────────────────────────────────────────────────────────

/// One user folder. [tint] indexes `DshColors.identity` (0–7); [emoji]
/// replaces the folder glyph. Neither: the plain folder glyph.
class DrawerFolder {
  const DrawerFolder({
    required this.id,
    required this.name,
    this.tint,
    this.emoji,
    this.collapsed = false,
    this.sessionIds = const [],
    this.autoFile,
    this.byTitle,
  });

  static DrawerFolder? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final name = json['name'];
    if (id is! String || id.isEmpty || name is! String || name.trim().isEmpty) return null;
    final tint = json['tint'];
    final emoji = json['emoji'];
    final ids = json['sessions'];
    return DrawerFolder(
      id: id,
      name: name.trim(),
      tint: tint is int && tint >= 0 && tint < markTints ? tint : null,
      emoji: emoji is String && emoji.isNotEmpty ? emoji : null,
      collapsed: json['collapsed'] == true,
      sessionIds: ids is List ? ids.whereType<String>().toList() : const [],
      byTitle: switch (json['byTitle']) {
        {'prefix': String prefix, 'seen': List<Object?> seen} when prefix.trim().isNotEmpty => (
          prefix: prefix.trim(),
          seen: seen.whereType<String>().toSet(),
        ),
        _ => null,
      },
      autoFile: switch (json['autoFile']) {
        {'workspace': String id, 'seen': List<Object?> seen} => (id: id, seen: seen.whereType<String>().toSet()),
        _ => null,
      },
    );
  }

  /// Hues a folder can take (the identity palette).
  static const markTints = 8;

  final String id;
  final String name;
  final int? tint;
  final String? emoji;
  final bool collapsed;

  /// Members, most recently added first.
  final List<String> sessionIds;

  /// Workspace membership at link time plus every chat already considered.
  final ({String id, Set<String> seen})? autoFile;

  /// Check existing and future titles once. Moving a match out overrides the rule.
  final ({String prefix, Set<String> seen})? byTitle;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'tint': ?tint,
    'emoji': ?emoji,
    if (collapsed) 'collapsed': true,
    'sessions': sessionIds,
    if (byTitle case final rule?) 'byTitle': {'prefix': rule.prefix, 'seen': rule.seen.toList()},
    if (autoFile case final rule?) 'autoFile': {'workspace': rule.id, 'seen': rule.seen.toList()},
  };

  /// Removing a chat from a folder leaves its filing history alone. A
  /// permanent deletion should also forget the id in both rules.
  DrawerFolder _forgetDeleted(Set<String> ids) {
    final workspace = autoFile;
    final title = byTitle;
    return copyWith(
      sessionIds: [
        for (final id in sessionIds)
          if (!ids.contains(id)) id,
      ],
      autoFile: workspace == null ? null : () => (id: workspace.id, seen: workspace.seen.difference(ids)),
      byTitle: title == null ? null : () => (prefix: title.prefix, seen: title.seen.difference(ids)),
    );
  }

  DrawerFolder copyWith({
    String? name,
    int? Function()? tint,
    String? Function()? emoji,
    bool? collapsed,
    List<String>? sessionIds,
    ({String id, Set<String> seen})? Function()? autoFile,
    ({String prefix, Set<String> seen})? Function()? byTitle,
  }) => DrawerFolder(
    id: id,
    name: name ?? this.name,
    tint: tint == null ? this.tint : tint(),
    emoji: emoji == null ? this.emoji : emoji(),
    collapsed: collapsed ?? this.collapsed,
    sessionIds: sessionIds ?? this.sessionIds,
    autoFile: autoFile == null ? this.autoFile : autoFile(),
    byTitle: byTitle == null ? this.byTitle : byTitle(),
  );
}

/// The drawer's list order.
enum DrawerSort {
  /// Latest activity first (the host's `updatedAt`).
  activity,

  /// Newest conversation first (time of its first event).
  created,
}

/// The drawer's view of one host: folders in display order and the sort.
class DrawerView {
  const DrawerView({
    this.loaded = false,
    this.folders = const [],
    this.sort = DrawerSort.activity,
    this.showTimes = false,
    this.groupVersions = true,
    this.pinnedCollapsed = false,
    this.pinOrder = const [],
  });

  factory DrawerView.fromJson(Object? json) {
    final map = json is Map ? json : const {};
    final folders = map['folders'];
    final pins = map['pinOrder'];
    final seen = <String>{};
    return DrawerView(
      loaded: true,
      folders: [
        if (folders is List)
          for (final raw in folders)
            if (DrawerFolder.fromJson(raw) case final f? when seen.add(f.id)) f,
      ],
      showTimes: map['showTimes'] == true,
      groupVersions: map['groupVersions'] != false,
      pinnedCollapsed: map['pinnedCollapsed'] == true,
      pinOrder: pins is List ? pins.whereType<String>().toSet().toList() : const [],
      sort: map['sort'] == 'created' ? DrawerSort.created : DrawerSort.activity,
    );
  }

  final bool loaded;
  final List<DrawerFolder> folders;
  final DrawerSort sort;
  final bool showTimes;
  final bool groupVersions;
  final bool pinnedCollapsed;

  /// Manual order of pinned groups on this device. The host still owns membership.
  final List<String> pinOrder;

  Map<String, Object?> toJson() => {
    'folders': [for (final f in folders) f.toJson()],
    'sort': sort.name,
    if (showTimes) 'showTimes': true,
    if (!groupVersions) 'groupVersions': false,
    if (pinnedCollapsed) 'pinnedCollapsed': true,
    if (pinOrder.isNotEmpty) 'pinOrder': pinOrder,
  };

  DrawerFolder? byId(String? id) {
    if (id == null) return null;
    for (final f in folders) {
      if (f.id == id) return f;
    }
    return null;
  }

  /// Conversation id → the folder it is in.
  Map<String, String> get folderOf => {
    for (final f in folders)
      for (final id in f.sessionIds) id: f.id,
  };

  DrawerView copyWith({
    List<DrawerFolder>? folders,
    DrawerSort? sort,
    bool? showTimes,
    bool? groupVersions,
    bool? pinnedCollapsed,
    List<String>? pinOrder,
  }) => DrawerView(
    loaded: loaded,
    folders: folders ?? this.folders,
    sort: sort ?? this.sort,
    showTimes: showTimes ?? this.showTimes,
    groupVersions: groupVersions ?? this.groupVersions,
    pinnedCollapsed: pinnedCollapsed ?? this.pinnedCollapsed,
    pinOrder: pinOrder ?? this.pinOrder,
  );
}

/// [DrawerView] of the active host, in shared preferences.
class DrawerViewController extends Notifier<DrawerView> {
  FutureOr<String> _key = '';
  Future<void> _loading = Future.value();
  int _seq = 0;

  /// Preferences key of [host]'s view.
  static String keyFor(HostRef host) => 'drawer.view.${host.kind.name}.${host.id}';

  /// Longest folder name.
  static const maxName = 20;

  @override
  DrawerView build() {
    final key = hostViewKey(ref, keyFor);
    _key = key;
    _loading = _load(key);
    return const DrawerView();
  }

  /// Completes once the stored view has loaded.
  Future<void> ready() => _loading;

  Future<void> _load(Future<String> key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(await key);
      if (_key != key || state.loaded) return;
      state = raw == null ? const DrawerView(loaded: true) : DrawerView.fromJson(jsonDecode(raw));
    } catch (_) {
      // No preferences backend (tests) or a damaged entry: start empty.
      if (_key == key && !state.loaded) state = const DrawerView(loaded: true);
    }
  }

  /// Applies [change] once the stored view is in, so an early tap can't be
  /// undone by a late load.
  Future<void> _update(DrawerView Function(DrawerView view) change, {bool Function()? isCurrent}) async {
    final loading = _loading;
    await loading;
    if (!identical(loading, _loading) || (isCurrent != null && !isCurrent())) return;
    final key = _key;
    final next = change(state);
    if (identical(next, state)) return;
    state = next;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(await key, jsonEncode(next.toJson()));
    } catch (_) {
      // Kept in memory for this run.
    }
  }

  String _newId() {
    final taken = {for (final f in state.folders) f.id};
    String id;
    do {
      id = 'f${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}${(_seq++).toRadixString(36)}';
    } while (taken.contains(id));
    return id;
  }

  /// Adds a folder at the top and moves [sessionIds] into it; returns its id,
  /// or null when the originating action no longer belongs to this Host.
  Future<String?> createFolder(
    String name, {
    int? tint,
    String? emoji,
    Iterable<String> sessionIds = const [],
    bool Function()? isCurrent,
  }) async {
    String? id;
    await _update((view) {
      final created = _newId();
      id = created;
      final members = sessionIds.toSet();
      return view.copyWith(
        folders: [
          DrawerFolder(id: created, name: _clean(name), tint: tint, emoji: emoji, sessionIds: members.toList()),
          for (final f in view.folders) _without(f, members),
        ],
      );
    }, isCurrent: isCurrent);
    return id;
  }

  /// Renames or re-marks a folder. Pass `() => null` to clear a mark.
  Future<void> updateFolder(String id, {String? name, int? Function()? tint, String? Function()? emoji}) => _update(
    (view) => view.copyWith(
      folders: [
        for (final f in view.folders)
          if (f.id == id) f.copyWith(name: name == null ? null : _clean(name), tint: tint, emoji: emoji) else f,
      ],
    ),
  );

  /// Removes a folder (its conversations stay); returns it and where it was,
  /// for [restoreFolder].
  Future<(DrawerFolder, int)?> deleteFolder(String id, {bool Function()? isCurrent}) async {
    (DrawerFolder, int)? removed;
    await _update((view) {
      final index = view.folders.indexWhere((f) => f.id == id);
      if (index < 0) return view;
      removed = (view.folders[index], index);
      return view.copyWith(folders: [...view.folders]..removeAt(index));
    }, isCurrent: isCurrent);
    return removed;
  }

  /// Puts a deleted folder back. Conversations filed elsewhere since stay
  /// where they are now.
  Future<void> restoreFolder(DrawerFolder folder, int index, {bool Function()? isCurrent}) => _update((view) {
    if (view.byId(folder.id) != null) return view;
    final taken = view.folderOf;
    final reassigned = folder.autoFile != null && view.folders.any((f) => f.autoFile?.id == folder.autoFile?.id);
    final prefixTaken = folder.byTitle != null && view.folders.any((f) => f.byTitle?.prefix == folder.byTitle?.prefix);
    final restored = folder.copyWith(
      byTitle: prefixTaken ? () => null : null,
      autoFile: reassigned ? () => null : null,
      sessionIds: [
        for (final id in folder.sessionIds)
          if (!taken.containsKey(id)) id,
      ],
    );
    final folders = [...view.folders]..insert(index.clamp(0, view.folders.length), restored);
    return view.copyWith(folders: folders);
  }, isCurrent: isCurrent);

  Future<void> toggleCollapsed(String id) => setCollapsed(id, null);

  Future<void> setCollapsed(String id, bool? collapsed) => _update(
    (view) => view.copyWith(
      folders: [
        for (final f in view.folders)
          if (f.id == id) f.copyWith(collapsed: collapsed ?? !f.collapsed) else f,
      ],
    ),
  );

  /// Moves [ids] into [folderId] (null: out of any folder). Returns where
  /// each one was before, for [restoreAssignments].
  Future<Map<String, String?>> moveSessions(
    Iterable<String> ids,
    String? folderId, {
    bool Function()? isCurrent,
  }) async {
    Map<String, String?> previous = const {};
    await _update((view) {
      if (folderId != null && view.byId(folderId) == null) return view;
      final moving = ids.toSet();
      final before = view.folderOf;
      previous = {for (final id in moving) id: before[id]};
      return view.copyWith(
        folders: [
          for (final f in view.folders)
            if (f.id == folderId)
              f.copyWith(
                sessionIds: [
                  ...moving,
                  for (final id in f.sessionIds)
                    if (!moving.contains(id)) id,
                ],
              )
            else
              _without(f, moving),
        ],
      );
    }, isCurrent: isCurrent);
    return previous;
  }

  /// Puts conversations back where [moveSessions] found them.
  Future<void> restoreAssignments(Map<String, String?> previous, {bool Function()? isCurrent}) => _update((view) {
    final set = previous.keys.toSet();
    return view.copyWith(
      folders: [
        for (final f in view.folders)
          f.copyWith(
            sessionIds: [
              for (final MapEntry(:key, :value) in previous.entries)
                if (value == f.id && !f.sessionIds.contains(key)) key,
              for (final id in f.sessionIds)
                if (!set.contains(id) || previous[id] == f.id) id,
            ],
          ),
      ],
    );
  }, isCurrent: isCurrent);

  /// Moves the folder at [oldIndex] to [newIndex] (its index once moved).
  Future<void> reorderFolders(int oldIndex, int newIndex) => _update((view) {
    if (oldIndex < 0 || oldIndex >= view.folders.length) return view;
    final folders = [...view.folders];
    final moved = folders.removeAt(oldIndex);
    folders.insert(newIndex.clamp(0, folders.length), moved);
    return view.copyWith(folders: folders);
  });

  /// Freeze the displayed section on the first move. Pins from another
  /// project, a hidden workspace or a temporary unpin keep their places.
  Future<void> swapPins(List<String> section, int index, int other) => _update((view) {
    final order = {...view.pinOrder, ...section}.toList();
    final first = order.indexOf(section[index]);
    final second = order.indexOf(section[other]);
    order[first] = section[other];
    order[second] = section[index];
    return view.copyWith(pinOrder: order);
  });

  Future<void> togglePinnedCollapsed() => _update((view) => view.copyWith(pinnedCollapsed: !view.pinnedCollapsed));

  Future<void> setSort(DrawerSort sort) => _update((view) => view.copyWith(sort: sort));

  Future<void> setGroupVersions(bool value) => _update((view) => view.copyWith(groupVersions: value));

  Future<void> setShowTimes(bool value) => _update((view) => view.copyWith(showTimes: value));

  /// Drops only confirmed deleted members, including the last session in a
  /// folder; unlike a guessed empty inventory this is authoritative.
  Future<void> forgetSessions(Set<String> ids, {required bool Function() isCurrent}) => _update(
    (view) => view.copyWith(
      folders: [for (final folder in view.folders) folder._forgetDeleted(ids)],
      pinOrder: view.pinOrder.where((id) => !ids.contains(id)).toList(),
    ),
    isCurrent: isCurrent,
  );

  /// Drops members the host no longer has ([known]: every stored
  /// conversation, archived ones included, so an unarchive finds its folder).
  Future<void> forgetMissing(Set<String> known) => _update((view) {
    final stale = view.folders.any((f) => f.sessionIds.any((id) => !known.contains(id)));
    if (!stale && view.pinOrder.every(known.contains)) return view;
    return view.copyWith(
      pinOrder: view.pinOrder.where(known.contains).toList(),
      folders: [for (final f in view.folders) f.copyWith(sessionIds: f.sessionIds.where(known.contains).toList())],
    );
  });

  static String _clean(String name) {
    final trimmed = name.trim();
    return trimmed.characters.take(maxName).toString();
  }

  static DrawerFolder _without(DrawerFolder f, Set<String> ids) => f.sessionIds.any(ids.contains)
      ? f.copyWith(
          sessionIds: [
            for (final id in f.sessionIds)
              if (!ids.contains(id)) id,
          ],
        )
      : f;
}

final drawerViewProvider = NotifierProvider<DrawerViewController, DrawerView>(DrawerViewController.new);

// ── Filter and selection (this run only) ─────────────────────────────────────

/// The status capsules above the list.
enum DrawerFilter {
  all,
  running,
  pending,
  unread,
  completed,
  untitled;

  String get label => switch (this) {
    all => appL10n.stateDrawerAll,
    running => appL10n.commonRunning,
    pending => appL10n.stateCordisPending,
    unread => appL10n.stateDrawerUnread,
    completed => appL10n.commonCompleted,
    untitled => appL10n.commonUntitledChat,
  };
}

/// A title can be missing after a one-shot run or in a regular chat. The
/// host does not distinguish these, so keep both in All until the user acts.
bool isUntitledChat(SessionSummary s) => !s.blank && (s.title?.trim().isEmpty ?? true);

class DrawerFilterController extends Notifier<DrawerFilter> {
  @override
  DrawerFilter build() {
    // Another host: back to everything.
    ref.watch(activeHostProvider);
    return DrawerFilter.all;
  }

  void set(DrawerFilter filter) => state = filter;
}

final drawerFilterProvider = NotifierProvider<DrawerFilterController, DrawerFilter>(DrawerFilterController.new);

/// Multi-select: null when off, else the chosen conversation ids.
class DrawerSelectionController extends Notifier<Set<String>?> {
  @override
  Set<String>? build() {
    ref.watch(activeHostProvider);
    _release = null;
    return null;
  }

  bool get active => state != null;

  void Function()? _release;

  /// IDs can be reused on another client or account. Only listen while
  /// selecting, so opening an external-agent drawer does not start DSH.
  void start([String? first]) {
    if (!active) {
      if (ref.read(activeAgentBackendProvider) != null) return;
      DshClient? client;
      ReadListIdentity? identity;
      // The drawer stays open across engine changes on the same Host. Its
      // selection and bulk actions belong only to the native DSH list.
      final engines = ref.listen(activeAgentBackendProvider, (_, backend) {
        if (backend != null) end();
      });
      final clients = ref.listen(readListLiveConnectionProvider, (_, next) {
        if (next == null) return;
        client ??= next.client;
        if (!identical(client, next.client)) end();
      }, fireImmediately: true);
      final inventories = ref.listen(readListIdentityProvider, (_, next) {
        // Losing proof during a reconnect does not change the last known owner.
        identity ??= next;
        if (next != null && identity != next) end();
      }, fireImmediately: true);
      _release = () {
        engines.close();
        clients.close();
        inventories.close();
      };
    }
    state = {?first};
  }

  void toggle(String id) {
    final current = state;
    if (current == null) return;
    state = current.contains(id) ? ({...current}..remove(id)) : {...current, id};
  }

  void deselect(Iterable<SessionSummary> rows) {
    final selected = state;
    if (selected != null) state = {...selected}..removeAll(rows.map((s) => s.sessionId));
  }

  /// Chooses exactly [ids] (全选 / 取消全选).
  void setAll(Iterable<String> ids) {
    if (state != null) state = ids.toSet();
  }

  void end() {
    _release?.call();
    _release = null;
    state = null;
  }
}

final drawerSelectionProvider = NotifierProvider<DrawerSelectionController, Set<String>?>(
  DrawerSelectionController.new,
);

// ── What the list shows ──────────────────────────────────────────────────────

enum SessionDay { today, yesterday, thisWeek, earlier }

/// Calendar grouping in local time; weeks start on Monday.
SessionDay sessionDayOf(DateTime at, DateTime now) {
  final local = at.toLocal();
  // Compare calendar dates on a fixed-length day axis, including across DST.
  final today = DateTime.utc(now.year, now.month, now.day);
  final day = DateTime.utc(local.year, local.month, local.day);
  final diff = today.difference(day).inDays;
  if (diff <= 0) return SessionDay.today;
  if (diff == 1) return SessionDay.yesterday;
  final monday = today.subtract(Duration(days: today.weekday - DateTime.monday));
  if (!day.isBefore(monday)) return SessionDay.thisWeek;
  return SessionDay.earlier;
}

Map<SessionDay, String> get sessionDayLabels => {
  SessionDay.today: appL10n.stateDrawerToday,
  SessionDay.yesterday: appL10n.commonYesterday,
  SessionDay.thisWeek: appL10n.stateDrawerThisWeek,
  SessionDay.earlier: appL10n.stateDrawerEarlier,
};

/// The drawer's conversations of the active host after the workspace scope,
/// with DS Bot's own conversations split out (they fold into one row).
class DrawerScope {
  const DrawerScope({
    required this.sessions,
    required this.bots,
    required this.scoped,
    this.readOnly = false,
    this.status = ReadListStatus.current,
    this.workspaceLabel,
    this.snapshotAt,
  });

  /// All conversations in scope before status filtering and version folding,
  /// newest activity first.
  final List<SessionSummary> sessions;

  /// DS Bot's conversations in scope.
  final List<SessionSummary> bots;

  /// A workspace is selected (folders without members in it are hidden).
  final bool scoped;
  final bool readOnly;
  final ReadListStatus status;
  final DateTime? snapshotAt;

  /// Display text only, never a workspace path or an edit/create target.
  final String? workspaceLabel;
}

/// Matches two absolute directory paths for workspace membership, normalizing
/// trailing separators and Windows drive/UNC slash & case conventions.
bool sameWorkspacePath(String a, String b) {
  final left = normalizeWorkspacePath(a);
  final right = normalizeWorkspacePath(b);
  return left != null && left == right;
}

/// True when `session/list` returned a cold row with no projections at all —
/// the signature of a session written by another DSH process (such as DSH
/// Desktop) after this `dsh web` loaded its startup caches.
bool isExternalColdSession(SessionSummary s) =>
    !s.agentAvailable && s.projectionsKind == null && s.projections.asOfSeq < 0 && s.raw['projections'] == null;

/// Remembers externally-created cold session ids per connection so opening one
/// in DSH Go (which activates `sequenced` projections without mutating the
/// stale `workspace/follow` snapshot) does not make it vanish from its workspace.
final _externalUnindexedProvider = Provider<Set<String>>((ref) {
  ref.watch(readListIdentityProvider);
  ref.watch(readListLiveConnectionProvider);
  return <String>{};
});

// Only combine the two lists once they belong to the same live host.
({List<SessionSummary> rows, WorkspacesState registry})? _workspaceChats(Ref ref) {
  final sessions = ref.watch(sessionsProvider);
  final rows = sessions.asData?.value;
  final registry = ref.watch(workspacesProvider);
  if (rows == null || sessions.isLoading || !registry.ready) return null;
  final cache = ref.watch(readListCacheProvider);
  final identity = ref.watch(readListIdentityProvider);
  final client = ref.watch(readListLiveConnectionProvider)?.client;
  if (!cache.current(rows, identity, client) || !cache.current(registry, identity, client)) return null;
  return (rows: rows, registry: registry);
}

/// Workspaces own sessions by ID. Even a chat with a matching cwd may have
/// been created outside the workspace registry (e.g. from another client).
final ungroupedChatsProvider = Provider.autoDispose<List<SessionSummary>>((ref) {
  final chats = _workspaceChats(ref);
  if (chats == null) return const [];
  final (:rows, :registry) = chats;
  final assigned = {
    for (final w in registry.workspaces) ...w.sessionIds,
    ...registry.archivedSessionIds,
    ...ref.watch(dsBotOwnedSessionsProvider),
  };
  final blank = ref.read(sessionsProvider.notifier).blankSessions;
  return [
    for (final row in rows.followedBy(blank))
      if (!assigned.contains(row.sessionId)) row,
  ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
});

/// Null until the list (and a selected workspace's members) have arrived.
final drawerScopeProvider = Provider<DrawerScope?>((ref) {
  final sessions = ref.watch(sessionsProvider);
  final all = sessions.value;
  final identity = ref.watch(readListIdentityProvider);
  final connection = ref.watch(readListLiveConnectionProvider);
  final cache = ref.watch(readListCacheProvider);
  ref.watch(readListCacheChangesProvider);
  // Starts the cold-start restore; its cache write notifies this provider.
  ref.watch(sessionListSnapshotRestoreProvider);
  final prefs = ref.watch(workspacePrefsProvider);
  final registry = ref.watch(workspacesProvider);
  final registryCurrent = cache.current(registry, identity, connection?.client);
  final workspace = registry.byId(prefs.filterId);
  final key = prefs.loaded
      ? readListKey(identity, ReadListKind.sessions, prefs.filterId == null ? 'all' : 'workspace:${prefs.filterId}')
      : null;
  final validSource = all != null && cache.current(all, identity, connection?.client);
  final activity = cache.refresh(ReadListKind.sessions, identity, all);
  final readOnly = sessions.isLoading || sessions.hasError || activity?.pending == true || activity?.failed == true;
  final status = sessions.hasError || activity?.failed == true
      ? ReadListStatus.failed
      : connection == null
      ? ReadListStatus.offline
      : ReadListStatus.updating;
  final pending = ref.watch(workspaceFilterPendingProvider);
  final workspaceKnown = prefs.filterId == null || registryCurrent && registry.ready && workspace != null;
  if (!validSource || pending || !workspaceKnown || cache.origin(all) != null && !prefs.loaded) {
    final cached = cache.get<CachedSessions>(key);
    if (cached == null) return null;
    // Once a registry is known, deletion or a changed path/membership version
    // invalidates the old projection. Offline, only the exact last confirmed
    // selected workspace may be shown; never fall back to all sessions.
    if (prefs.filterId != null &&
        registryCurrent &&
        registry.ready &&
        (workspace == null || readWorkspaceVersion(workspace) != cached.workspaceVersion)) {
      return null;
    }
    return DrawerScope(
      sessions: cached.sessions,
      bots: cached.bots,
      scoped: cached.scoped,
      readOnly: true,
      status: status,
      workspaceLabel: cached.workspaceLabel,
      snapshotAt: cache.snapshotAt(key),
    );
  }
  // A workspace is selected but its members haven't arrived: wait rather
  // than flash every conversation.
  final externalUnindexed = ref.watch(_externalUnindexedProvider);
  for (final s in all) {
    if (isExternalColdSession(s)) externalUnindexed.add(s.sessionId);
  }
  final members = workspace?.sessionIds.toSet();
  final claimed = workspace == null ? const <String>{} : {for (final w in registry.workspaces) ...w.sessionIds};
  final archived = registryCurrent && registry.ready ? registry.archivedSessionIds.toSet() : const <String>{};
  final inScope = [
    for (final s in all)
      if (!archived.contains(s.sessionId) &&
          (members == null ||
              members.contains(s.sessionId) ||
              (!claimed.contains(s.sessionId) &&
                  externalUnindexed.contains(s.sessionId) &&
                  s.cwd != null &&
                  sameWorkspacePath(s.cwd!, workspace!.path))))
        s,
  ];
  final botOwned = ref.watch(dsBotOwnedSessionsProvider);
  final result = DrawerScope(
    sessions: [
      for (final s in inScope)
        if (!botOwned.contains(s.sessionId)) s,
    ],
    bots: [
      for (final s in inScope)
        if (botOwned.contains(s.sessionId)) s,
    ],
    scoped: workspace != null,
    readOnly: readOnly,
    status: readOnly ? status : ReadListStatus.current,
    snapshotAt: readOnly ? cache.origin(all)?.at : null,
    workspaceLabel: workspace == null
        ? null
        : workspace.title.trim().isNotEmpty
        ? workspace.title.trim()
        : workspaceTitle(workspace),
  );
  // A workspace baseline also supplies the archived set. Do not cache a
  // partial pre-baseline session list or an unconfirmed membership.
  if (!result.readOnly && registry.ready && registryCurrent) {
    final version = workspace == null ? null : readWorkspaceVersion(workspace);
    if (workspace != null && version == null ||
        result.sessions.length + result.bots.length > ReadListData.maxRows ||
        (result.workspaceLabel?.length ?? 0) > 512) {
      cache.invalidate(key);
      return result;
    }
    var units = 0;
    for (final row in result.sessions.followedBy(result.bots)) {
      units += row.sessionId.length;
      if (row.sessionId.length > 256 || units > ReadListData.maxIdentityUnits) {
        cache.invalidate(key);
        return result;
      }
    }
    CachedSessions? snapshotData;
    final stored = cache.put(
      key,
      all,
      () => snapshotData = CachedSessions(
        sessions: result.sessions,
        bots: result.bots,
        workspaceVersion: version,
        scoped: result.scoped,
        workspaceLabel: result.workspaceLabel,
      ),
      // The registry can deliver an archive frame before SessionsController's
      // independent subscription. Include the actual visible membership, not
      // only the original list revision or selected workspace version.
      projection: ReadListIdentity.of([
        version,
        result.workspaceLabel,
        [for (final row in result.sessions) row.sessionId],
        [for (final row in result.bots) row.sessionId],
      ]).digest,
    );
    if (stored && snapshotData != null && identity != null) {
      unawaited(
        ref.read(sessionListSnapshotStoreProvider).save(
          SessionListSnapshot(
            hostKey: sessionListHostKey(ref.read(activeHostProvider)),
            identity: identity.digest,
            workspaceKey: sessionListWorkspaceKey(prefs.selected),
            at: cache.origin(all)?.at ?? DateTime.now(),
            data: snapshotData!,
          ),
        ),
      );
    }
  }
  return result;
});

/// Grouping only affects how the current host's rows are listed and managed.
/// Keep the message arrows and stored version relationships independent.
final drawerReplyVersionsProvider = Provider<ReplyVersionsState?>((ref) {
  if (!ref.watch(drawerViewProvider.select((view) => view.groupVersions))) return null;
  final versions = ref.watch(replyVersionsProvider).value;
  return versions?.host == ref.watch(activeHostProvider) ? versions : null;
});

/// Existing pin and folder assignments, grouped without rewriting stored ids.
/// Opening, selecting and deleting a row still use its real representative.
class DrawerOrganization {
  DrawerOrganization(DrawerView view, List<String> pinnedIds, this._versions) : _folderOf = view.folderOf {
    for (final id in pinnedIds) {
      (_pinned[groupId(id)] ??= []).add(id);
    }
    for (final id in _folderOf.keys) {
      (_filed[groupId(id)] ??= []).add(id);
    }
  }

  final ReplyVersionsState? _versions;
  final Map<String, String> _folderOf;
  final _pinned = <String, List<String>>{};
  final _filed = <String, List<String>>{};

  String groupId(String id) => _versions?.drawerGroupId(id) ?? id;
  bool isPinned(String id) => _pinned.containsKey(groupId(id));

  String? folderIdFor(String id) {
    final group = groupId(id);
    // Prefer the original's assignment if older branches disagree.
    return _folderOf[group] ?? _folderOf[_filed[group]?.first];
  }

  // Manage existing assignments under their real ids; a new assignment uses
  // the displayed branch. Resolve duplicate assignments together on removal.
  Iterable<String> pinTargets(String id) => _pinned[groupId(id)] ?? [id];
  Iterable<String> folderTargets(String id) => _filed[groupId(id)] ?? [id];
}

final drawerOrganizationProvider = Provider<DrawerOrganization>(
  (ref) => DrawerOrganization(
    ref.watch(drawerViewProvider),
    ref.watch(workspacesProvider.select((s) => s.pinnedSessionIds)),
    ref.watch(drawerReplyVersionsProvider),
  ),
);

/// Host membership wins over cwd. External agents have their own id space
/// and only provide the directory. Unmatched chats follow the last project.
Map<Workspace?, List<T>> projectRows<T>(
  List<Workspace> projects,
  List<T> rows, {
  required String? Function(T) cwd,
  String Function(T)? sessionId,
  List<Workspace>? registryOrder,
}) {
  final groups = <Workspace?, List<T>>{for (final w in projects) w: []};
  // A shared chat is shown once, under the first project in Host order.
  // Local pins and groups only change the order of the headers.
  final byId = {
    if (sessionId != null)
      for (final w in (registryOrder ?? projects).reversed)
        for (final id in w.sessionIds) id: w,
  };
  final byPath = {for (final w in projects) ?normalizeWorkspacePath(w.path): w};
  for (final row in rows) {
    final project = byId[sessionId?.call(row)] ?? byPath[normalizeWorkspacePath(cwd(row) ?? '')];
    (groups[project] ??= []).add(row);
  }
  return groups;
}

/// One block of the drawer list.
sealed class DrawerBlock {
  const DrawerBlock(this.items);

  final List<SessionSummary> items;
}

/// Pinned conversations that are in no folder.
final class PinnedBlock extends DrawerBlock {
  const PinnedBlock(super.items, {this.collapsed = false});

  final bool collapsed;
}

/// A folder and its members in scope (pinned members first).
final class FolderBlock extends DrawerBlock {
  const FolderBlock(this.folder, super.items, {this.pinnedIds = const {}});

  final DrawerFolder folder;
  final Set<String> pinnedIds;
}

final class ProjectBlock extends DrawerBlock {
  const ProjectBlock(this.workspace, super.items, {required this.collapsed, required this.pinnedIds, this.depth = 0});

  final Workspace? workspace;
  final int depth;
  final bool collapsed;
  final Set<String> pinnedIds;
}

/// The rest, by day of the sort key.
final class DayBlock extends DrawerBlock {
  const DayBlock(this.day, super.items);

  final SessionDay day;
}

/// A status filter's matches, flat (no folders or days).
final class FilteredBlock extends DrawerBlock {
  const FilteredBlock(this.filter, super.items);

  final DrawerFilter filter;
}

/// Unread belongs to the version shown in the workspace. A different
/// version may still need attention, so active and pending filters continue
/// to choose a representative from their own matches.
Iterable<SessionSummary> drawerRowsForFilter(
  List<SessionSummary> sessions,
  DrawerFilter filter, {
  ReplyVersionsState? versions,
  Map<String, PendingKind> pending = const {},
  Set<String> unread = const {},
}) {
  bool matches(SessionSummary s) => switch (filter) {
    DrawerFilter.running => s.running,
    DrawerFilter.pending => pending.containsKey(s.sessionId),
    DrawerFilter.unread => unread.contains(s.sessionId),
    DrawerFilter.completed => !s.running && !s.blank && !pending.containsKey(s.sessionId),
    DrawerFilter.untitled => isUntitledChat(s),
    DrawerFilter.all => true,
  };
  if (filter == DrawerFilter.unread) {
    if (unread.isEmpty) return const [];
    return (versions?.collapse(sessions) ?? sessions).where(matches);
  }
  final eligible = filter == DrawerFilter.all ? sessions : sessions.where(matches).toList();
  return versions?.collapse(eligible) ?? eligible;
}

/// The drawer list as blocks. Every conversation shows once: in its folder
/// if it has one, else under 置顶 if pinned, else under its day.
List<DrawerBlock> drawerBlocks({
  required List<SessionSummary> sessions,
  required List<String> pinnedIds,
  required DrawerView view,
  required DrawerFilter filter,
  required Map<String, PendingKind> pending,
  required Set<String> unread,
  required Map<String, DateTime> createdAt,
  required DateTime now,
  bool scoped = false,
  List<Workspace> projects = const [],
  List<Workspace>? registryOrder,
  Set<String> collapsedProjects = const {},
  Map<String, String> projectParents = const {},
  Set<String> externalUnindexed = const {},
  ReplyVersionsState? versions,
}) {
  DateTime keyOf(SessionSummary s) =>
      view.sort == DrawerSort.created ? (createdAt[s.sessionId] ?? s.updatedAt) : s.updatedAt;
  final rows = drawerRowsForFilter(sessions, filter, versions: versions, pending: pending, unread: unread);
  final sorted = [...rows]
    ..sort((a, b) {
      final byKey = keyOf(b).compareTo(keyOf(a));
      return byKey != 0 ? byKey : a.sessionId.compareTo(b.sessionId);
    });
  if (filter != DrawerFilter.all) {
    return [FilteredBlock(filter, sorted)];
  }
  final organization = DrawerOrganization(view, pinnedIds, versions);
  // Apply manual order before partitioning into projects or folders. Unpinned
  // chats and newly pinned chats keep the selected activity/creation sort.
  final manual = <String, SessionSummary?>{
    for (final id in view.pinOrder)
      if (organization.isPinned(id)) organization.groupId(id): null,
  };
  if (manual.isNotEmpty) {
    sorted.removeWhere((session) {
      final id = organization.groupId(session.sessionId);
      if (!manual.containsKey(id)) return false;
      manual[id] = session;
      return true;
    });
    sorted.insertAll(0, manual.values.whereType<SessionSummary>());
  }
  final blocks = <DrawerBlock>[];
  if (projects.isNotEmpty) {
    // Match the single-workspace filter. Registering an existing directory
    // must not pull previously unattached chats into the project (#52).
    final groups = projectRows(
      projects,
      sorted,
      cwd: (s) => externalUnindexed.contains(s.sessionId) ? s.cwd : null,
      sessionId: (s) => s.sessionId,
      registryOrder: registryOrder,
    );
    for (final (project, rows, depth) in visibleProjectRows(groups, projectParents, collapsedProjects)) {
      final pinned = {
        for (final s in rows)
          if (organization.isPinned(s.sessionId)) s.sessionId,
      };
      blocks.add(
        ProjectBlock(
          project,
          [
            for (final s in rows)
              if (pinned.contains(s.sessionId)) s,
            for (final s in rows)
              if (!pinned.contains(s.sessionId)) s,
          ],
          depth: depth,
          collapsed: collapsedProjects.contains(project?.workspaceId),
          pinnedIds: pinned,
        ),
      );
    }
    return blocks;
  }
  final pinned = [
    for (final s in sorted)
      if (organization.isPinned(s.sessionId) && organization.folderIdFor(s.sessionId) == null) s,
  ];
  if (pinned.isNotEmpty) blocks.add(PinnedBlock(pinned, collapsed: view.pinnedCollapsed));
  final membersByFolder = <String, List<SessionSummary>>{};
  for (final s in sorted) {
    final folderId = organization.folderIdFor(s.sessionId);
    if (folderId != null) membersByFolder.putIfAbsent(folderId, () => []).add(s);
  }
  for (final folder in view.folders) {
    final members = membersByFolder[folder.id] ?? const <SessionSummary>[];
    if (members.isEmpty && scoped) continue;
    final pinned = {
      for (final s in members)
        if (organization.isPinned(s.sessionId)) s.sessionId,
    };
    blocks.add(
      FolderBlock(folder, [
        for (final s in members)
          if (pinned.contains(s.sessionId)) s,
        for (final s in members)
          if (!pinned.contains(s.sessionId)) s,
      ], pinnedIds: pinned),
    );
  }
  final days = <SessionDay, List<SessionSummary>>{};
  for (final s in sorted) {
    if (organization.folderIdFor(s.sessionId) != null || organization.isPinned(s.sessionId)) continue;
    days.putIfAbsent(sessionDayOf(keyOf(s), now), () => []).add(s);
  }
  for (final day in SessionDay.values) {
    if (days[day] case final items?) blocks.add(DayBlock(day, items));
  }
  return blocks;
}

/// 全选 skips rows hidden in collapsed sections.
List<String> drawerSelectableIds(List<DrawerBlock> blocks) => [
  for (final block in blocks)
    if ((block is! FolderBlock || !block.folder.collapsed) &&
        (block is! PinnedBlock || !block.collapsed) &&
        (block is! ProjectBlock || !block.collapsed))
      for (final s in block.items) s.sessionId,
];

/// Clock for day grouping (tests override it).
final drawerClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// [drawerBlocks] over the live providers; null while the list loads.
final drawerBlocksProvider = Provider.autoDispose.family<List<DrawerBlock>?, DateTime?>((ref, now) {
  final scope = ref.watch(drawerScopeProvider);
  if (scope == null) return null;
  final view = ref.watch(drawerViewProvider);
  final registry = ref.watch(workspacesProvider);
  return drawerBlocks(
    sessions: scope.sessions,
    pinnedIds: registry.pinnedSessionIds,
    view: view,
    filter: ref.watch(drawerFilterProvider),
    pending: scope.readOnly ? const {} : ref.watch(pendingInteractionsProvider),
    unread: scope.readOnly ? const {} : ref.watch(unreadSessionIdsProvider),
    createdAt: view.sort == DrawerSort.created ? ref.watch(sessionCreatedProvider) : const {},
    now: now ?? ref.watch(drawerClockProvider)(),
    scoped: scope.scoped,
    projects: ref.watch(drawerProjectsProvider),
    projectParents: ref.watch(drawerProjectParentsProvider),
    registryOrder: registry.workspaces,
    collapsedProjects: ref.watch(workspacePrefsProvider.select((p) => p.collapsed)),
    externalUnindexed: ref.watch(_externalUnindexedProvider),
    versions: ref.watch(drawerReplyVersionsProvider),
  );
});

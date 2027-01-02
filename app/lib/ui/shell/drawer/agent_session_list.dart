import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../desktop/platform.dart';
import '../../../desktop/ui/desktop_bits.dart' show desktopHoverFill;
import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../performance/refresh_rate.dart';
import '../../../state/agent_backend_state.dart';
import '../../../state/drawer_view_state.dart' show normalizeWorkspacePath, projectRows, sameWorkspacePath;
import '../../../state/hosts_state.dart';
import '../../../state/session_search.dart' show folderLabel;
import '../../../state/workspace_tree.dart' show visibleProjectRows;
import '../../../state/workspaces_state.dart';
import '../../chat/widgets/clip_words.dart';
import '../../common/app_sheet.dart';
import '../../common/confirm_dialog.dart';
import '../../common/empty_view.dart';
import '../../common/expand_reveal.dart';
import '../../common/pressable.dart';
import '../../common/row_marks.dart' show RowExpandArrow;
import '../../common/status_dot.dart';
import '../../features/feature_format.dart' show formatWhen;
import '../../session/agent_session_rename.dart';
import '../../settings/settings_widgets.dart' show SettingsTile, settingsTitleStyle;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../sessions_drawer.dart' show sessionSelectionColor;
import 'drawer_actions.dart' show copySessionId;
import 'folder_header.dart';
import 'session_tile.dart';

/// An external agent's saved sessions on the active Host, as last read.
@immutable
class AgentSessionsState {
  const AgentSessionsState({
    this.sessions = const [],
    this.loaded = false,
    this.refreshing = false,
    this.failed = false,
  });

  /// Newest first.
  final List<AgentSessionSummary> sessions;

  /// A list is in hand: the Host's, or the one kept from last time.
  final bool loaded;

  /// The Host is being asked.
  final bool refreshing;

  /// The last ask failed (what was in hand stays).
  final bool failed;
}

/// The saved sessions of the chat's agent on the active Host, in one folder
/// (the family's argument; null: every folder).
///
/// What was last read is there at once (kept in memory, and across launches
/// in the preferences). The Host is only asked when whoever shows the list
/// says so: as the drawer opens ([refreshIfStale]), a second after a turn
/// ends in front of it ([refreshSoon]) and on a pull ([refresh]). Never by
/// itself: for an ACP agent, reading its sessions starts it on the Host.
class AgentSessionsController extends Notifier<AgentSessionsState> {
  AgentSessionsController(this.cwd);

  final String? cwd;

  static const _prefix = 'agent_sessions_v1';
  static String _catalog(HostRef host, String backend) => '$_prefix.${host.kind.name}.${host.id}.$backend';

  /// A new branch can appear in the all-folders history and in a workspace.
  static void markCatalogStale(HostRef host, String backend) {
    final prefix = '${_catalog(host, backend)}${host.kind == HostKind.ssh ? '@' : '\n'}';
    _askedAt.removeWhere((id, _) => id.startsWith(prefix));
  }

  /// Rows kept of one list, and folders' lists kept of one agent.
  static const _keptRows = 100;
  static const _keptLists = 6;

  /// By [_id]: the lists as last read, and when the Host was last asked for
  /// each (absent: it has changed since, see [markStale]).
  static final _memory = <String, List<AgentSessionSummary>>{};
  static final _askedAt = <String, DateTime>{};

  /// How long a list is fresh enough for the drawer opening again.
  static const _fresh = Duration(seconds: 10);

  /// The list this build is of (null: there is none to read), and where it
  /// is kept.
  String? _id;
  String _prefName = '';
  DshClient? _client;
  String _backend = '';
  Future<void>? _asking;
  Timer? _soon;

  @override
  AgentSessionsState build() {
    final (:host, :backend, :client, :sshTarget) = ref.watch(agentHistoryScopeProvider);
    ref.onDispose(() => _soon?.cancel());
    _asking = null;
    _client = client;
    _backend = backend ?? '';
    if (client == null || backend == null) {
      _id = null;
      return const AgentSessionsState(loaded: true);
    }
    // An old SSH cache keyed by saved ID alone cannot be attributed to
    // the current target. Refill from the Host on the first visit.
    _prefName = _catalog(host, backend);
    if (host.kind == HostKind.ssh) _prefName += '@${sshTarget ?? 'unbound'}';
    final id = _id = '$_prefName\n${cwd ?? ''}';
    final kept = _memory[id];
    if (kept != null) return AgentSessionsState(sessions: kept, loaded: true);
    unawaited(Future.microtask(() => _recall(id)));
    return const AgentSessionsState();
  }

  /// The list kept from the last launch.
  Future<void> _recall(String id) async {
    try {
      final stored = (await SharedPreferences.getInstance()).getString(_prefName);
      final rows = stored == null ? null : (jsonDecode(stored) as Map)[cwd ?? ''];
      if (!ref.mounted || id != _id || state.loaded || rows is! Map) return;
      final sessions = [for (final row in rows['rows'] as List) AgentSessionSummary.fromJson(row)];
      _memory[id] = sessions;
      state = AgentSessionsState(sessions: sessions, loaded: true, refreshing: state.refreshing);
    } catch (_) {
      // No preferences here, or an unreadable value: the Host's list will do.
    }
  }

  /// Asks the Host (one ask at a time).
  Future<void> refresh() {
    final asking = _asking;
    if (asking != null) return asking;
    late final Future<void> mine;
    mine = _ask().whenComplete(() {
      if (identical(_asking, mine)) _asking = null;
    });
    return _asking = mine;
  }

  /// [refresh], unless the Host was asked a moment ago and nothing has
  /// happened since: the list coming into view. Always fetches when nothing is loaded yet.
  void refreshIfStale() {
    if (_id == null || _client == null) return;
    final at = _askedAt[_id];
    if (!state.loaded || at == null || DateTime.now().difference(at) > _fresh) {
      unawaited(refresh());
    } else if (cwd == null && state.sessions.isNotEmpty && ref.read(agentHistoryFoldersProvider).counts.isEmpty) {
      // Switching back within the freshness window reuses this target's list.
      _offerFolders(state.sessions);
    }
  }

  /// [refresh] in a second (what just happened has reached the agent's
  /// files): a turn ended in front of the list.
  void refreshSoon() {
    _soon?.cancel();
    _soon = Timer(const Duration(seconds: 1), () {
      if (ref.mounted) unawaited(refresh());
    });
  }

  /// A turn ended with the list out of sight: it is read when next shown.
  void markStale() => _askedAt.remove(_id);

  void _offerFolders(List<AgentSessionSummary> sessions) {
    // Group by Host path semantics but launch with the original spelling.
    final paths = <String, String>{}, counts = <String, int>{};
    for (final row in sessions) {
      final key = normalizeWorkspacePath(row.cwd);
      if (key == null) continue;
      final path = paths.putIfAbsent(key, () => row.cwd);
      counts[path] = (counts[path] ?? 0) + 1;
    }
    ref.read(agentHistoryFoldersProvider.notifier).update(counts);
  }

  Future<void> _ask() async {
    final owner = ref;
    final id = _id;
    final client = _client;
    final backend = _backend;
    if (id == null || client == null) return;
    if (!state.refreshing) state = AgentSessionsState(sessions: state.sessions, loaded: state.loaded, refreshing: true);
    final lang = appL10n.localeName.startsWith('zh') ? 'zh' : 'en';
    try {
      final listed = await client.agentBackendSessions(backend, cwd: cwd, lang: lang);
      if (!owner.mounted || id != _id || !identical(client, _client)) return;
      final sessions = [...listed]
        ..sort(
          (a, b) =>
              (_validUpdatedAt(b.updatedAt) ?? DateTime(0)).compareTo(_validUpdatedAt(a.updatedAt) ?? DateTime(0)),
        );
      _memory[id] = sessions;
      // Stamp freshness only after a completed fetch so a cancelled or disposed request never
      // suppresses the next mount's load and leaves the skeleton stuck.
      _askedAt[id] = DateTime.now();
      if (cwd == null) _offerFolders(sessions);
      state = AgentSessionsState(sessions: sessions, loaded: true);
      unawaited(_keep(sessions));
    } catch (_) {
      if (!owner.mounted || id != _id || !identical(client, _client)) return;
      _askedAt.remove(id);
      state = AgentSessionsState(sessions: state.sessions, loaded: state.loaded, failed: true);
    }
  }

  /// Prune every cached view on this host only after the backend confirms.
  Future<void> remove(AgentSessionSummary session, {required bool delete}) async {
    final owner = ref;
    final client = _client;
    if (client == null) throw const DshTransportException('not connected');
    final name = _prefName;
    final channel = client.openAgentChannel();
    try {
      final cwd = session.cwd.isEmpty ? null : session.cwd;
      if (delete) {
        await channel.deleteSession(_backend, session.id, cwd: cwd);
      } else {
        await channel.archiveSession(_backend, session.id, cwd: cwd);
      }
    } finally {
      unawaited(channel.dispose());
    }
    // The replacement connection may already have cached its own copy
    // under the same host ID. Mark it stale without pruning its rows.
    for (final key in _memory.keys.where((key) => key.startsWith('$name\n'))) {
      _askedAt.remove(key);
      if (owner.mounted) _memory[key] = _memory[key]!.where((row) => row.id != session.id).toList();
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!owner.mounted) return;
      final stored = prefs.getString(name);
      if (stored != null) {
        final lists = jsonDecode(stored) as Map;
        for (final list in lists.values) {
          (list['rows'] as List).removeWhere((row) => row['id'] == session.id);
        }
        await prefs.setString(name, jsonEncode(lists));
      }
    } catch (_) {
      // Loss of a local cache does not undo the host's change.
    }
  }

  /// Into the preferences, beside this agent's other folders' lists.
  Future<void> _keep(List<AgentSessionSummary> sessions) async {
    final name = _prefName;
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString(name);
      final lists = <String, Object?>{...?(stored == null ? null : jsonDecode(stored) as Map<String, Object?>?)};
      lists[cwd ?? ''] = {
        'at': DateTime.now().millisecondsSinceEpoch,
        'rows': [
          for (final session in sessions.take(_keptRows))
            {
              'id': session.id,
              'title': session.title,
              'cwd': session.cwd,
              'updatedAt': ?_validUpdatedAt(session.updatedAt)?.millisecondsSinceEpoch,
              'model': ?session.model,
            },
        ],
      };
      // The folders looked at longest ago go.
      final byAge = lists.keys.toList()
        ..sort((a, b) => ((lists[b] as Map)['at'] as int).compareTo((lists[a] as Map)['at'] as int));
      byAge.skip(_keptLists).forEach(lists.remove);
      await prefs.setString(name, jsonEncode(lists));
    } catch (_) {}
  }
}

final agentSessionsProvider = NotifierProvider.autoDispose.family<AgentSessionsController, AgentSessionsState, String?>(
  AgentSessionsController.new,
);

/// A row of an agent's session list.
typedef AgentSessionRow = ({AgentSessionSummary session, bool running, bool current});

// CLI probes can reissue the same live list for each backend. Share one
// projection between row status and archive actions, notifying only on changes.
final _drawerLiveProvider = NotifierProvider.autoDispose<_DrawerLive, Map<String, String>>(_DrawerLive.new);

class _DrawerLive extends Notifier<Map<String, String>> {
  @override
  Map<String, String> build() {
    final backend = ref.watch(activeAgentBackendProvider);
    final live = ref.watch(agentBackendsProvider.select((s) => s.value?.live));
    return {
      for (final session in live ?? const <AgentLiveSession>[])
        if (session.backendId == backend) session.sessionId: session.status,
    };
  }

  @override
  bool updateShouldNotify(Map<String, String> previous, Map<String, String> next) => !mapEquals(previous, next);
}

DateTime? _validUpdatedAt(DateTime? at) => at != null && at.millisecondsSinceEpoch > 0 ? at : null;

// An agent without an archive command still owns its files. Suppress only
// its IDs here, across folders and reconnects to this same machine.
final _hiddenKey = Provider((ref) {
  final (:host, :backend, :sshTarget, client: _) = ref.watch(agentHistoryScopeProvider);
  return 'agent.hidden.${jsonEncode([host.kind.name, host.id, sshTarget, backend])}';
});

final _hiddenIds = FutureProvider.autoDispose.family<Set<String>, String>((ref, key) async {
  final prefs = await SharedPreferences.getInstance();
  return prefs.getStringList(key)?.toSet() ?? const {};
});

final agentSessionRowsProvider = Provider.autoDispose.family<List<AgentSessionRow>, String?>(
  (ref, cwd) => ref.watch(_historyRows(cwd)).visible,
);

typedef _HistoryRows = ({List<AgentSessionRow> visible, List<AgentSessionRow> hidden});

/// [agentSessionsProvider]'s list as it reads now: with the conversation on
/// screen as the chat has it (its title, its last turn, whether it runs; a
/// new one is there as soon as it has a session), newest first.
final _historyRows = Provider.autoDispose.family<_HistoryRows, String?>((ref, cwd) {
  final list = ref.watch(agentSessionsProvider(cwd));
  final view = ref.watch(
    agentChatProvider.select(
      (v) => (
        id: v.sessionId,
        title: v.title ?? '',
        cwd: v.cwd,
        running: v.running,
        at: v.turns.lastOrNull?.end ?? v.turns.lastOrNull?.start,
      ),
    ),
  );
  final live = ref.watch(_drawerLiveProvider);
  final sessions = [...list.sessions];
  final current = view.id;
  if (current != null) {
    final at = sessions.indexWhere((s) => s.id == current);
    final listed = at < 0 ? null : sessions[at];
    if (listed != null || cwd == null || sameWorkspacePath(view.cwd ?? '', cwd)) {
      final seen = _validUpdatedAt(listed?.updatedAt);
      final turnAt = _validUpdatedAt(view.at);
      final now = AgentSessionSummary(
        id: current,
        title: view.title.isNotEmpty ? view.title : listed?.title ?? '',
        cwd: listed?.cwd ?? view.cwd ?? '',
        updatedAt: turnAt != null && (seen == null || turnAt.isAfter(seen)) ? turnAt : seen,
        model: listed?.model,
      );
      listed == null ? sessions.add(now) : sessions[at] = now;
      // One that has not had a turn yet is the newest there is.
      DateTime when(AgentSessionSummary s) =>
          _validUpdatedAt(s.updatedAt) ?? (s.id == current ? DateTime(9999) : DateTime(0));
      sessions.sort((a, b) => when(b).compareTo(when(a)));
    }
  }
  final hiddenIds = ref.watch(_hiddenIds(ref.watch(_hiddenKey))).value ?? const <String>{};
  final visible = <AgentSessionRow>[];
  final hidden = <AgentSessionRow>[];
  for (final session in sessions) {
    final hide = session.id != current && !live.containsKey(session.id) && hiddenIds.contains(session.id);
    (hide ? hidden : visible).add((
      session: session,
      current: session.id == current,
      running: session.id == current
          ? view.running
          : live[session.id] == 'running' || live[session.id] == 'requires-action',
    ));
  }
  return (visible: visible, hidden: hidden);
});

/// The drawer's conversation list while an external agent engine is in use.
class AgentSessionDrawerList extends ConsumerStatefulWidget {
  const AgentSessionDrawerList({super.key, required this.onClose, this.onProjectChat});

  final VoidCallback? onProjectChat;

  final VoidCallback onClose;

  @override
  ConsumerState<AgentSessionDrawerList> createState() => _AgentSessionDrawerListState();
}

class _AgentSessionDrawerListState extends ConsumerState<AgentSessionDrawerList> {
  /// The drawer is open (it stays mounted while closed), and the list it
  /// was last open on.
  bool _shown = false;
  Object? _list;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final backend = ref.watch(activeAgentBackendProvider)!;
    final history = ref.watch(agentHistoryFoldersProvider.select((s) => s.selected));
    final projects = history == null ? ref.watch(drawerProjectsProvider) : const <Workspace>[];
    final cwd = history == null && projects.isEmpty ? ref.watch(selectedWorkspaceProvider)?.path : null;
    final (label, canArchive, canDelete) = ref.watch(
      agentBackendsProvider.select((snapshot) {
        final info = snapshot.value?.backends.where((b) => b.id == backend).firstOrNull;
        final ready = info != null && info.installed;
        return (
          info?.label ?? backend,
          ready && backend == 'codex' && info.canArchiveSessions,
          ready && backend == 'claude' && info.canDeleteSessions,
        );
      }),
    );
    final live = ref.watch(_drawerLiveProvider);
    final list = ref.watch(agentSessionsProvider(cwd));
    List<AgentSessionRow> inFolder(List<AgentSessionRow> items) =>
        history == null ? items : items.where((row) => sameWorkspacePath(row.session.cwd, history)).toList();
    final rows = inFolder(ref.watch(agentSessionRowsProvider(cwd)));
    final hidden = inFolder(ref.watch(_historyRows(cwd)).hidden);
    final sessions = ref.read(agentSessionsProvider(cwd).notifier);

    // Opened, reconnected, or on another list while open: what changed on the Host
    // meanwhile is asked for behind the rows. Closed, nothing is asked.
    final shown = TickerMode.valuesOf(context).enabled && ModalRoute.isCurrentOf(context) != false;
    final scope = ref.watch(agentHistoryScopeProvider);
    final client = scope.client;
    final aliases = ref.watch(agentSessionAliasesProvider);
    final which = (scope, cwd);
    final needsInitialLoad = client != null && !list.loaded && !list.refreshing && !list.failed;
    if (shown && (!_shown || which != _list || needsInitialLoad)) {
      scheduleMicrotask(() {
        if (mounted) ref.read(agentSessionsProvider(cwd).notifier).refreshIfStale();
      });
    }
    _shown = shown;
    _list = which;
    // A turn's end changes the list: a new session, a title, the order.
    ref.listen(agentChatProvider.select((v) => v.running), (was, running) {
      if (was != true || running) return;
      final sessions = ref.read(agentSessionsProvider(cwd).notifier);
      _shown ? sessions.refreshSoon() : sessions.markStale();
    });

    if (rows.isEmpty && !list.loaded && !list.failed) return const AgentSessionSkeleton();
    Future<void> remove(AgentSessionSummary session, {required bool delete}) async {
      // A reconnect can replace the client but keep the same host, row key
      // and notifier while the confirmation dialog is still on screen.
      bool current() => mounted && ref.read(agentHistoryScopeProvider) == scope;
      if (!current() || ref.read(agentChatProvider).sessionId == session.id) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      try {
        await sessions.remove(session, delete: delete);
      } on Object {
        if (current()) {
          messenger?.showSnackBar(SnackBar(content: Text(delete ? l10n.shellDeleteFailed : l10n.shellArchiveFailed)));
        }
        return;
      }
      if (!current()) return;
      ref.invalidate(agentSessionsProvider);
      unawaited(ref.read(agentSessionsProvider(cwd).notifier).refresh());
      final title = aliases[session.id] ?? agentSessionTitle(session, empty: l10n.commonNewChat);
      messenger?.showSnackBar(
        SnackBar(content: Text(delete ? l10n.shellChatsDeleted(1) : l10n.shellChatArchived(title))),
      );
    }

    Future<void> setHidden(String id, bool hide) async {
      final key = ref.read(_hiddenKey);
      try {
        final prefs = await SharedPreferences.getInstance();
        if (!mounted || ref.read(agentHistoryScopeProvider) != scope) return;
        final ids = prefs.getStringList(key)?.toSet() ?? <String>{};
        hide ? ids.add(id) : ids.remove(id);
        final saved = ids.isEmpty ? await prefs.remove(key) : await prefs.setStringList(key, ids.toList());
        if (saved) {
          if (mounted) ref.invalidate(_hiddenIds(key));
          return;
        }
      } on Object {
        // Keep the current list intact if device preferences are unavailable.
      }
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(l10n.commonSaveFailedRetry)));
      }
    }

    final rename = agentRenameAction(context, ref);
    Widget tile(AgentSessionRow row, {required bool folder, int depth = 0}) {
      final saved = !row.current && !live.containsKey(row.session.id);
      String? removalHint;
      if (row.current) {
        removalHint = l10n.shellAgentCurrentHint;
      } else if (!saved) {
        removalHint = l10n.shellAgentInUseHint;
      } else if (!canArchive && !canDelete) {
        removalHint = l10n.shellAgentLocalOnlyHint;
      }
      return AgentSessionTile(
        removalHint: removalHint,
        key: ValueKey(row.session.id),
        row: row,
        folder: folder,
        indent: projectIndent(depth),
        alias: aliases[row.session.id],
        onRename: row.current ? rename : agentAliasAction(context, ref, row.session.id, row.session.title),
        onHide: saved && !canArchive ? () => setHidden(row.session.id, true) : null,
        onArchive: saved && client != null && canArchive ? () => remove(row.session, delete: false) : null,
        onDelete: saved && client != null && canDelete ? () => remove(row.session, delete: true) : null,
        onTap: () {
          unawaited(ref.read(agentChatProvider.notifier).resume(row.session));
          widget.onClose();
        },
      );
    }

    final collapsed = ref.watch(workspacePrefsProvider.select((p) => p.collapsed));
    return RefreshIndicator(
      onRefresh: sessions.refresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(10, 0, 10, 16),
        children: [
          DrawerEyebrow(l10n.agentBackendHistoryTitle(label)),
          if (rows.isEmpty && list.failed)
            EmptyView(
              compact: true,
              icon: AppIcons.offline,
              title: l10n.agentBackendHistoryFailed,
              actionLabel: l10n.commonRetry,
              onAction: () => unawaited(sessions.refresh()),
            )
          else if (rows.isEmpty && projects.isEmpty && hidden.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              child: Text(
                l10n.agentBackendHistoryEmpty,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
              ),
            ),
          if (projects.isEmpty)
            for (final row in rows) tile(row, folder: cwd == null && history == null)
          else
            for (final (project, members, depth) in visibleProjectRows(
              projectRows(projects, rows, cwd: (row) => row.session.cwd),
              ref.watch(drawerProjectParentsProvider),
              collapsed,
            )) ...[
              if (project == null)
                DrawerEyebrow(l10n.featuresOtherChats)
              else
                DrawerProjectHeader(
                  key: ValueKey('project-header-${project.workspaceId}'),
                  workspace: project,
                  depth: depth,
                  count: members.length,
                  collapsed: collapsed.contains(project.workspaceId),
                  onNewChat: widget.onProjectChat,
                ),
              if (!collapsed.contains(project?.workspaceId))
                for (final row in members) tile(row, folder: project == null, depth: depth),
            ],
          if (hidden.isNotEmpty)
            _HiddenSessions(
              key: ValueKey((ref.watch(_hiddenKey), cwd, history)),
              rows: [
                for (final row in hidden)
                  (
                    id: row.session.id,
                    title: aliases[row.session.id] ?? agentSessionTitle(row.session, empty: l10n.commonNewChat),
                    detail: agentSessionDetail(row.session, folder: true),
                  ),
              ],
              onShow: (id) => setHidden(id, false),
            ),
        ],
      ),
    );
  }
}

/// 「本机已隐藏」: folded under the list; each row comes back with 「恢复显示」.
class _HiddenSessions extends StatefulWidget {
  const _HiddenSessions({super.key, required this.rows, required this.onShow});

  final List<({String id, String title, String detail})> rows;
  final ValueChanged<String> onShow;

  @override
  State<_HiddenSessions> createState() => _HiddenSessionsState();
}

class _HiddenSessionsState extends State<_HiddenSessions> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final quiet = theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            expanded: _open,
            child: InkWell(
              customBorder: Squircle.border(AppShape.md),
              onTap: feelTap(() => setState(() => _open = !_open)),
              child: SizedBox(
                height: 44,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Row(
                    children: [
                      Expanded(child: Text(l10n.shellAgentHiddenHere, style: quiet)),
                      Text('${widget.rows.length}', style: quiet == null ? null : AppType.tabular(quiet)),
                      const SizedBox(width: 10),
                      RowExpandArrow(open: _open),
                    ],
                  ),
                ),
              ),
            ),
          ),
          ExpandReveal(
            open: _open,
            child: Column(
              children: [
                for (final row in widget.rows)
                  ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: AgentSessionTile.height),
                    child: Padding(
                      padding: const EdgeInsets.only(left: 10),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  row.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: settingsTitleStyle(context),
                                ),
                                if (row.detail.isNotEmpty)
                                  Text(row.detail, maxLines: 1, overflow: TextOverflow.ellipsis, style: quiet),
                              ],
                            ),
                          ),
                          TextButton(onPressed: () => widget.onShow(row.id), child: Text(l10n.shellAgentUnhide)),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String _localizeWorkspaceName(String name) => name == 'default-workspace' ? defaultWorkspaceTitle : name;

String? _sessionFolderLabel(String cwd) => switch (folderLabel(cwd)) {
  final label? => _localizeWorkspaceName(label),
  null => null,
};

/// Display title of [session]: localized for `default-workspace`, else [empty]
/// (defaulting to `commonNewChat`) when blank.
String agentSessionTitle(AgentSessionSummary session, {String? empty}) {
  final title = session.title.trim();
  if (title.isEmpty) return empty ?? appL10n.commonNewChat;
  return _localizeWorkspaceName(title);
}

/// [AgentSessionSummary]'s second line: when it last moved, and where it runs.
String agentSessionDetail(AgentSessionSummary session, {bool folder = true, bool path = false}) {
  final updatedAt = _validUpdatedAt(session.updatedAt);
  final rawLocation = folder && session.cwd.isNotEmpty ? (path ? session.cwd : _sessionFolderLabel(session.cwd)) : null;
  final title = session.title.trim();
  final displayTitle = title.isEmpty ? null : _localizeWorkspaceName(title);
  final location = rawLocation != null && rawLocation != displayTitle ? rawLocation : null;
  return [if (updatedAt != null) formatWhen(updatedAt), ?location].join(' · ');
}

enum _SessionAction { copy, rename, hide, archive, delete }

/// One of an agent's sessions in the drawer: [SessionTile]'s row with a quiet
/// line under the title (时间 · 文件夹).
class AgentSessionTile extends StatelessWidget {
  const AgentSessionTile({
    super.key,
    required this.row,
    required this.onTap,
    this.alias,
    this.onRename,
    this.onArchive,
    this.onHide,
    this.onDelete,
    this.removalHint,
    this.folder = true,
    this.indent = 0,
  });

  final AgentSessionRow row;
  final String? alias;
  final VoidCallback onTap;
  final Future<void> Function()? onRename;
  final Future<void> Function()? onArchive;
  final Future<void> Function()? onHide;
  final Future<void> Function()? onDelete;
  final String? removalHint;

  /// Whether the second line names the folder.
  final bool folder;
  final double indent;

  static const height = 56.0;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final shape = Squircle.border(AppShape.md);
    final title = alias ?? agentSessionTitle(row.session, empty: l10n.commonNewChat);
    final detail = agentSessionDetail(row.session, folder: folder);
    Future<void> showActions() async {
      final action = await showAppSheet<_SessionAction>(
        context,
        isScrollControlled: true,
        builder: (sheet) {
          Widget item(_SessionAction action, IconData icon, String title, {String? subtitle}) => SettingsTile(
            icon: icon,
            tinted: false,
            chevron: false,
            danger: action == _SessionAction.delete,
            title: title,
            subtitle: subtitle,
            onTap: () => Navigator.pop(sheet, action),
          );
          return SafeArea(
            top: false,
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(bottom: 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SheetHeader(title),
                  if (removalHint case final hint?)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 10),
                      child: Text(
                        hint,
                        style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(sheet).textTertiary),
                      ),
                    ),
                  SheetGroup(
                    children: [
                      if (onRename != null) item(_SessionAction.rename, AppIcons.rename, l10n.commonRename),
                      item(_SessionAction.copy, AppIcons.copy, l10n.shellCopySessionId, subtitle: row.session.id),
                      if (onHide != null) item(_SessionAction.hide, AppIcons.hideSecret, l10n.shellAgentHideHere),
                      if (onArchive != null) item(_SessionAction.archive, AppIcons.archive, l10n.shellArchive),
                      if (onDelete != null) item(_SessionAction.delete, AppIcons.delete, l10n.shellDeletePermanently),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      );
      if (!context.mounted || action == null) return;
      if (action == _SessionAction.copy) return copySessionId(context, row.session.id);
      if (action == _SessionAction.rename) return onRename!();
      if (action == _SessionAction.hide) return onHide!();
      final delete = action == _SessionAction.delete;
      final name = clipWords(title);
      final confirmed = await showConfirm(
        context,
        title: delete ? l10n.shellDeleteChatConfirmation(name) : l10n.shellArchiveChatConfirmation(name),
        body: delete ? l10n.shellAgentDeleteConfirm : l10n.shellCodexArchiveConfirm,
        action: delete ? l10n.commonDelete : l10n.shellArchive,
        danger: delete,
      );
      if (confirmed && context.mounted) await (delete ? onDelete : onArchive)?.call();
    }

    final tap = feelTap(onTap);
    final desktop = isDesktop;
    final dark = theme.brightness == Brightness.dark;
    return Semantics(
      selected: row.current,
      label: [
        title,
        if (row.running) l10n.shellCurrentlyRunning,
        if (detail.isNotEmpty) detail,
      ].join(l10n.shellSemanticsSeparator),
      button: true,
      onTap: tap,
      onLongPress: showActions,
      onLongPressHint: [
        l10n.shellCopySessionId,
        if (onHide != null) l10n.shellAgentHideHere,
        if (onArchive != null) l10n.shellArchive,
        if (onDelete != null) l10n.shellDeletePermanently,
      ].join(l10n.shellSemanticsSeparator),
      excludeSemantics: true,
      child: Pressable(
        scale: 0.985,
        behavior: HitTestBehavior.translucent,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: tap,
            onLongPress: showActions,
            customBorder: shape,
            mouseCursor: desktop ? SystemMouseCursors.click : null,
            hoverColor: desktop ? desktopHoverFill(context) : null,
            highlightColor: desktop ? desktopHoverFill(context, pressed: true) : null,
            // Ink, so the splash draws over the fill; the fill fades in and out.
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: row.current ? 1 : 0),
              duration: AppMotion.of(context, AppMotion.quick),
              curve: AppMotion.std,
              builder: (context, t, child) {
                final fill = sessionSelectionColor(context);
                final activeShape = desktop && t > 0
                    ? RoundedSuperellipseBorder(
                        borderRadius: AppShape.radiusMd,
                        side: BorderSide(color: scheme.primary.withValues(alpha: (dark ? 0.22 : 0.14) * t), width: 0.5),
                      )
                    : shape;
                return Ink(
                  decoration: ShapeDecoration(
                    color: fill.withValues(alpha: fill.a * t),
                    shape: activeShape,
                  ),
                  height: detail.isEmpty ? SessionTile.height : height,
                  padding: EdgeInsets.only(left: 10 + indent, right: 10),
                  child: child,
                );
              },
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        AnimatedDefaultTextStyle(
                          duration: AppMotion.of(context, AppMotion.quick),
                          curve: AppMotion.std,
                          style: theme.textTheme.bodyLarge!.copyWith(
                            fontSize: 15,
                            height: 1.4,
                            color: scheme.onSurface,
                            fontWeight: row.current ? FontWeight.w600 : FontWeight.w400,
                          ),
                          child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                        if (detail.isNotEmpty)
                          Text(
                            detail,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontSize: 12,
                              height: 1.35,
                              color: DshColors.of(context).textTertiary,
                            ),
                          ),
                      ],
                    ),
                  ),
                  AnimatedSwitcher(
                    duration: AppMotion.of(context, AppMotion.quick),
                    child: row.running
                        ? const Padding(
                            key: ValueKey('running'),
                            padding: EdgeInsets.only(left: 10),
                            child: StatusDot(tone: StatusTone.busy, size: SessionTile.dot),
                          )
                        : const SizedBox.shrink(key: ValueKey('none')),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The list before any of it is in hand: a few quiet placeholder rows on the
/// rows' grid, breathing slowly (still under reduced motion), as the drawer's
/// own conversations load.
class AgentSessionSkeleton extends StatefulWidget {
  const AgentSessionSkeleton({super.key, this.shrinkWrap = false});

  /// For a sheet that is as tall as its rows.
  final bool shrinkWrap;

  @override
  State<AgentSessionSkeleton> createState() => _AgentSessionSkeletonState();
}

class _AgentSessionSkeletonState extends State<AgentSessionSkeleton> with SingleTickerProviderStateMixin {
  late final AnimationController _breath = AnimationController(vsync: this, duration: AppMotion.breath);
  final _passive = PassiveMotionHandle();
  late final Animation<double> _opacity = _breath.drive(
    Tween(begin: 0.55, end: 1.0).chain(CurveTween(curve: AppMotion.std)),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = AppMotion.reduced(context);
    _passive.setActive(!reduced && TickerMode.valuesOf(context).enabled);
    if (reduced) {
      _breath
        ..stop()
        ..value = 1;
    } else if (!_breath.isAnimating) {
      unawaited(_breath.repeat(reverse: true));
    }
  }

  @override
  void dispose() {
    _passive.dispose();
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fill = scheme.onSurface.withValues(alpha: scheme.brightness == Brightness.dark ? 0.09 : 0.07);
    Widget bar(double width, double height) => Container(
      width: width,
      height: height,
      decoration: ShapeDecoration(color: fill, shape: const StadiumBorder()),
    );
    const widths = [0.72, 0.5, 0.64, 0.42, 0.58];
    return Semantics(
      label: context.l10n.shellLoadingChats,
      child: FadeTransition(
        opacity: _opacity,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final row = constraints.maxWidth - 40;
            return ListView(
              shrinkWrap: widget.shrinkWrap,
              physics: const NeverScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 19, bottom: 9),
                  child: Align(alignment: Alignment.centerLeft, child: bar(28, 8)),
                ),
                for (final w in widths)
                  SizedBox(
                    height: AgentSessionTile.height,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [bar(row * w, 10), const SizedBox(height: 10), bar(row * w * 0.45, 8)],
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

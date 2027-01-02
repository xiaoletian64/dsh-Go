// The drawer's own organisation: how the list is cut into blocks, the
// per-host folder store, pending requests, unread and creation times.
//
//   flutter test test/drawer/drawer_state_test.dart

import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/state/agent_backend_state.dart' show activeAgentBackendProvider;
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/reply_versions_state.dart';
import 'package:dsh_app/state/session_attention_state.dart';
import 'package:dsh_app/state/session_created_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _now = DateTime(2026, 10, 24, 15); // a Saturday

SessionSummary _s(String id, DateTime at, {bool running = false, String? parent}) => SessionSummary(
  sessionId: id,
  updatedAt: at,
  running: running,
  blank: false,
  agentAvailable: running,
  parentSessionId: parent,
  origin: parent == null ? null : 'subagent',
  projections: SessionProjections(1, {'title': id}),
);

List<SessionSummary> _sample() => [
  _s('a', _now.subtract(const Duration(minutes: 1)), running: true),
  _s('b', _now.subtract(const Duration(minutes: 5))),
  _s('c', _now.subtract(const Duration(days: 1))),
  _s('d', _now.subtract(const Duration(days: 3))),
  _s('e', _now.subtract(const Duration(days: 20))),
];

List<DrawerBlock> _blocks({
  List<SessionSummary>? sessions,
  List<String> pinned = const [],
  DrawerView view = const DrawerView(loaded: true),
  DrawerFilter filter = DrawerFilter.all,
  Map<String, PendingKind> pending = const {},
  Set<String> unread = const {},
  Map<String, DateTime> created = const {},
  bool scoped = false,
}) => drawerBlocks(
  sessions: sessions ?? _sample(),
  pinnedIds: pinned,
  view: view,
  filter: filter,
  pending: pending,
  unread: unread,
  createdAt: created,
  now: _now,
  scoped: scoped,
);

List<String> _ids(DrawerBlock b) => [for (final s in b.items) s.sessionId];

class _Sessions extends SessionsController {
  _Sessions(this.visible, [List<SessionSummary>? all]) : all = all ?? visible;

  List<SessionSummary> visible;
  List<SessionSummary> all;

  @override
  Future<List<SessionSummary>> build() async => visible;

  @override
  List<SessionSummary> get allSessions => all;

  void set(List<SessionSummary> next) {
    visible = next;
    all = next;
    state = AsyncData(next);
  }
}

class _Registry extends WorkspacesController {
  _Registry(this.initial);
  final Workspace initial;

  @override
  WorkspacesState build() => WorkspacesState(status: WorkspacesStatus.ready, workspaces: [initial]);

  void send(Workspace workspace) => state = state.copyWith(workspaces: [workspace]);
}

Workspace _workspace(List<String> ids) => Workspace(workspaceId: 'ws', title: 'A', path: '/a', sessionIds: ids);

Future<void> _settle() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('drawerBlocks', () {
    for (final sort in DrawerSort.values) {
      test('#4274 newest chat leads the unpinned rows even when appended to the workspace (${sort.name})', () {
        final earlier = _now.subtract(const Duration(hours: 1));
        final oldest = earlier.subtract(const Duration(hours: 1));
        final blocks = drawerBlocks(
          sessions: [_s('older', earlier), _s('pin', oldest), _s('new', _now).copyWith(blank: true)],
          projects: const [
            Workspace(workspaceId: 'w', path: '/work', title: 'Work', sessionIds: ['older', 'pin', 'new']),
          ],
          pinnedIds: const ['pin'],
          view: DrawerView(loaded: true, sort: sort),
          filter: DrawerFilter.all,
          pending: const {},
          unread: const {},
          createdAt: {'pin': oldest, 'older': earlier},
          now: _now,
        );
        expect(_ids(blocks.single), ['pin', 'new', 'older']);
      });
    }

    test('no folders: pinned, then days by activity', () {
      final blocks = _blocks(pinned: ['b']);
      expect(blocks.map((b) => b.runtimeType), [PinnedBlock, DayBlock, DayBlock, DayBlock, DayBlock]);
      expect(_ids(blocks[0]), ['b']);
      expect(
        [for (final b in blocks.whereType<DayBlock>()) b.day],
        [SessionDay.today, SessionDay.yesterday, SessionDay.thisWeek, SessionDay.earlier],
      );
      expect(_ids(blocks[1]), ['a']);
      expect(_ids(blocks[3]), ['d']);
    });

    test('a conversation shows once: its folder wins over 置顶 and its day', () {
      const view = DrawerView(
        loaded: true,
        folders: [
          DrawerFolder(id: 'f1', name: '工作', sessionIds: ['b', 'd']),
          DrawerFolder(id: 'f2', name: '空的'),
        ],
      );
      final blocks = _blocks(view: view, pinned: ['d', 'e']);
      final all = [for (final b in blocks) ..._ids(b)];
      expect(all.toSet().length, all.length);
      expect(all.toSet(), {'a', 'b', 'c', 'd', 'e'});
      final pinned = blocks.whereType<PinnedBlock>().single;
      expect(_ids(pinned), ['e']);
      final folders = blocks.whereType<FolderBlock>().toList();
      expect(folders.map((f) => f.folder.id), ['f1', 'f2']);
      // Pinned members first, then by the sort key.
      expect(_ids(folders[0]), ['d', 'b']);
      expect(folders[1].items, isEmpty);
    });

    test('inside a workspace, folders without members there are hidden', () {
      const view = DrawerView(
        loaded: true,
        folders: [
          DrawerFolder(id: 'f1', name: '工作', sessionIds: ['b']),
          DrawerFolder(id: 'f2', name: '别处', sessionIds: ['zz']),
        ],
      );
      final blocks = _blocks(view: view, scoped: true);
      expect(blocks.whereType<FolderBlock>().map((f) => f.folder.id), ['f1']);
    });

    test('folder buckets retain tie order, pin priority and the last assignment', () {
      const view = DrawerView(
        loaded: true,
        folders: [
          DrawerFolder(id: 'f1', name: 'First', sessionIds: ['a', 'b', 'c']),
          // As folderOf specifies, the last assignment owns a duplicate.
          DrawerFolder(id: 'f2', name: 'Second', sessionIds: ['d', 'c']),
          DrawerFolder(id: 'f3', name: 'Empty', sessionIds: ['missing']),
        ],
      );
      final blocks = _blocks(
        sessions: [
          for (final id in ['e', 'd', 'c', 'b', 'a']) _s(id, _now),
        ],
        view: view,
        pinned: ['d', 'e', 'b', 'c', 'missing'],
      );
      expect(_ids(blocks.whereType<PinnedBlock>().single), ['e']);
      final folders = blocks.whereType<FolderBlock>().toList();
      expect(folders.map((f) => f.folder.id), ['f1', 'f2', 'f3']);
      expect(_ids(folders[0]), ['b', 'a']);
      expect(_ids(folders[1]), ['c', 'd']);
      expect(folders[2].items, isEmpty);
      expect([for (final block in blocks) ..._ids(block)], ['e', 'b', 'a', 'c', 'd']);
    });

    test('filters give one flat block', () {
      expect(_ids(_blocks(filter: DrawerFilter.running).single), ['a']);
      expect(_ids(_blocks(filter: DrawerFilter.pending, pending: {'c': PendingKind.approval}).single), ['c']);
      expect(_ids(_blocks(filter: DrawerFilter.unread, unread: {'e', 'b'}).single), ['b', 'e']);
      final empty = _blocks(filter: DrawerFilter.pending).single;
      expect(empty, isA<FilteredBlock>());
      expect(empty.items, isEmpty);
    });

    test('untitled filter scopes bulk actions without treating every unnamed chat as headless', () {
      final sessions = [
        ..._sample(),
        _s('missing', _now).copyWith(projections: SessionProjections.empty),
        _s('spaces', _now).copyWith(projections: const SessionProjections(1, {'title': '  '})),
        _s('blank', _now).copyWith(blank: true, projections: SessionProjections.empty),
      ];
      final filtered = _blocks(sessions: sessions, filter: DrawerFilter.untitled);
      expect(drawerSelectableIds(filtered), ['missing', 'spaces']);
      expect(drawerSelectableIds(_blocks(sessions: sessions)), containsAll(['a', 'missing', 'spaces']));
    });

    test('completed excludes running, blank and unanswered chats regardless of unread status', () {
      final result = _blocks(
        sessions: [..._sample(), _s('blank', _now).copyWith(blank: true)],
        filter: DrawerFilter.completed,
        pending: {'b': PendingKind.question, 'c': PendingKind.approval},
        unread: {'e'},
      );
      expect(_ids(result.single), ['d', 'e']);
    });

    test('manual pins keep their places across activity, folders and a re-pin', () {
      final view = DrawerView.fromJson({
        'pinOrder': ['e', 'c', 'b', 'd'],
        'folders': [
          {
            'id': 'f',
            'name': 'Work',
            'sessions': ['c', 'd', 'e'],
          },
        ],
      });
      final blocks = _blocks(pinned: ['a', 'b', 'c', 'd', 'e'], view: view);
      expect(_ids(blocks.first), ['b', 'a']);
      expect(_ids(blocks[1]), ['e', 'c', 'd']);
      final without = _blocks(pinned: ['a', 'b', 'c', 'd'], view: view);
      expect(_ids(without[1]), ['c', 'd', 'e']);
      final repinned = _blocks(pinned: ['a', 'b', 'c', 'd', 'e'], view: DrawerView.fromJson(view.toJson()));
      expect(_ids(repinned[1]), ['e', 'c', 'd']);
    });

    test('pins follow sort and collapse independently from folder pins and status filters', () {
      const view = DrawerView(
        folders: [
          DrawerFolder(id: 'f', name: 'Work', sessionIds: ['c']),
        ],
        pinnedCollapsed: true,
      );
      const pins = ['b', 'a', 'c'];
      final blocks = _blocks(pinned: pins, view: view);
      expect(_ids(blocks.first), ['a', 'b']);
      expect(drawerSelectableIds(blocks), ['c', 'd', 'e']);
      expect(_ids(_blocks(pinned: pins, view: view, filter: DrawerFilter.running).single), ['a']);
      final byCreation = _blocks(
        pinned: pins,
        view: view.copyWith(sort: DrawerSort.created),
        created: {'a': _now.subtract(const Duration(days: 30))},
      );
      expect(_ids(byCreation.first), ['b', 'a']);
    });

    test('创建时间 sorts and groups by creation, falling back to activity', () {
      final blocks = _blocks(
        view: const DrawerView(loaded: true, sort: DrawerSort.created),
        created: {'a': _now.subtract(const Duration(days: 30)), 'e': _now.subtract(const Duration(minutes: 2))},
      );
      final order = [for (final b in blocks) ..._ids(b)];
      // e (made 2 min ago) before b (no time yet: its activity, 5 min ago).
      expect(order, ['e', 'b', 'c', 'd', 'a']);
      expect((blocks.first as DayBlock).day, SessionDay.today);
      expect((blocks.last as DayBlock).day, SessionDay.earlier);
    });

    test('全选 skips members of a collapsed folder', () {
      const view = DrawerView(
        loaded: true,
        folders: [
          DrawerFolder(id: 'f1', name: '工作', collapsed: true, sessionIds: ['b', 'c']),
        ],
      );
      expect(drawerSelectableIds(_blocks(view: view)), ['a', 'd', 'e']);
    });
  });

  group('DrawerView store', () {
    ProviderContainer container() {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      return c;
    }

    test('create, move, undo, collapse, reorder, delete and restore persist per host', () async {
      final c = container();
      final view = c.read(drawerViewProvider.notifier);
      await view.ready();
      final work = (await view.createFolder('  工作  ', tint: 2, sessionIds: ['a', 'b']))!;
      final read = await view.createFolder('阅读', emoji: '📚');
      var state = c.read(drawerViewProvider);
      expect(state.folders.map((f) => f.name), ['阅读', '工作']);
      expect(state.byId(work)!.tint, 2);
      expect(state.folderOf, {'a': work, 'b': work});

      final previous = await view.moveSessions(['b', 'c'], read);
      expect(previous, {'b': work, 'c': null});
      state = c.read(drawerViewProvider);
      expect(state.byId(read)!.sessionIds, ['b', 'c']);
      expect(state.byId(work)!.sessionIds, ['a']);
      await view.restoreAssignments(previous);
      state = c.read(drawerViewProvider);
      expect(state.byId(work)!.sessionIds.toSet(), {'a', 'b'});
      expect(state.byId(read)!.sessionIds, isEmpty);

      await view.toggleCollapsed(work);
      await view.reorderFolders(0, 1);
      state = c.read(drawerViewProvider);
      expect(state.folders.map((f) => f.id), [work, read]);
      expect(state.byId(work)!.collapsed, isTrue);

      final removed = await view.deleteFolder(work);
      expect(c.read(drawerViewProvider).folders.map((f) => f.id), [read]);
      // Filed elsewhere meanwhile: stays there.
      await view.moveSessions(['a'], read);
      await view.restoreFolder(removed!.$1, removed.$2);
      state = c.read(drawerViewProvider);
      expect(state.folders.map((f) => f.id), [work, read]);
      expect(state.byId(work)!.sessionIds, ['b']);

      await view.setSort(DrawerSort.created);
      final prefs = await SharedPreferences.getInstance();
      final stored = DrawerView.fromJson(jsonDecode(prefs.getString('drawer.view.local.local')!));
      expect(stored.sort, DrawerSort.created);
      expect(stored.folders.map((f) => f.name), ['工作', '阅读']);
      expect(stored.byId(read)!.emoji, '📚');

      // Another host starts empty; coming back finds the folders again.
      c.read(activeHostProvider.notifier).select(const HostRef.ssh('pc'));
      await c.read(drawerViewProvider.notifier).ready();
      expect(c.read(drawerViewProvider).folders, isEmpty);
      c.read(activeHostProvider.notifier).select(HostRef.local);
      await c.read(drawerViewProvider.notifier).ready();
      expect(c.read(drawerViewProvider).folders.map((f) => f.name), ['工作', '阅读']);
    });

    test('two rapid folder taps toggle from the state at each update', () async {
      final c = container();
      final view = c.read(drawerViewProvider.notifier);
      final id = (await view.createFolder('Work'))!;
      await Future.wait([view.toggleCollapsed(id), view.toggleCollapsed(id)]);
      expect(c.read(drawerViewProvider).byId(id)!.collapsed, isFalse);
    });

    test('overlapping moves and removals return the undo data of the change that landed', () async {
      final c = container();
      final view = c.read(drawerViewProvider.notifier);
      final a = (await view.createFolder('A'))!;
      final b = (await view.createFolder('B'))!;
      final moves = await Future.wait([
        view.moveSessions(['x'], a),
        view.moveSessions(['x'], b),
      ]);
      expect(moves.last['x'], a);
      await view.restoreAssignments(moves.last);
      expect(c.read(drawerViewProvider).folderOf['x'], a);
      final removed = await Future.wait([view.deleteFolder(a), view.deleteFolder(a)]);
      expect(removed.first?.$1.id, a);
      expect(removed.last, isNull);
    });

    test('a late title files once, respecting workspace rules, version groups and manual moves', () async {
      SessionSummary row(String id, String title) =>
          _s(id, _now).copyWith(projections: SessionProjections(1, {'title': title}));
      final registry = _Registry(_workspace([]));
      final sessions = _Sessions([
        row('old', '[Task] earlier'),
        row('later', ''),
        row('manual', '[Task] human choice'),
        row('other', 'My [Task]'),
        row('case', '[task] test'),
        row('parent', '[Task] versioned'),
      ]);
      final c = ProviderContainer.test(
        overrides: [
          readListIdentityProvider.overrideWithValue(null),
          readListLiveConnectionProvider.overrideWithValue(null),
          workspacesProvider.overrideWith(() => registry),
          sessionsProvider.overrideWith(() => sessions),
        ],
      );
      final view = c.read(drawerViewProvider.notifier);
      final filed = (await view.createFolder('Other', sessionIds: ['manual', 'branch']))!;
      final linked = (await view.createFolder('Linked'))!;
      final folder = (await view.createFolder('Tasks'))!;
      await c
          .read(replyVersionsProvider.notifier)
          .recordFork(
            HostRef.local,
            parentSessionId: 'parent',
            parentPromptSeq: 1,
            childSessionId: 'branch',
            childPromptSeq: 2,
          );
      c.listen(drawerWorkspaceFilingProvider, (_, _) {});
      await view.linkWorkspace(linked, _workspace([]));
      await _settle();
      await view.setTitlePrefix(folder, ' [Task] ');
      await _settle();
      DrawerFolder current() => c.read(drawerViewProvider).byId(folder)!;
      expect(current().sessionIds, ['old']);
      expect(c.read(drawerViewProvider).byId(filed)!.sessionIds, ['manual', 'branch']);

      registry.send(_workspace(['new']));
      sessions.set([row('later', '[Ta'), row('new', '[Task] new')]);
      await _settle();
      expect(current().sessionIds, ['old']);
      expect(c.read(drawerViewProvider).byId(linked)!.sessionIds, ['new']);
      sessions.set([row('later', '[Task]'), row('old', 'A new title')]);
      await _settle();
      expect(current().sessionIds, ['later', 'old']);
      await view.moveSessions(['later', 'manual'], null);
      await view.updateFolder(folder, name: 'Renamed');
      sessions.set([row('later', '[Task] final'), row('manual', '[Task] moved')]);
      await _settle();
      expect(current().sessionIds, ['old']);
      final restored = DrawerFolder.fromJson(jsonDecode(jsonEncode(current())))!;
      expect(restored.byTitle!.prefix, '[Task]');
      expect(restored.byTitle!.seen, containsAll(['manual', 'old', 'later', 'new', 'parent']));
      await view.setTitlePrefix(folder, '');
      expect(current().toJson(), isNot(contains('byTitle')));
      expect(current().sessionIds, ['old']);
    });

    test('undoing folder removal cannot reclaim a reassigned title rule', () async {
      final c = container();
      final view = c.read(drawerViewProvider.notifier);
      final folder = (await view.createFolder('First'))!;
      final other = (await view.createFolder('Other'))!;
      await view.setTitlePrefix(folder, 'Job ');
      final removed = (await view.deleteFolder(folder))!;
      await view.setTitlePrefix(other, 'Job');
      await view.restoreFolder(removed.$1, removed.$2);
      expect(c.read(drawerViewProvider).byId(folder)!.byTitle, isNull);
      expect(c.read(drawerViewProvider).byId(other)!.byTitle!.prefix, 'Job');
    });

    test('a linked folder waits for both lists and leaves existing and manually moved chats where they are', () async {
      final existing = _workspace(['a']);
      final registry = _Registry(existing);
      final sessions = _Sessions([_s('a', _now), _s('manual', _now)]);
      final c = ProviderContainer.test(
        overrides: [
          readListIdentityProvider.overrideWithValue(null),
          readListLiveConnectionProvider.overrideWithValue(null),
          workspacesProvider.overrideWith(() => registry),
          sessionsProvider.overrideWith(() => sessions),
        ],
      );
      final view = c.read(drawerViewProvider.notifier);
      final folder = (await view.createFolder('Linked', sessionIds: ['old']))!;
      final other = (await view.createFolder('Other', sessionIds: ['manual']))!;
      c.listen(drawerWorkspaceFilingProvider, (_, _) {});
      await view.linkWorkspace(folder, existing);
      await _settle();
      DrawerFolder linked() => c.read(drawerViewProvider).byId(folder)!;
      registry.send(_workspace(['a', 'b', 'manual']));
      await _settle();
      expect(linked().sessionIds, ['old']);
      sessions.set([_s('a', _now), _s('b', _now), _s('c', _now), _s('manual', _now)]);
      await _settle();
      expect(linked().sessionIds, ['b', 'old']);
      expect(c.read(drawerViewProvider).byId(other)!.sessionIds, ['manual']);

      await view.moveSessions(['b'], null);
      registry.send(_workspace(['c', 'a', 'b', 'manual']));
      await _settle();
      expect(linked().sessionIds, ['c', 'old']);
      final prefs = await SharedPreferences.getInstance();
      final stored = DrawerView.fromJson(jsonDecode(prefs.getString('drawer.view.local.local')!));
      expect(stored.byId(folder)!.autoFile!.seen, {'a', 'b', 'c', 'manual'});
      expect(stored.byId(folder)!.sessionIds, ['c', 'old']);
      await view.linkWorkspace(folder, null);
      expect(linked().toJson(), isNot(contains('autoFile')));
      expect(linked().sessionIds, ['c', 'old']);
    });

    test('workspace links collect offline arrivals and remain unique after undoing a folder deletion', () async {
      final initial = _workspace(['existing']);
      final c = ProviderContainer.test(
        overrides: [
          readListIdentityProvider.overrideWithValue(null),
          readListLiveConnectionProvider.overrideWithValue(null),
          workspacesProvider.overrideWith(() => _Registry(_workspace(['existing', 'new']))),
          sessionsProvider.overrideWith(() => _Sessions([_s('existing', _now), _s('new', _now)])),
        ],
      );
      final view = c.read(drawerViewProvider.notifier);
      final folder = (await view.createFolder('Linked'))!;
      final other = (await view.createFolder('Other'))!;
      await view.linkWorkspace(folder, initial);
      c.listen(drawerWorkspaceFilingProvider, (_, _) {});
      await _settle();
      final removed = (await view.deleteFolder(folder))!;
      expect(removed.$1.sessionIds, ['new']);
      await view.linkWorkspace(other, _workspace(['existing', 'new']));
      await view.restoreFolder(removed.$1, removed.$2);
      expect(c.read(drawerViewProvider).byId(folder)!.autoFile, isNull);
      expect(c.read(drawerViewProvider).byId(other)!.autoFile?.id, 'ws');
      expect(c.read(drawerViewProvider).folderOf['new'], folder);
    });

    test('only confirmed deletion removes seen ids from both filing rules', () async {
      const folder = DrawerFolder(
        id: 'f',
        name: 'Notes',
        collapsed: true,
        sessionIds: ['keep', 'move', 'delete'],
        autoFile: (id: 'ws', seen: {'keep', 'move', 'delete'}),
        byTitle: (prefix: 'Note', seen: {'keep', 'move', 'delete'}),
      );
      final c = container();
      final view = c.read(drawerViewProvider.notifier);
      await view.restoreFolder(folder, 0);
      await view.moveSessions(['move'], null);
      await view.forgetSessions({'delete'}, isCurrent: () => false);
      expect(c.read(drawerViewProvider).byId('f')!.byTitle!.seen, folder.byTitle!.seen);
      await view.forgetSessions({'delete'}, isCurrent: () => true);
      final persisted = container();
      await persisted.read(drawerViewProvider.notifier).ready();
      final restored = persisted.read(drawerViewProvider).byId('f')!;
      expect(restored.sessionIds, ['keep']);
      expect(restored.autoFile!.seen, {'keep', 'move'});
      expect(restored.byTitle!.seen, {'keep', 'move'});
      expect(restored.collapsed, isTrue);
    });

    test('pin moves preserve hidden sections, persist per host and forget deleted ids', () async {
      SharedPreferences.setMockInitialValues({'drawer.view.local.local': '{"pinOrder":["a","b","c"]}'});
      final c = container();
      await c.read(drawerViewProvider.notifier).swapPins(['a', 'c', 'd'], 0, 1);
      expect(c.read(drawerViewProvider).pinOrder, ['c', 'b', 'a', 'd']);
      c.read(activeHostProvider.notifier).select(const HostRef.ssh('pc'));
      await c.read(drawerViewProvider.notifier).ready();
      expect(c.read(drawerViewProvider).pinOrder, isEmpty);
      c.read(activeHostProvider.notifier).select(HostRef.local);
      await c.read(drawerViewProvider.notifier).ready();
      expect(c.read(drawerViewProvider).pinOrder, ['c', 'b', 'a', 'd']);
      await c.read(drawerViewProvider.notifier).forgetSessions({'c'}, isCurrent: () => true);
      expect(c.read(drawerViewProvider).pinOrder, ['b', 'a', 'd']);
      await c.read(drawerViewProvider.notifier).forgetMissing({'a', 'd'});
      expect(c.read(drawerViewProvider).pinOrder, ['a', 'd']);
    });

    test('an early collapse keeps the stored sort and persists for this host only', () async {
      SharedPreferences.setMockInitialValues({'drawer.view.local.local': '{"sort":"created"}'});
      final c = container();
      await c.read(drawerViewProvider.notifier).togglePinnedCollapsed();
      expect(c.read(drawerViewProvider).sort, DrawerSort.created);
      expect(c.read(drawerViewProvider).pinnedCollapsed, isTrue);
      c.read(activeHostProvider.notifier).select(const HostRef.ssh('pc'));
      await c.read(drawerViewProvider.notifier).ready();
      expect(c.read(drawerViewProvider).pinnedCollapsed, isFalse);
      c.read(activeHostProvider.notifier).select(HostRef.local);
      await c.read(drawerViewProvider.notifier).ready();
      expect(c.read(drawerViewProvider).pinnedCollapsed, isTrue);
      await c.read(drawerViewProvider.notifier).togglePinnedCollapsed();
      expect(c.read(drawerViewProvider).toJson(), isNot(contains('pinnedCollapsed')));
    });

    test('a damaged entry starts empty; forgetMissing prunes members', () async {
      SharedPreferences.setMockInitialValues({'drawer.view.local.local': '{"folders": [{"id": 1}, '});
      final c = container();
      final view = c.read(drawerViewProvider.notifier);
      await view.ready();
      expect(c.read(drawerViewProvider).loaded, isTrue);
      final id = await view.createFolder('工作', sessionIds: ['a', 'gone']);
      await view.forgetMissing({'a', 'b'});
      expect(c.read(drawerViewProvider).byId(id)!.sessionIds, ['a']);
    });

    test('selection: start, toggle, select all, end', () {
      final c = ProviderContainer(
        overrides: [
          activeAgentBackendProvider.overrideWithValue(null),
          readListIdentityProvider.overrideWithValue(null),
          readListLiveConnectionProvider.overrideWithValue(null),
        ],
      );
      addTearDown(c.dispose);
      final selection = c.read(drawerSelectionProvider.notifier);
      expect(c.read(drawerSelectionProvider), isNull);
      selection.start('a');
      selection.toggle('b');
      selection.toggle('a');
      expect(c.read(drawerSelectionProvider), {'b'});
      selection.setAll(['c', 'd']);
      expect(c.read(drawerSelectionProvider), {'c', 'd'});
      selection.end();
      expect(c.read(drawerSelectionProvider), isNull);
    });
  });

  group('pending', () {
    test('marks the top-level conversation once a request settles; clears on answer', () async {
      final events = StreamController<HostEvent>.broadcast();
      addTearDown(events.close);
      final pending = <HostEvent>[];
      final sessions = _Sessions([_s('root', _now)], [_s('root', _now), _s('child', _now, parent: 'root')]);
      final c = ProviderContainer(
        overrides: [
          pendingSourceProvider.overrideWithValue((events: events.stream, pending: () => pending)),
          pendingSettleProvider.overrideWithValue(const Duration(milliseconds: 20)),
          sessionsProvider.overrideWith(() => sessions),
        ],
      );
      addTearDown(c.dispose);
      c.listen(pendingInteractionsProvider, (_, _) {});
      await c.read(sessionsProvider.future);

      final approval = ApprovalRequestedEvent(
        const ApprovalRequest(eventId: 'e1', sessionId: 'child', toolName: 'bash'),
      );
      pending.add(approval);
      events.add(approval);
      await _settle();
      expect(c.read(pendingInteractionsProvider), isEmpty, reason: 'not before it settles');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(c.read(pendingInteractionsProvider), {'root': PendingKind.approval});

      final question = UserQuestionRequestedEvent(
        UserQuestionRequest.fromWaterfall('e2', 'root', {
          'questions': [
            {
              'id': 'q',
              'question': '执行这个计划？',
              'options': const [],
              'intent': {'kind': 'plan-review'},
            },
          ],
        }),
      );
      pending.add(question);
      events.add(question);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      // Approval outranks the plan review.
      expect(c.read(pendingInteractionsProvider), {'root': PendingKind.approval});

      pending.remove(approval);
      events.add(const HostRequestCancelledEvent('e1'));
      await _settle();
      expect(c.read(pendingInteractionsProvider), {'root': PendingKind.plan});

      pending.clear();
      events.add(const HostRequestCancelledEvent('e2'));
      await _settle();
      expect(c.read(pendingInteractionsProvider), isEmpty);
    });

    test('a request answered at once never shows', () async {
      final events = StreamController<HostEvent>.broadcast();
      addTearDown(events.close);
      final pending = <HostEvent>[];
      final c = ProviderContainer(
        overrides: [
          pendingSourceProvider.overrideWithValue((events: events.stream, pending: () => pending)),
          pendingSettleProvider.overrideWithValue(const Duration(milliseconds: 30)),
          sessionsProvider.overrideWith(() => _Sessions([_s('a', _now)])),
        ],
      );
      addTearDown(c.dispose);
      final seen = <Map<String, PendingKind>>[];
      c.listen(pendingInteractionsProvider, (_, next) => seen.add(next));
      final approval = ApprovalRequestedEvent(const ApprovalRequest(eventId: 'e1', sessionId: 'a', toolName: 'bash'));
      pending.add(approval);
      events.add(approval);
      await _settle();
      pending.clear();
      events.add(const HostRequestCancelledEvent('e1'));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(seen.where((m) => m.isNotEmpty), isEmpty);
    });
  });

  group('unread', () {
    test('what moved on since it was last seen, never the open one', () async {
      final t0 = _now.subtract(const Duration(hours: 1));
      final sessions = _Sessions([_s('a', t0), _s('b', t0.add(const Duration(minutes: 1)))]);
      final c = ProviderContainer(overrides: [sessionsProvider.overrideWith(() => sessions)]);
      addTearDown(c.dispose);
      c.listen(drawerSeenProvider, (_, _) {});
      c.listen(unreadSessionIdsProvider, (_, _) {});
      await c.read(sessionsProvider.future);
      await _settle();
      sessions.set([...sessions.visible]);
      await _settle();
      expect(c.read(drawerSeenProvider).baseline, isNotNull);
      expect(c.read(unreadSessionIdsProvider), isEmpty);

      // b answers while nobody looks.
      sessions.set([_s('a', t0), _s('b', t0.add(const Duration(minutes: 9)))]);
      await _settle();
      expect(c.read(unreadSessionIdsProvider), {'b'});

      // Open b: not unread; leave it for a: still seen.
      c.read(currentSessionProvider.notifier).select('b');
      await _settle();
      expect(c.read(unreadSessionIdsProvider), isEmpty);
      c.read(currentSessionProvider.notifier).select('a');
      await _settle();
      expect(c.read(unreadSessionIdsProvider), isEmpty);

      // A running turn is not unread; once it ends it is.
      sessions.set([_s('a', t0), _s('b', t0.add(const Duration(minutes: 12)), running: true)]);
      await _settle();
      expect(c.read(unreadSessionIdsProvider), isEmpty);
      sessions.set([_s('a', t0), _s('b', t0.add(const Duration(minutes: 15)))]);
      await _settle();
      expect(c.read(unreadSessionIdsProvider), {'b'});

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('drawer.seen.local.local'), contains('"b"'));
    });
  });

  group('creation times', () {
    for (final oldFails in [false, true]) {
      test('host switch drains queued creation times after old ${oldFails ? 'failure' : 'success'}', () async {
        final old = [Completer<DateTime?>(), Completer<DateTime?>()];
        final calls = <String>[];
        final newTimes = {'new-a': _now, 'new-b': _now.subtract(const Duration(days: 1))};
        final c = ProviderContainer(
          overrides: [
            sessionCreatedFetcherProvider.overrideWithValue((id) {
              calls.add(id);
              if (id == 'old-a') return old[0].future;
              if (id == 'old-b') return old[1].future;
              return Future.value(newTimes[id]);
            }),
          ],
        );
        addTearDown(c.dispose);
        c.listen(sessionCreatedProvider, (_, _) {});
        await _settle();
        c.read(sessionCreatedProvider.notifier).ensure(['old-a', 'old-b']);
        expect(calls, ['old-a', 'old-b']);

        final nextHost = HostRef.ssh('next-host');
        c.read(activeHostProvider.notifier).select(nextHost);
        await _settle();
        c.read(sessionCreatedProvider.notifier).ensure(newTimes.keys);
        expect(calls, ['old-a', 'old-b']);
        for (final pending in old) {
          if (oldFails) {
            pending.completeError(const DshClosedException('old host closed'));
          } else {
            pending.complete(_now.subtract(const Duration(days: 30)));
          }
        }
        await _settle();
        expect(calls, ['old-a', 'old-b', 'new-a', 'new-b']);
        expect(c.read(sessionCreatedProvider), newTimes);
      });
    }

    test('old host completion leaves the new host same-id request marked in flight', () async {
      final oldShared = Completer<DateTime?>();
      final oldOther = Completer<DateTime?>();
      final newShared = Completer<DateTime?>();
      var sharedCalls = 0;
      final c = ProviderContainer(
        overrides: [
          sessionCreatedFetcherProvider.overrideWithValue((id) {
            if (id == 'other') return oldOther.future;
            sharedCalls++;
            return sharedCalls == 1 ? oldShared.future : newShared.future;
          }),
        ],
      );
      addTearDown(c.dispose);
      c.listen(sessionCreatedProvider, (_, _) {});
      await _settle();
      c.read(sessionCreatedProvider.notifier).ensure(['shared', 'other']);
      c.read(activeHostProvider.notifier).select(HostRef.ssh('next-host'));
      await _settle();
      c.read(sessionCreatedProvider.notifier).ensure(['shared']);
      oldOther.complete(null);
      await _settle();
      expect(sharedCalls, 2);
      oldShared.complete(_now.subtract(const Duration(days: 30)));
      await _settle();
      expect(c.read(sessionCreatedProvider), isEmpty);
      c.read(sessionCreatedProvider.notifier).ensure(['shared']);
      expect(sharedCalls, 2);
      newShared.complete(_now);
      await _settle();
      expect(c.read(sessionCreatedProvider), {'shared': _now});
    });

    test('fetched once each, two at a time, kept per host', () async {
      final asked = <String>[];
      var inFlight = 0;
      var peak = 0;
      final c = ProviderContainer(
        overrides: [
          sessionCreatedFetcherProvider.overrideWithValue((id) async {
            asked.add(id);
            inFlight++;
            peak = inFlight > peak ? inFlight : peak;
            await Future<void>.delayed(const Duration(milliseconds: 5));
            inFlight--;
            if (id == 'bad') throw const DshRemoteException('session/not-found', 'gone');
            return DateTime.fromMillisecondsSinceEpoch(1000 * id.codeUnitAt(0));
          }),
        ],
      );
      addTearDown(c.dispose);
      c.listen(sessionCreatedProvider, (_, _) {});
      final created = c.read(sessionCreatedProvider.notifier);
      created.ensure(['a', 'b', 'c', 'bad']);
      created.ensure(['a', 'b']);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(asked.toSet(), {'a', 'b', 'c', 'bad'});
      expect(asked.length, 4);
      expect(peak, lessThanOrEqualTo(SessionCreatedController.parallel));
      expect(c.read(sessionCreatedProvider).keys.toSet(), {'a', 'b', 'c'});
      // A failure isn't retried in this run.
      created.ensure(['bad']);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(asked.where((id) => id == 'bad'), hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final prefs = await SharedPreferences.getInstance();
      expect(jsonDecode(prefs.getString('drawer.created.local.local')!), containsPair('a', 97000));
    });
  });
}

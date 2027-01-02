// Workspace state: following `workspace/follow`, the registry mutations, the
// phone's per-host view (selection, pins, groups, recent folders), the list
// sections, new conversations landing in the selected workspace, and the
// display text.

import 'dart:convert';

import 'package:dsh_app/runtime/container_paths.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/workspace/directory_picker.dart';
import 'package:dsh_app/ui/workspace/workspace_format.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart' show FakeRuntime, FakeSettings;
import 'support.dart';

Workspace _w(String id, String title, {String? path}) =>
    Workspace(workspaceId: id, path: path ?? '/root/$title', title: title, sessionIds: const []);

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  ProviderContainer containerFor(FakeWorkspaceHost host, {bool local = true}) {
    final conn = workspaceHost(host, local: local);
    final container = ProviderContainer(
      overrides: [
        activeConnectionProvider.overrideWithValue(AsyncData(conn)),
        localRuntimeProvider.overrideWith(() => FakeRuntime(const LocalRuntimeState(loaded: true))),
        settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  group('following the host', () {
    test('baseline, then upsert / order / remove / pinned frames', () async {
      final host = FakeWorkspaceHost(folders: ['/root/a', '/root/b']);
      host.seedWorkspace('/root/a');
      final container = containerFor(host);
      final sub = container.listen(workspacesProvider, (_, _) {});
      addTearDown(sub.close);
      expect(container.read(workspacesProvider).status, WorkspacesStatus.loading);
      await _settle();
      var state = container.read(workspacesProvider);
      expect(state.ready, isTrue);
      expect([for (final w in state.workspaces) w.title], ['a']);

      // A workspace added elsewhere goes to the front.
      final b = host.seedWorkspace('/root/b');
      host.push({'type': 'upsert', 'workspace': b});
      host.push({
        'type': 'order',
        'workspaceIds': [for (final w in host.workspaces) w['workspaceId']],
      });
      await _settle();
      expect([for (final w in container.read(workspacesProvider).workspaces) w.title], ['b', 'a']);

      host.push({
        'type': 'pinned',
        'pinnedSessionIds': ['s1'],
      });
      host.push({'type': 'remove', 'workspaceId': b['workspaceId']});
      await _settle();
      state = container.read(workspacesProvider);
      expect([for (final w in state.workspaces) w.title], ['a']);
      expect(state.pinnedSessionIds, ['s1']);

      // A late upsert never brings a removed workspace back.
      host.push({'type': 'upsert', 'workspace': b});
      await _settle();
      expect(container.read(workspacesProvider).workspaces, hasLength(1));
    });

    test('a replace frame swaps the whole state', () async {
      final host = FakeWorkspaceHost();
      host.seedWorkspace('/root/a');
      final container = containerFor(host);
      container.listen(workspacesProvider, (_, _) {});
      await _settle();
      host.push({
        'type': 'replace',
        'value': {
          'items': [
            {'workspaceId': 'ws-x', 'path': '/srv/x', 'title': 'x', 'sessionIds': <Object?>[]},
          ],
          'archivedSessionIds': <Object?>[],
          'pinnedSessionIds': ['s9'],
        },
      });
      await _settle();
      final state = container.read(workspacesProvider);
      expect([for (final w in state.workspaces) w.workspaceId], ['ws-x']);
      expect(state.pinnedSessionIds, ['s9']);
    });

    test('offline without a connection', () {
      final container = ProviderContainer(
        overrides: [activeConnectionProvider.overrideWithValue(const AsyncData(null))],
      );
      addTearDown(container.dispose);
      expect(container.read(workspacesProvider).status, WorkspacesStatus.offline);
    });
  });

  group('mutations', () {
    test('add, rename (and its conflict), remove; removal forgets the phone-side view', () async {
      final host = FakeWorkspaceHost(folders: ['/root/code/app', '/root/code/site']);
      final container = containerFor(host);
      container.listen(workspacesProvider, (_, _) {});
      container.listen(workspacePrefsProvider, (_, _) {});
      await _settle();
      final notifier = container.read(workspacesProvider.notifier);

      final app = await notifier.add('/root/code/app');
      final site = await notifier.add('/root/code/site');
      expect(host.argsOf('workspace/create').first, {
        'request': {'path': '/root/code/app'},
      });
      await _settle();
      expect([for (final w in container.read(workspacesProvider).workspaces) w.title], ['site', 'app']);

      await notifier.rename(app.workspaceId, '应用');
      await _settle();
      expect(container.read(workspacesProvider).byId(app.workspaceId)!.title, '应用');
      await expectLater(
        notifier.rename(site.workspaceId, '应用'),
        throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', WorkspaceErrors.nameConflict)),
      );

      final prefs = container.read(workspacePrefsProvider.notifier);
      await prefs.select(app.workspaceId);
      await prefs.setPinned(app.workspaceId, true);
      await prefs.setGroup(app.workspaceId, '工作');
      expect(container.read(selectedWorkspaceProvider)?.workspaceId, app.workspaceId);

      await notifier.remove(app.workspaceId);
      await _settle();
      expect(container.read(workspacesProvider).byId(app.workspaceId), isNull);
      final view = container.read(workspacePrefsProvider);
      expect(view.selected, isNull);
      expect(view.pinned, isEmpty);
      expect(view.groups, isEmpty);
      expect(container.read(selectedWorkspaceProvider), isNull);
    });

    test('adding a missing folder fails with workspace/invalid-path', () async {
      final host = FakeWorkspaceHost();
      final container = containerFor(host);
      container.listen(workspacesProvider, (_, _) {});
      await _settle();
      await expectLater(
        container.read(workspacesProvider.notifier).add('/root/nope'),
        throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', WorkspaceErrors.invalidPath)),
      );
    });

    test('pinning a conversation updates the pin set', () async {
      final host = FakeWorkspaceHost();
      final container = containerFor(host);
      container.listen(workspacesProvider, (_, _) {});
      await _settle();
      await container.read(workspacesProvider.notifier).pinSession('s1');
      expect(container.read(workspacesProvider).pinnedSessionIds, ['s1']);
      await container.read(workspacesProvider.notifier).unpinSession('s1');
      expect(container.read(workspacesProvider).pinnedSessionIds, isEmpty);
    });
  });

  group('new conversations', () {
    test('creating an SSH chat leaves the phone runtime and permission preset alone', () async {
      final host = FakeWorkspaceHost();
      final container = containerFor(host, local: false);
      await container.read(settingsProvider.notifier).setAutoApproveCommands(true);

      await container.read(sessionsProvider.notifier).create();

      expect(host.argsOf('session/create'), hasLength(1));
      expect(host.argsOf('commands/execute'), isEmpty);
      expect(container.exists(localRuntimeProvider), isFalse);
    });

    test('start in the selected workspace, else in the default folder', () async {
      final host = FakeWorkspaceHost(folders: ['/root/code/app']);
      final ws = host.seedWorkspace('/root/code/app');
      final container = containerFor(host);
      container.listen(workspacesProvider, (_, _) {});
      container.listen(sessionsProvider, (_, _) {});
      await _settle();

      await container.read(sessionsProvider.notifier).create();
      expect(host.argsOf('session/create').last, {
        'request': {'cwd': localWorkspaceDir},
      });

      await container.read(workspacePrefsProvider.notifier).select(ws['workspaceId'] as String);
      await container.read(sessionsProvider.notifier).create();
      expect(host.argsOf('session/create').last, {
        'request': {'workspaceId': ws['workspaceId']},
      });
      await _settle();
      expect(container.read(workspacesProvider).workspaces.single.sessionIds, hasLength(1));
    });

    test('a Host default gone with its plugin (#3685) starts the chat in the offered preset', () async {
      final host = FakeWorkspaceHost()
        ..presets = [
          {'id': 'standard'},
          {'id': 'broken', 'broken': 'missing plugin'},
          {'id': 'minimal'},
        ]
        ..defaultPreset = 'ops-ptc';
      final client = DshClient.withCarrier(host);
      final fallbacks = <(String?, String)>[];
      final created = await createSessionInWorkspace(
        client,
        null,
        cwd: '/root/workspace',
        onPresetFallback: (missing, used) => fallbacks.add((missing, used)),
      );
      expect(created.sessionId, isNotEmpty);
      expect(
        [for (final a in host.argsOf('session/create')) a['request']],
        [
          {'cwd': '/root/workspace'},
          {'cwd': '/root/workspace', 'agentPreset': 'standard'},
        ],
      );
      expect(fallbacks, [('ops-ptc', 'standard')]);

      // No default at all: the same, with nothing to name as missing.
      host.defaultPreset = null;
      await createSessionInWorkspace(
        client,
        null,
        cwd: '/root/workspace',
        onPresetFallback: (missing, used) => fallbacks.add((missing, used)),
      );
      expect(fallbacks.last, (null, 'standard'));
      host.defaultPreset = 'ops-ptc';

      // A preset that loads is asked for by name and never retried; with
      // nothing left that loads, the Host's own error stands.
      host.calls.clear();
      await createSessionInWorkspace(client, null, cwd: '/root/workspace', agentPreset: 'minimal');
      expect(host.argsOf('session/create'), hasLength(1));
      host.presets = [
        {'id': 'broken', 'broken': 'missing plugin'},
      ];
      await expectLater(
        createSessionInWorkspace(client, null, cwd: '/root/workspace'),
        throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'agent-preset/not-found')),
      );
    });

    test('a workspace removed meanwhile falls back to the default folder', () async {
      final host = FakeWorkspaceHost();
      final client = DshClient.withCarrier(host);
      await createSessionInWorkspace(client, 'ws-gone', cwd: '/root/workspace');
      expect(
        [for (final a in host.argsOf('session/create')) a['request']],
        [
          {'workspaceId': 'ws-gone'},
          {'cwd': '/root/workspace'},
        ],
      );
    });
  });

  group('the phone-side view', () {
    test('is stored per host and survives a restart', () async {
      final host = FakeWorkspaceHost();
      var container = containerFor(host);
      final prefs = container.read(workspacePrefsProvider.notifier);
      expect(await prefs.selection(), isNull);
      await prefs.select('ws-1');
      await prefs.setPinned('ws-2', true);
      await prefs.setGroup('ws-1', ' 工作 ');
      for (final f in ['/a', '/b', '/c', '/d', '/a', '/e']) {
        await prefs.remember(f);
      }
      final stored = (await SharedPreferences.getInstance()).getString(WorkspacePrefsController.keyFor(HostRef.local));
      expect(jsonDecode(stored!), {
        'selected': 'ws-1',
        'pinned': ['ws-2'],
        'groups': {'ws-1': '工作'},
        'recent': ['/e', '/a', '/d', '/c'],
      });

      container = containerFor(host);
      expect(await container.read(workspacePrefsProvider.notifier).selection(), 'ws-1');
      expect(container.read(workspacePrefsProvider).groups, {'ws-1': '工作'});
    });

    test('only explicit parents nest, including same-name children and literal slashes', () {
      final ws = [
        for (final id in ['1', '2', '3', '4', '5', '6']) _w(id, id),
      ];
      final prefs = WorkspacePrefs.fromJson({
        'pinned': ['3'],
        'groups': {'1': 'Docs', '2': 'Docs', '3': 'A', '4': 'A/Docs', '6': 'Docs'},
        'groupParents': {
          '1': ['A'],
          '2': ['B'],
          '6': ['A'],
        },
        'groupOrder': ['6', '1'],
      });
      final sections = workspaceSections(ws, prefs);
      expect(
        [for (final s in sections) s.group?.label ?? s.title],
        ['置顶', 'A', 'A › Docs', 'B', 'B › Docs', 'A/Docs', '其他'],
      );
      expect([for (final s in sections) s.items.map((w) => w.title).join()], ['3', '', '61', '', '2', '4', '5']);
      expect(prefs.groupFor('1')!.key, isNot(prefs.groupFor('2')!.key));
      expect(prefs.groupFor('1')!.key, isNot(prefs.groupFor('4')!.key));
    });

    test('subgroups, order and collapse survive restart and clear on reassignment', () async {
      final host = FakeWorkspaceHost();
      final prefs = containerFor(host).read(workspacePrefsProvider.notifier);
      await prefs.setGroup('a', 'QA', parents: ['Team/External']);
      await prefs.setGroup('b', 'QA', parents: ['Team/External']);
      await prefs.orderGroup(['b', 'a']);
      await prefs.toggleGroup(const WorkspaceGroup('Team/External'));
      final restarted = containerFor(host);
      final controller = restarted.read(workspacePrefsProvider.notifier);
      await controller.selection();
      final view = restarted.read(workspacePrefsProvider);
      expect(view.groupFor('b')!.path, ['Team/External', 'QA']);
      expect(view.groupOrder, ['b', 'a']);
      expect(view.collapsedGroups, {'["Team/External"]'});
      await controller.setGroup('a', 'Notes');
      await controller.forget('b');
      final latest = restarted.read(workspacePrefsProvider);
      expect(latest.groupParents, isEmpty);
      expect(latest.groups, {'a': 'Notes'});
      expect(latest.groupOrder, isEmpty);
      expect(latest.collapsedGroups, isEmpty);
    });

    test('reordering keeps pinned places and never imports rank from a different group', () async {
      final container = containerFor(FakeWorkspaceHost());
      final prefs = container.read(workspacePrefsProvider.notifier);
      for (final id in ['a', 'b', 'c', 'd', 'e']) {
        await prefs.setGroup(id, ['d', 'e'].contains(id) ? 'Other' : 'Group');
      }
      await prefs.orderGroup(['a', 'b', 'c']);
      await prefs.orderGroup(['e', 'd']);
      await prefs.setPinned('b', true);
      await prefs.orderGroup(['c', 'a']);
      await prefs.setPinned('b', false);
      await prefs.setGroup('c', 'Group');
      expect(container.read(workspacePrefsProvider).groupOrder, ['c', 'b', 'a', 'e', 'd']);
      await prefs.setGroup('c', 'Other');
      final ws = [
        for (final id in ['a', 'b', 'd', 'e', 'c']) _w(id, id),
      ];
      final groups = workspaceSections(ws, container.read(workspacePrefsProvider));
      expect([for (final g in groups) g.items.map((w) => w.title).join()], ['ba', 'edc']);
    });

    test('relocating local ids keeps each leaf and its own parents together', () async {
      const native = MethodChannel('dsh/runtime');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        native,
        (call) async => {
          'workspaceAliases': {'a': 'b', 'c': 'd'},
        },
      );
      addTearDown(() async {
        messenger.setMockMethodCallHandler(native, null);
        await ContainerPaths.refresh();
      });
      final container = containerFor(FakeWorkspaceHost());
      final controller = container.read(workspacePrefsProvider.notifier);
      await controller.setGroup('a', 'old', parents: ['Old']);
      await controller.setGroup('b', 'kept');
      await controller.setGroup('c', 'QA', parents: ['Release']);
      await controller.orderGroup(['c', 'a', 'b']);
      await controller.relocate(await ContainerPaths.refresh());
      final view = container.read(workspacePrefsProvider);
      expect(view.groups, {'b': 'kept', 'd': 'QA'});
      expect(view.groupParents, {
        'd': ['Release'],
      });
      expect(view.groupOrder, ['d', 'b']);
    });

    test('sections: pinned, then groups in list order, then the rest', () {
      final ws = [_w('1', 'a'), _w('2', 'b'), _w('3', 'c'), _w('4', 'd'), _w('5', 'e')];
      const prefs = WorkspacePrefs(loaded: true, pinned: ['4'], groups: {'3': '个人', '1': '工作', '5': '工作', '4': '工作'});
      final sections = workspaceSections(ws, prefs);
      expect([for (final s in sections) s.title], ['置顶', '工作', '个人', '其他']);
      expect([for (final s in sections) s.items.map((w) => w.title).join()], ['d', 'ae', 'c', 'b']);
      // No pins or groups: one untitled block.
      final plain = workspaceSections(ws, const WorkspacePrefs(loaded: true));
      expect(plain.single.title, isNull);
      expect(plain.single.items, hasLength(5));
    });
  });

  group('text', () {
    test('titles: stored, the first-use default, else the folder', () {
      expect(workspaceTitle(_w('1', 'dsh-app')), 'dsh-app');
      expect(workspaceTitle(_w('1', 'default-workspace')), '默认工作区');
      expect(workspaceTitle(_w('1', '', path: '/srv/site')), 'site');
    });

    test('paths: phone storage, home, elsewhere', () {
      expect(displayPath('/sdcard', local: true), '手机存储');
      expect(displayPath('/sdcard/Documents/notes', local: true), '手机存储/Documents/notes');
      expect(displayPath('/root', local: true), '~');
      expect(displayPath('/root/workspace', local: true), '~/workspace');
      expect(displayPath('/rootfs', local: true), '/rootfs');
      expect(displayPath('/home/u/code', local: false, home: '/home/u'), '~/code');
      expect(displayPath('/sdcard/x', local: false), '/sdcard/x');
      expect(parentFolder('/root/code/app'), '/root/code');
      expect(parentFolder('/root'), '/');
      expect(parentFolder('/'), isNull);
      expect(parentFolder('D:/project'), 'D:/');
      expect(parentFolder('D:/'), isNull);
      expect(parentFolder(r'C:\Users\me\app'), r'C:\Users\me');
      expect(folderName(r'D:\work'), 'work');
      expect(folderName(r'D:\'), r'D:\');
      expect(folderNameProblem(r'parent\child'), isNotNull);
      expect(folderNameProblem(''), isNotNull);
      expect(folderNameProblem('a/b'), isNotNull);
      expect(folderNameProblem('..'), isNotNull);
      expect(folderNameProblem('新项目'), isNull);
    });

    test('breadcrumbs start at 手机存储 / 主目录 / 根目录', () {
      DirectoryLevel level(String path, {String home = '/root'}) {
        var at = '';
        return DirectoryLevel(
          path: path,
          home: home,
          crumbs: [
            const DirectoryEntry(name: '/', path: '/'),
            for (final p in path.split('/').where((p) => p.isNotEmpty)) DirectoryEntry(name: p, path: at = '$at/$p'),
          ],
          entries: const [],
        );
      }

      expect([for (final c in displayCrumbs(level('/sdcard/Download'), local: true)) c.label], ['手机存储', 'Download']);
      expect([for (final c in displayCrumbs(level('/root/code'), local: true)) c.label], ['主目录', 'code']);
      expect([for (final c in displayCrumbs(level('/srv/www'), local: true)) c.label], ['根目录', 'srv', 'www']);
      expect([for (final c in displayCrumbs(level('/sdcard/x'), local: false)) c.label], ['根目录', 'sdcard', 'x']);
      expect(levelTitle(level('/root'), local: true), '主目录');
    });

    test('errors are one short line', () {
      expect(workspaceErrorText(const DshRemoteException(WorkspaceErrors.nameConflict, 'x')), '已有同名的工作区');
      expect(workspaceErrorText(const DshRemoteException(WorkspaceErrors.exists, 'x')), '已经有同名的文件夹');
      expect(workspaceErrorText(const DshRemoteException('ALREADY_EXISTS', 'x')), '已经有同名的文件夹');
      expect(workspaceErrorText(const DshRemoteException('DIRECTORY_CREATE_FAILED', 'x')), '没能新建文件夹');
      expect(workspaceErrorText(const DshTransportException('down')), '没能连上引擎');
      expect(workspaceErrorText(StateError('x'), fallback: '没能添加工作区'), '没能添加工作区');
    });
  });

  group('recentWorkspace', () {
    final at = DateTime.utc(2026, 11, 5);
    SessionSummary session(String id, Duration ago) =>
        SessionSummary(sessionId: id, updatedAt: at.subtract(ago), running: false, blank: false, agentAvailable: true);
    Workspace workspace(String id, {List<String> sessions = const [], DateTime? createdAt}) =>
        Workspace(workspaceId: id, path: '/$id', title: id, sessionIds: sessions, createdAt: createdAt);

    test('the one whose conversation moved last', () {
      final recent = recentWorkspace(
        [
          workspace('old', sessions: ['a', 'b']),
          workspace('new', sessions: ['c']),
        ],
        [
          session('a', const Duration(days: 3)),
          session('b', const Duration(days: 2)),
          session('c', const Duration(hours: 1)),
        ],
      );
      expect(recent?.workspaceId, 'new');
    });

    test('a workspace with no known conversation counts from its creation', () {
      final recent = recentWorkspace(
        [
          workspace('used', sessions: ['a']),
          workspace('fresh', sessions: ['gone'], createdAt: at),
        ],
        [session('a', const Duration(days: 1))],
      );
      expect(recent?.workspaceId, 'fresh');
    });

    test('nothing to tell them apart: the first on the list; none: null', () {
      expect(recentWorkspace([workspace('a'), workspace('b')], const [])?.workspaceId, 'a');
      expect(recentWorkspace(const [], const []), isNull);
    });
  });
}

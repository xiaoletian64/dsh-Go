// Workspace flows against the in-memory host: the drawer's switcher filters
// the list and pins conversations, 「添加工作区」 walks the folder picker
// (browse, new folder, add), the management page renames, pins, groups and
// removes, and remote hosts only get what their carrier serves.

import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/common/breadcrumb_row.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_app/ui/common/search_capsule.dart';
import 'package:dsh_app/ui/shell/drawer/agent_session_list.dart';
import 'package:dsh_app/ui/shell/home_shell.dart';
import 'package:dsh_app/ui/shell/sessions_drawer.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_app/ui/workspace/directory_picker.dart';
import 'package:dsh_app/ui/workspace/workspace_actions.dart';
import 'package:dsh_app/ui/workspace/workspace_switcher.dart';
import 'package:dsh_app/ui/workspace/workspaces_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import 'support.dart';

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
}

Future<ProviderContainer> _pump(WidgetTester tester, Widget home, List<Override> overrides) async {
  usePhoneSurface(tester);
  await tester.pumpWidget(goldenApp(home: home, brightness: Brightness.light, overrides: overrides));
  await _settle(tester);
  return ProviderScope.containerOf(tester.element(find.byType(home.runtimeType).first));
}

/// A registry whose first baseline arrives only when the test says so.
class _LateWorkspaces extends WorkspacesController {
  @override
  WorkspacesState build() => const WorkspacesState(status: WorkspacesStatus.loading);

  void arrive(FakeWorkspaceHost host) => state = WorkspacesState(
    status: WorkspacesStatus.ready,
    workspaces: host.workspaces.map(Workspace.fromJson).toList(),
  );
}

class _FakeSystemDirectoryPicker extends FilePickerPlatform {
  final List<Completer<String?>> pending = [];
  final List<String?> queue = [];
  final List<({String? title, String? initialDirectory})> calls = [];

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    calls.add((title: dialogTitle, initialDirectory: initialDirectory));
    if (pending.isNotEmpty) return pending.removeAt(0).future;
    return queue.isEmpty ? null : queue.removeAt(0);
  }
}

_FakeSystemDirectoryPicker _installFakeSystemPicker() {
  final original = FilePickerPlatform.instance;
  final picker = _FakeSystemDirectoryPicker();
  FilePickerPlatform.instance = picker;
  addTearDown(() => FilePickerPlatform.instance = original);
  return picker;
}

class _FixedHost extends ActiveHostController {
  _FixedHost(this.host);
  final HostRef host;
  @override
  HostRef build() => host;
}

class _RemoteHost extends ActiveHostController {
  _RemoteHost(this.id);
  final String id;
  @override
  HostRef build() => HostRef.ssh(id);
}

/// The real phone-side view (shared preferences), starting empty.
List<Override> _live(FakeWorkspaceHost host) => workspaceOverrides(host, livePrefs: true);

Finder _tileTitles() => find.descendant(of: find.byType(SessionTile), matching: find.byType(Text));

List<String> _titles(WidgetTester tester) => [for (final t in tester.widgetList<Text>(_tileTitles())) t.data!];

Future<void> _openSwitcher(WidgetTester tester) async {
  await tester.tap(find.descendant(of: find.byType(WorkspaceSwitcher), matching: find.byType(InkWell)));
  await _settle(tester);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('drawer', () {
    testWidgets('phone project view groups and collapses rows, then returns to all chats', (tester) async {
      final container = await _pump(
        tester,
        HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
        _live(sampleWorkspaceHost()),
      );
      await _openSwitcher(tester);
      await tester.tap(find.text('项目'));
      await _settle(tester);
      expect(container.read(workspacePrefsProvider).byProject, isTrue);
      expect(find.text('其他对话'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('project-header-ws-1')));
      await _settle(tester);
      expect(container.read(workspacePrefsProvider).collapsed, {'ws-1'});
      expect(_titles(tester), contains('写一篇 proot 入门'));
      await _openSwitcher(tester);
      await tester.tap(find.text('全部对话'));
      await _settle(tester);
      expect(container.read(workspacePrefsProvider).byProject, isFalse);
      expect(_titles(tester), hasLength(6));
    });

    testWidgets('project tree follows registered parents and can switch back to flat projects', (tester) async {
      final host = FakeWorkspaceHost()
        ..seedWorkspace('/work', title: 'Root')
        ..seedWorkspace('/work/app', title: 'App')
        ..seedWorkspace('/work/app/docs/', title: 'Docs', sessionIds: ['guide'])
        ..seedWorkspace('/work/apple', title: 'Apple', sessionIds: ['fruit'])
        ..seedSession('guide', 'Nested guide', sampleNow)
        ..seedSession('fruit', 'Sibling fruit', sampleNow);
      final app = await _pump(
        tester,
        HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
        _live(host),
      );
      await _openSwitcher(tester);
      await tester.tap(find.text('项目树'));
      await _settle(tester);
      expect(tester.getTopLeft(find.text('Root')).dy, lessThan(tester.getTopLeft(find.text('App')).dy));
      expect(tester.getTopLeft(find.text('Docs')).dx, greaterThan(tester.getTopLeft(find.text('App')).dx));
      expect(
        tester.getTopLeft(find.text('Nested guide')).dx,
        greaterThan(tester.getTopLeft(find.text('Sibling fruit')).dx),
      );
      await tester.tap(find.byKey(const ValueKey('project-header-ws-2')));
      await _settle(tester);
      expect(find.text('Docs'), findsNothing);
      expect(_titles(tester), ['Sibling fruit']);
      await tester.tap(find.byKey(const ValueKey('project-header-ws-1')));
      await _settle(tester);
      expect(find.text('Apple'), findsNothing);
      expect(_titles(tester), isEmpty);
      await tester.tap(find.byKey(const ValueKey('project-header-ws-1')));
      await _settle(tester);
      expect(_titles(tester), ['Sibling fruit'], reason: 'keep the previous child collapse');
      final prefs = WorkspacePrefs.fromJson(app.read(workspacePrefsProvider).toJson());
      expect(prefs.toJson()['nestedProjects'], isTrue);
      await _openSwitcher(tester);
      await tester.tap(find.text('项目'));
      await _settle(tester);
      expect(_titles(tester), contains('Nested guide'));
      expect(app.read(workspacePrefsProvider).byProject, isTrue);
    });

    testWidgets('a pinned workspace and a manual group keep Manage visible on a phone', (tester) async {
      await _pump(
        tester,
        HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
        workspaceOverrides(sampleWorkspaceHost()),
      );
      await _openSwitcher(tester);
      expect(find.text('管理工作区').hitTestable(), findsOneWidget);
    });

    testWidgets('the switcher filters the list; 全部对话 shows everything again', (tester) async {
      final host = sampleWorkspaceHost();
      final container = await _pump(
        tester,
        HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
        _live(host),
      );
      expect(find.text('全部对话'), findsOneWidget);
      expect(_titles(tester), hasLength(6));

      await _openSwitcher(tester);
      expect(find.text('工作区'), findsOneWidget);
      expect(find.descendant(of: find.byType(WorkspaceSheet), matching: find.byType(SearchCapsule)), findsNothing);
      await tester.tap(find.text('博客'));
      await _settle(tester);
      expect(_titles(tester), ['写一篇 proot 入门']);
      expect(container.read(workspacePrefsProvider).selected, 'ws-2');

      // New conversations now start there.
      await container.read(sessionsProvider.notifier).create();
      expect(host.argsOf('session/create').last, {
        'request': {'workspaceId': 'ws-2'},
      });

      // An empty workspace says so.
      await _openSwitcher(tester);
      await tester.tap(find.text('notes'));
      await _settle(tester);
      expect(find.text('这里还没有对话'), findsOneWidget);

      await _openSwitcher(tester);
      await tester.tap(find.text('全部对话').last);
      await _settle(tester);
      expect(_titles(tester), hasLength(6));
      expect(container.read(workspacePrefsProvider).selected, isNull);
    });

    testWidgets('switcher searches locally by title, both paths and group without reordering', (tester) async {
      final host = sampleWorkspaceHost()
        ..seedWorkspace('/sdcard/Documents/site', title: 'Launch Pad')
        ..seedWorkspace('/root/archive');
      const prefs = WorkspacePrefs(
        loaded: true,
        pinned: ['ws-3'],
        groups: {'ws-5': 'Studio', 'ws-4': 'Web', 'ws-3': 'Studio', 'ws-2': 'Studio'},
      );
      final container = await _pump(
        tester,
        Scaffold(body: WorkspaceSwitcher(onManage: () {})),
        workspaceOverrides(host, prefs: prefs),
      );
      await _openSwitcher(tester);
      final search = find.byType(SearchCapsule);
      expect(search, findsOneWidget);
      expect(tester.testTextInput.isVisible, isFalse);
      final calls = host.calls.length;

      Future<void> check(String query, List<String> expected) async {
        await tester.enterText(search, query);
        await tester.pump();
        final rows = tester.widgetList<ListPageRow>(find.byType(ListPageRow));
        expect(rows.where((row) => row.subtitle != null).map((row) => row.title), expected, reason: query);
      }

      await check('  pAD  ', ['Launch Pad']);
      expect(find.text('Studio'), findsNothing);
      await check('   ', ['dsh-app', 'archive', '博客', 'Launch Pad', 'notes']);
      await check('STUdio', ['dsh-app', 'archive', '博客']);
      expect(find.text('置顶'), findsOneWidget);
      expect(find.text('4'), findsOneWidget);
      expect(find.text('Studio'), findsOneWidget);
      expect(find.text('其他'), findsNothing);
      // Studio stays ahead of Web even though the first Studio row no longer matches.
      await check('/SDCARD/doc', ['博客', 'Launch Pad']);
      await check('手机存储/DOC', ['博客', 'Launch Pad']);
      expect(host.calls, hasLength(calls));
      await tester.tap(find.text('博客'));
      await _settle(tester);
      expect(container.read(workspacePrefsProvider).selected, 'ws-2');
      expect(find.byType(WorkspaceSheet), findsNothing);
    });

    testWidgets('switcher can find a workspace inside a closed group by any parent', (tester) async {
      final host = sampleWorkspaceHost()
        ..seedWorkspace('/root/code/site')
        ..seedWorkspace('/root/code/tools');
      final prefs = WorkspacePrefs.fromJson({
        'groups': {'ws-1': 'Child'},
        'groupParents': {
          'ws-1': ['Studio/Core'],
        },
        'collapsedGroups': ['["Studio/Core"]'],
      });
      await _pump(tester, Scaffold(body: WorkspaceSwitcher(onManage: () {})), workspaceOverrides(host, prefs: prefs));
      await _openSwitcher(tester);
      expect(find.text('Studio/Core'), findsOneWidget);
      expect(find.widgetWithText(ListPageRow, 'notes'), findsNothing);
      for (final query in ['studio', 'child', 'notes']) {
        await tester.enterText(find.byType(SearchCapsule), query);
        await tester.pump();
        expect(find.text('Studio/Core › Child'), findsOneWidget);
        expect(find.widgetWithText(ListPageRow, 'notes'), findsOneWidget);
      }
      await tester.enterText(find.byType(SearchCapsule), '');
      await tester.pump();
      expect(find.widgetWithText(ListPageRow, 'notes'), findsNothing);
      await tester.tap(find.text('Studio/Core'));
      await _settle(tester);
      expect(find.widgetWithText(ListPageRow, 'notes'), findsOneWidget);
    });

    testWidgets('switcher clears a miss above the keyboard and still opens management', (tester) async {
      final host = sampleWorkspaceHost()
        ..seedWorkspace('/root/code/site')
        ..seedWorkspace('/root/code/tools');
      var managed = false;
      await _pump(tester, Scaffold(body: WorkspaceSwitcher(onManage: () => managed = true)), _live(host));
      await _openSwitcher(tester);
      await tester.enterText(find.byType(SearchCapsule), 'no-such-project');
      tester.view.viewInsets = const FakeViewPadding(bottom: 640);
      await _settle(tester);
      expect(find.text('没有找到'), findsOneWidget);
      expect(find.text('notes'), findsNothing);
      expect(find.text('添加工作区'), findsOneWidget);
      final view = tester.view;
      final keyboardTop = (view.physicalSize.height - view.viewInsets.bottom) / view.devicePixelRatio;
      final scroll = find.descendant(of: find.byType(WorkspaceSheet), matching: find.byType(SingleChildScrollView));
      expect(tester.getBottomRight(scroll).dy, lessThanOrEqualTo(keyboardTop));

      await tester.tap(find.byIcon(AppIcons.clear));
      await _settle(tester);
      expect(find.text('没有找到'), findsNothing);
      expect(find.text('notes'), findsOneWidget);
      expect(find.widgetWithText(ListPageRow, '全部对话'), findsOneWidget);
      await tester.ensureVisible(find.text('管理工作区'));
      await tester.pump();
      await tester.tap(find.text('管理工作区'));
      await _settle(tester);
      expect(managed, isTrue);
    });

    testWidgets('long-press pins a conversation into 置顶 and unpins it', (tester) async {
      final host = sampleWorkspaceHost();
      await _pump(tester, HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true), _live(host));
      expect(find.text('置顶'), findsNothing);

      await tester.longPress(find.text('DeepSeek API 计费怎么算'));
      await _settle(tester);
      await tester.tap(find.text('置顶'));
      await _settle(tester);
      expect(host.argsOf('workspace/pinSession').single, {
        'request': {'sessionId': 's6'},
      });
      expect(find.text('置顶'), findsOneWidget);
      expect(_titles(tester).first, 'DeepSeek API 计费怎么算');

      await tester.longPress(find.text('DeepSeek API 计费怎么算'));
      await _settle(tester);
      await tester.tap(find.text('取消置顶'));
      await _settle(tester);
      expect(host.argsOf('workspace/unpinSession'), hasLength(1));
      expect(find.text('置顶'), findsNothing);
    });

    testWidgets('no switcher while the host is offline', (tester) async {
      await _pump(tester, HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true), [
        sessionsProvider.overrideWith(() => FakeSessions(sampleSessions())),
      ]);
      expect(find.text('全部对话'), findsNothing);
      expect(find.byType(WorkspaceSwitcher), findsNothing);
    });
  });

  group('添加工作区', () {
    testWidgets('browse from 主目录, create a folder, add it; it becomes the shown workspace', (tester) async {
      final host = sampleWorkspaceHost();
      final container = await _pump(
        tester,
        HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
        _live(host),
      );
      await _openSwitcher(tester);
      await tester.tap(find.text('添加工作区'));
      await _settle(tester);
      expect(find.byType(DirectoryLocationsSheet), findsOneWidget);
      expect(find.text('手机存储'), findsOneWidget);

      await tester.tap(find.text('主目录'));
      await _settle(tester);
      expect(find.byType(DirectoryBrowserPage), findsOneWidget);
      expect(host.argsOf('directoryPicker/list').last, {'path': '/root'});
      await tester.tap(find.text('code'));
      await _settle(tester);
      expect(host.argsOf('directoryPicker/list').last, {'path': '/root/code'});
      // Dot folders wait behind a toggle.
      expect(find.text('.cache'), findsNothing);
      await tester.tap(find.text('显示 1 个隐藏文件夹'));
      await _settle(tester);
      expect(find.text('.cache'), findsOneWidget);

      await tester.tap(find.byTooltip('新建文件夹'));
      await _settle(tester);
      await tester.tap(find.text('创建'));
      await tester.pump();
      expect(find.text('起个名字'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'new-app');
      await tester.tap(find.text('创建'));
      await _settle(tester);
      expect(host.argsOf('directoryPicker/createDirectory').single, {'path': '/root/code', 'name': 'new-app'});
      expect(find.text('添加「new-app」'), findsOneWidget);

      // Back goes up one level before it leaves the browser.
      await tester.tap(find.byTooltip('返回'));
      await _settle(tester);
      expect(find.text('添加「code」'), findsOneWidget);
      await tester.tap(find.text('new-app'));
      await _settle(tester);

      await tester.tap(find.text('添加「new-app」'));
      await _settle(tester);
      expect(host.argsOf('workspace/create').single, {
        'request': {'path': '/root/code/new-app'},
      });
      expect(find.byType(DirectoryBrowserPage), findsNothing);
      expect(find.text('已添加「new-app」'), findsOneWidget);
      final prefs = container.read(workspacePrefsProvider);
      expect(container.read(workspacesProvider).byId(prefs.selected)?.path, '/root/code/new-app');
      expect(prefs.recent, ['/root/code']);
      // The drawer now shows the new, empty workspace.
      expect(find.text('这里还没有对话'), findsOneWidget);
    });

    testWidgets('a typed path opens the browser there; a missing one stays put', (tester) async {
      final host = sampleWorkspaceHost();
      await _pump(
        tester,
        Builder(
          builder: (context) => TextButton(onPressed: () => showDirectoryPicker(context), child: const Text('open')),
        ),
        _live(host),
      );
      await tester.tap(find.text('open'));
      await _settle(tester);
      await tester.tap(find.text('输入路径'));
      await _settle(tester);
      await tester.enterText(find.byType(TextField), 'sdcard');
      await tester.tap(find.text('前往'));
      await tester.pump();
      expect(find.text('写完整路径，如 /root/workspace 或 C:/Users/me'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '/sdcard/Documents/');
      await tester.tap(find.text('前往'));
      await _settle(tester);
      expect(host.argsOf('directoryPicker/list').last, {'path': '/sdcard/Documents'});
      // Phone storage reads as such in the crumbs.
      expect(find.widgetWithText(BreadcrumbCapsule, '手机存储'), findsOneWidget);
      expect(find.text('blog'), findsOneWidget);
    });

    // A Windows host (#1309): its drive paths go as typed, the root keeps its slash.
    for (final path in ['C:/Users/me/project', 'C:/']) {
      testWidgets('a Windows host path goes to the host as typed: $path', (tester) async {
        final host = sampleWorkspaceHost();
        await _pump(
          tester,
          Builder(
            builder: (context) => TextButton(onPressed: () => showDirectoryPicker(context), child: const Text('open')),
          ),
          _live(host),
        );
        await tester.tap(find.text('open'));
        await _settle(tester);
        await tester.tap(find.text('输入路径'));
        await _settle(tester);
        await tester.enterText(find.byType(TextField), path);
        await tester.tap(find.text('前往'));
        await _settle(tester);
        expect(host.argsOf('directoryPicker/list').last, {'path': path});
      });
    }
  });

  group('管理工作区', () {
    testWidgets('manual groups nest explicitly, collapse independently and keep slash names intact', (tester) async {
      final host = FakeWorkspaceHost()
        ..seedWorkspace('/repo/docs')
        ..seedWorkspace('/repo/mobile')
        ..seedWorkspace('/repo/wiki');
      final container = await _pump(tester, const WorkspacesPage(), _live(host));
      final prefs = container.read(workspacePrefsProvider.notifier);
      await prefs.setGroup('ws-1', 'Work/Personal');
      await _settle(tester);
      await tester.tap(find.text('mobile'));
      await _settle(tester);
      await tester.tap(find.text('分组'));
      await _settle(tester);
      await tester.tap(find.byTooltip('新建子组'));
      await _settle(tester);
      await tester.enterText(find.byType(TextField), 'Clients');
      await tester.tap(find.text('创建'));
      await _settle(tester);
      Navigator.of(tester.element(find.text('分组'))).pop();
      await _settle(tester);

      expect(find.text('Work/Personal'), findsOneWidget);
      expect(find.text('Clients'), findsOneWidget);
      expect(find.text('mobile'), findsOneWidget);
      await tester.tap(find.text('Clients'));
      await _settle(tester);
      expect(find.text('mobile'), findsNothing);
      expect(find.text('docs'), findsOneWidget);
      await tester.tap(find.text('Work/Personal'));
      await _settle(tester);
      expect(find.text('Clients'), findsNothing);
      expect(find.text('docs'), findsNothing);
      expect(find.text('wiki'), findsOneWidget);
      await tester.tap(find.text('Work/Personal'));
      await _settle(tester);
      expect(find.text('Clients'), findsOneWidget);
      expect(find.text('mobile'), findsNothing);
      await tester.tap(find.text('Clients'));
      await _settle(tester);
      expect(find.text('mobile'), findsOneWidget);
    });

    testWidgets('dragging one workspace only reorders its manual group on this phone', (tester) async {
      final host = FakeWorkspaceHost()
        ..seedWorkspace('/repo/docs')
        ..seedWorkspace('/repo/mobile')
        ..seedWorkspace('/repo/wiki');
      final container = await _pump(tester, const WorkspacesPage(), _live(host));
      final prefs = container.read(workspacePrefsProvider.notifier);
      await prefs.setGroup('ws-1', 'Work');
      await prefs.setGroup('ws-2', 'Work');
      await _settle(tester);
      final handle = find.byKey(const ValueKey('workspace-order-ws-2'));
      final gap = tester.getTopLeft(find.text('docs')).dy - tester.getTopLeft(find.text('mobile')).dy;
      final drag = await tester.startGesture(tester.getCenter(handle));
      await tester.pump(const Duration(milliseconds: 100));
      for (var i = 0; i < 12; i++) {
        await drag.moveBy(Offset(0, gap / 12));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pump(const Duration(milliseconds: 300));
      await drag.up();
      await _settle(tester);
      expect(container.read(workspacePrefsProvider).groupOrder, ['ws-1', 'ws-2']);
      expect(tester.getTopLeft(find.text('docs')).dy, lessThan(tester.getTopLeft(find.text('mobile')).dy));
      expect(host.workspaces.map((w) => w['title']), ['wiki', 'mobile', 'docs']);
      expect(container.read(workspacePrefsProvider).groups, {'ws-1': 'Work', 'ws-2': 'Work'});
    });

    testWidgets('folder view collapses nested workspace paths without changing manual groups', (tester) async {
      final host = FakeWorkspaceHost();
      host.seedWorkspace('/work/apps/mobile');
      host.seedWorkspace('/work/core');
      host.seedWorkspace('/other/wiki');
      final container = await _pump(tester, const WorkspacesPage(), _live(host));
      final before = container.read(workspacePrefsProvider).toJson();
      await tester.tap(find.byTooltip('按目录查看'));
      await _settle(tester);
      expect(find.text('/work/apps'), findsOneWidget);
      await tester.tap(find.text('/work'));
      await _settle(tester);
      expect(find.text('/work/apps'), findsNothing);
      expect(find.text('mobile'), findsNothing);
      expect(find.text('wiki'), findsOneWidget);
      await tester.tap(find.byTooltip('按分组查看'));
      await _settle(tester);
      expect(find.text('mobile'), findsOneWidget);
      expect(container.read(workspacePrefsProvider).toJson(), before);
    });

    testWidgets('rename (with a clash), pin, group, remove with confirmation', (tester) async {
      final host = sampleWorkspaceHost();
      final container = await _pump(tester, const WorkspacesPage(), _live(host));
      expect(find.text('3 个工作区'), findsOneWidget);
      expect(find.text('4 个对话'), findsOneWidget);
      expect(find.text('没有对话'), findsOneWidget);

      Future<void> openSheet(String title) async {
        await tester.tap(find.text(title).first);
        await _settle(tester);
      }

      // Rename: a clash is refused, a new name lands.
      await openSheet('notes');
      await tester.tap(find.text('重命名'));
      await _settle(tester);
      await tester.enterText(find.byType(TextField), '博客');
      await tester.tap(find.text('保存'));
      await _settle(tester);
      expect(find.text('已有同名的工作区'), findsOneWidget);
      await openSheet('notes');
      await tester.tap(find.text('重命名'));
      await _settle(tester);
      await tester.enterText(find.byType(TextField), '笔记');
      await tester.tap(find.text('保存'));
      await _settle(tester);
      expect(host.argsOf('workspace/rename').last, {
        'request': {'workspaceId': 'ws-1', 'title': '笔记'},
      });
      expect(find.text('笔记'), findsOneWidget);

      // Pin: a 置顶 section on top.
      await openSheet('笔记');
      await tester.tap(find.text('置顶'));
      await _settle(tester);
      expect(container.read(workspacePrefsProvider).pinned, ['ws-1']);
      Navigator.of(tester.element(find.text('取消置顶'))).pop();
      await _settle(tester);
      expect(find.text('置顶'), findsOneWidget);

      // Group: a new group becomes a section.
      await openSheet('博客');
      await tester.tap(find.text('分组'));
      await _settle(tester);
      final semantics = tester.ensureSemantics();
      await tester.pump();
      final ungrouped = tester.getSemantics(find.byKey(const ValueKey('workspace-group-ungrouped')));
      expect(ungrouped.flagsCollection.isSelected, Tristate.isTrue);
      expect(ungrouped.flagsCollection.isInMutuallyExclusiveGroup, isTrue);
      semantics.dispose();
      await tester.tap(find.text('新建分组'));
      await _settle(tester);
      await tester.enterText(find.byType(TextField), '个人');
      await tester.tap(find.text('创建'));
      await _settle(tester);
      expect(container.read(workspacePrefsProvider).groups, {'ws-2': '个人'});
      Navigator.of(tester.element(find.text('移除工作区'))).pop();
      await _settle(tester);
      expect(find.text('个人'), findsOneWidget); // the section title
      expect(find.text('其他'), findsOneWidget);

      // Remove: asks first; cancelling keeps it.
      await openSheet('dsh-app');
      await tester.tap(find.text('移除工作区'));
      await _settle(tester);
      expect(find.text('移除「dsh-app」？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await _settle(tester);
      expect(host.argsOf('workspace/delete'), isEmpty);
      await openSheet('dsh-app');
      await tester.tap(find.text('移除工作区'));
      await _settle(tester);
      await tester.tap(find.widgetWithText(FilledButton, '移除'));
      await _settle(tester);
      expect(host.argsOf('workspace/delete').single, {
        'request': {'workspaceId': 'ws-3'},
      });
      expect(find.text('已移除「dsh-app」'), findsOneWidget);
      expect(find.text('2 个工作区'), findsOneWidget);
    });

    testWidgets('「在这里新建对话」 selects the workspace and opens a new chat', (tester) async {
      final host = sampleWorkspaceHost();
      final container = await _pump(tester, const WorkspacesPage(), _live(host));
      await tester.tap(find.text('博客'));
      await _settle(tester);
      await tester.tap(find.text('在这里新建对话'));
      await _settle(tester);
      expect(container.read(workspacePrefsProvider).selected, 'ws-2');
      expect(container.read(currentSessionProvider), isNull);
    });
  });

  group('remote hosts', () {
    testWidgets('enter path explains drive roots and never looks up a path on a replacement host', (tester) async {
      final first = sampleWorkspaceHost();
      final second = sampleWorkspaceHost();
      const sheet = DirectoryLocationsSheet(title: '目录', confirmLabel: '添加');
      await _pump(
        tester,
        sheet,
        workspaceOverrides(first, connection: workspaceHost(first, local: false, workingDirectory: 'D:/work')),
      );
      await tester.tap(find.text('输入路径'));
      await _settle(tester);
      expect(tester.widget<TextField>(find.byType(TextField)).decoration?.hintText, 'D:/work');
      expect(find.textContaining('输入 D:/'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'D:/private');
      await _pump(tester, sheet, workspaceOverrides(second, connection: workspaceHost(second, local: false)));
      await tester.tap(find.text('前往'));
      await _settle(tester);
      expect(first.argsOf('directoryPicker/list'), isEmpty);
      expect(second.argsOf('directoryPicker/list'), isEmpty);
    });

    List<Override> relayOverrides(FakeWorkspaceHost host) => workspaceOverrides(
      host,
      connection: HostConnection(
        client: DshClient.withCarrier(host),
        isLocal: false,
        kind: HostKind.relay,
        hostId: 'remote',
      ),
    );

    for (final supported in [true, false]) {
      testWidgets('a missing typed child needs explicit confirmation and parent support ($supported)', (tester) async {
        final host = FakeWorkspaceHost(folders: ['/root/code'])..createByPath['/root/code'] = supported;
        await _pump(
          tester,
          Builder(
            builder: (context) => TextButton(onPressed: () => addWorkspace(context), child: const Text('open')),
          ),
          [
            ...relayOverrides(host),
            activeHostProvider.overrideWith(() => _FixedHost(const HostRef.relay('remote'))),
          ],
        );
        await tester.tap(find.text('open'));
        await _settle(tester);
        await tester.tap(find.text('输入路径'));
        await _settle(tester);
        await tester.enterText(find.byType(TextField), '/root/code/new-app');
        await tester.tap(find.text('前往'));
        await _settle(tester);
        expect(host.argsOf('workspace/create'), isEmpty);
        expect(host.argsOf('directoryPicker/createDirectory'), isEmpty);
        final create = find.text('创建「new-app」');
        expect(create, supported ? findsOneWidget : findsNothing);
        // Retrying must use the new listing, even when the parent was
        // initially read-only or the previous error was a different object.
        host.createByPath['/root/code'] = true;
        await tester.tap(find.text('重试'));
        await _settle(tester);
        expect(create, findsOneWidget);
        expect(host.argsOf('directoryPicker/createDirectory'), isEmpty);
        await tester.tap(create);
        await _settle(tester);
        expect(host.argsOf('directoryPicker/createDirectory').single, {'path': '/root/code', 'name': 'new-app'});
        expect(host.argsOf('workspace/create'), isEmpty);
        await tester.tap(find.text('添加「new-app」'));
        await _settle(tester);
        expect(host.argsOf('workspace/create').single, {
          'request': {'path': '/root/code/new-app'},
        });
      });
    }

    testWidgets('remote home prioritizes actual common folders and keeps their host paths', (tester) async {
      final host = FakeWorkspaceHost(folders: ['/root/Applications', '/root/Documents', '/root/.cache']);
      await _pump(tester, const DirectoryBrowserPage(), relayOverrides(host));
      expect(tester.getTopLeft(find.text('Documents')).dy, lessThan(tester.getTopLeft(find.text('Applications')).dy));
      expect(find.text('Downloads'), findsNothing);
      await tester.tap(find.text('Documents'));
      await _settle(tester);
      expect(host.argsOf('directoryPicker/list').last, {'path': '/root/Documents'});
    });

    testWidgets('Remote creation follows the current listing and never registers a workspace', (tester) async {
      final host = FakeWorkspaceHost(folders: ['/root/code'])
        ..createByPath['/root/code'] = true;
      await _pump(tester, const DirectoryBrowserPage(), relayOverrides(host));
      expect(find.byTooltip('新建文件夹'), findsNothing);
      await tester.tap(find.text('code'));
      await _settle(tester);
      await tester.tap(find.byTooltip('新建文件夹'));
      await _settle(tester);
      await tester.enterText(find.byType(TextField), 'new-app');
      await tester.tap(find.text('创建'));
      await _settle(tester);
      expect(host.argsOf('directoryPicker/createDirectory').single, {'path': '/root/code', 'name': 'new-app'});
      expect(host.argsOf('workspace/create'), isEmpty);
      expect(find.text('选择「new-app」'), findsOneWidget);
      expect(find.byTooltip('新建文件夹'), findsNothing);
    });

    testWidgets('SSH does not require the Remote creation flag', (tester) async {
      final host = FakeWorkspaceHost();
      final overrides = workspaceOverrides(host, connection: workspaceHost(host, local: false));
      await _pump(tester, const DirectoryBrowserPage(), overrides);
      expect(find.byTooltip('新建文件夹'), findsOneWidget);
    });

    testWidgets('listing-only carriers get no 新建文件夹', (tester) async {
      final relay = FakeWorkspaceHost(home: '/Users/me', folders: ['/Users/me/code'], canCreate: false);
      relay.createByPath[relay.home] = true;
      await _pump(tester, const DirectoryBrowserPage(), relayOverrides(relay));
      expect(find.text('选择「主目录」'), findsOneWidget);
      expect(find.text('code'), findsOneWidget);
      expect(find.byTooltip('新建文件夹'), findsNothing);
    });

    testWidgets('a native-picker host says it can’t browse here', (tester) async {
      final native = FakeWorkspaceHost(browse: false);
      await _pump(tester, const DirectoryBrowserPage(), workspaceOverrides(native));
      expect(find.text('这台主机不能在这里浏览文件夹'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
    });

    HostConnection thisComputerConnection(FakeWorkspaceHost host) => HostConnection(
      client: DshClient.withCarrier(host),
      isLocal: false,
      kind: HostKind.computer,
      hostId: HostRef.thisComputer.id,
    );

    HostConnection pairedComputerConnection(FakeWorkspaceHost host) => HostConnection(
      client: DshClient.withCarrier(host),
      isLocal: false,
      kind: HostKind.computer,
      hostId: 'paired-mac',
    );

    Widget projectSidebar({VoidCallback? onNewChat}) {
      final previous = debugDesktop;
      debugDesktop = true;
      addTearDown(() => debugDesktop = previous);
      return Scaffold(
        body: Column(
          children: [
            WorkspaceSwitcher(onManage: () {}),
            Expanded(
              child: DrawerSessionList(onClose: () {}, onProjectChat: onNewChat ?? () {}),
            ),
          ],
        ),
      );
    }

    List<Override> thisComputerOverrides(FakeWorkspaceHost host) => [
      ...workspaceOverrides(host, livePrefs: true, connection: thisComputerConnection(host)),
      activeHostProvider.overrideWith(() => _FixedHost(HostRef.thisComputer)),
    ];

    testWidgets('desktop files new workspace members even without the mobile drawer', (tester) async {
      final host = FakeWorkspaceHost();
      final data = host.seedWorkspace('/work/demo', sessionIds: ['old']);
      host.seedSession('old', 'Older', DateTime.utc(2026));
      host.seedSession('fresh', 'Newer', DateTime.utc(2026, 2));
      final container = await _pump(tester, projectSidebar(), thisComputerOverrides(host));
      final view = container.read(drawerViewProvider.notifier);
      final folder = await view.createFolder('Linked');
      await view.linkWorkspace(folder!, container.read(workspacesProvider).workspaces.single);
      await _settle(tester);
      host.push({
        'type': 'upsert',
        'workspace': {
          ...data,
          'sessionIds': ['old', 'fresh'],
        },
      });
      await _settle(tester);
      expect(container.read(drawerViewProvider).byId(folder)!.sessionIds, ['fresh']);
    });

    testWidgets('desktop picker is direct even on a browsable local host, with cancel and typed path', (tester) async {
      final picker = _installFakeSystemPicker()..queue.addAll([null, r'D:\work\app']);
      final host = FakeWorkspaceHost(folders: [r'C:\work\app', r'D:\work\app']);
      final container = await _pump(tester, projectSidebar(), thisComputerOverrides(host));
      for (final expected in [0, 1]) {
        await _openSwitcher(tester);
        await tester.tap(find.text('添加工作区'));
        await _settle(tester);
        expect(host.argsOf('workspace/create'), hasLength(expected));
      }
      expect(picker.calls, hasLength(2));
      expect(container.read(selectedWorkspaceProvider)?.path, r'D:\work\app');
      expect(find.byKey(const ValueKey('project-chat-ws-1')), findsOneWidget);

      await _openSwitcher(tester);
      await tester.tap(find.text('输入路径'));
      await _settle(tester);
      await tester.enterText(find.byType(TextField), r'C:\work\app\');
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.byType(FilledButton)));
      await _settle(tester);
      expect(picker.calls, hasLength(2));
      expect(host.argsOf('directoryPicker/list'), isEmpty);
      expect(container.read(selectedWorkspaceProvider)?.path, r'C:\work\app');
      expect(find.byKey(const ValueKey('project-chat-ws-2')), findsOneWidget);
      expect(find.byKey(const ValueKey('project-chat-ws-1')), findsOneWidget);
    });

    testWidgets('a late desktop picker result cannot add a local path to the next connection', (tester) async {
      final pending = Completer<String?>();
      final picker = _installFakeSystemPicker()..pending.add(pending);
      final host = FakeWorkspaceHost(folders: [r'C:\work\app']);
      final next = FakeWorkspaceHost(folders: [r'C:\work\app']);
      final sidebar = projectSidebar();
      await _pump(tester, sidebar, thisComputerOverrides(host));
      await _openSwitcher(tester);
      await tester.tap(find.text('添加工作区'));
      await _settle(tester);
      expect(picker.calls, hasLength(1));
      await tester.pumpWidget(
        goldenApp(home: sidebar, brightness: Brightness.light, overrides: thisComputerOverrides(next)),
      );
      await _settle(tester);
      pending.complete(r'C:\work\app');
      await _settle(tester);
      expect(host.argsOf('workspace/create'), isEmpty);
      expect(next.argsOf('workspace/create'), isEmpty);
    });

    testWidgets('desktop paired host still browses its own directories', (tester) async {
      final picker = _installFakeSystemPicker();
      final host = FakeWorkspaceHost(home: '/Users/me', folders: ['/Users/me/code']);
      await _pump(tester, projectSidebar(), [
        ...workspaceOverrides(host, livePrefs: true, connection: pairedComputerConnection(host)),
        activeHostProvider.overrideWith(() => _FixedHost(const HostRef.computer('paired-mac'))),
      ]);
      await _openSwitcher(tester);
      await tester.tap(find.text('添加工作区'));
      await _settle(tester);
      await tester.tap(find.text('主目录'));
      await _settle(tester);
      expect(find.text('code'), findsOneWidget);
      expect(host.argsOf('directoryPicker/list'), isNotEmpty);
      expect(picker.calls, isEmpty);
    });

    testWidgets('desktop project plus targets that project without hiding siblings or reopening collapsed ones', (
      tester,
    ) async {
      final host = sampleWorkspaceHost();
      var opened = 0;
      final container = await _pump(tester, projectSidebar(onNewChat: () => opened++), thisComputerOverrides(host));
      await _openSwitcher(tester);
      await tester.tap(find.text('项目'));
      await _settle(tester);
      expect(find.text('其他对话'), findsOneWidget);
      await tester.tap(find.text('notes'));
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('project-chat-ws-2')));
      await _settle(tester);
      expect(opened, 1);
      await container.read(sessionsProvider.notifier).create();
      expect(host.argsOf('session/create').last, {
        'request': {'workspaceId': 'ws-2'},
      });
      expect(container.read(workspacePrefsProvider).collapsed, {'ws-1'});
      expect(_titles(tester), containsAll(['修复登录按钮重复提交', '写一篇 proot 入门']));
      await tester.tap(find.text('修复登录按钮重复提交'));
      await _settle(tester);
      expect(container.read(currentSessionProvider), 's1');
      await _openSwitcher(tester);
      await tester.tap(find.text('全部对话'));
      await _settle(tester);
      expect(container.read(workspacePrefsProvider).byProject, isFalse);
      expect(find.text('其他对话'), findsNothing);
    });

    testWidgets('collapsing a desktop project deselects its rows and keeps them out of select all', (tester) async {
      final host = sampleWorkspaceHost();
      final container = await _pump(tester, projectSidebar(), thisComputerOverrides(host));
      await _openSwitcher(tester);
      await tester.tap(find.text('项目'));
      await _settle(tester);
      container.read(drawerSelectionProvider.notifier)
        ..start('s1')
        ..toggle('s3');
      await _settle(tester);
      expect(find.byKey(const ValueKey('project-chat-ws-2')), findsNothing);
      await tester.tap(find.text('dsh-app'));
      await _settle(tester);
      expect(container.read(drawerSelectionProvider), {'s3'});
      expect(_titles(tester), isNot(contains('修复登录按钮重复提交')));
      final prefs = WorkspacePrefs.fromJson(container.read(workspacePrefsProvider).toJson());
      expect(prefs.byProject, isTrue);
      expect(prefs.collapsed, {'ws-3'});
      final blocks = drawerBlocks(
        sessions: container.read(drawerScopeProvider)!.sessions,
        projects: container.read(drawerProjectsProvider),
        collapsedProjects: prefs.collapsed,
        pinnedIds: const ['s1'],
        view: container.read(drawerViewProvider),
        filter: DrawerFilter.all,
        pending: const {},
        unread: const {},
        createdAt: const {},
        now: DateTime(2026, 10, 24),
      );
      expect(drawerSelectableIds(blocks), unorderedEquals(['s3', 's5']));
    });

    testWidgets('desktop project paths only pick up unindexed cold sessions and retain them after opening', (
      tester,
    ) async {
      final host = FakeWorkspaceHost()
        ..seedWorkspace('/root/workspace', sessionIds: ['member'])
        ..seedSession('member', 'Member', sampleNow)
        ..seedSession('old', 'Unattached', sampleNow)
        ..seedSession('external', 'From desktop', sampleNow);
      final external = host.sessions.last;
      final projection = external.remove('projections');
      final container = await _pump(tester, projectSidebar(), thisComputerOverrides(host));
      await _openSwitcher(tester);
      await tester.tap(find.text('项目'));
      await _settle(tester);
      expect(find.byKey(const ValueKey('session-external')), findsOneWidget);
      // Opening a cold session activates projections before the registry catches up.
      external['projections'] = projection;
      external['agentAvailable'] = true;
      await container.read(sessionsProvider.notifier).refresh();
      await _settle(tester);
      expect(_titles(tester), containsAll(['Member', 'Unattached', 'From desktop']));
      await tester.tap(find.byKey(const ValueKey('project-header-ws-1')));
      await _settle(tester);
      expect(_titles(tester), ['Unattached']);
    });

    testWidgets('pinning a project does not move a shared chat out of its first Host project', (tester) async {
      final host = FakeWorkspaceHost()
        ..seedWorkspace('/root/a', sessionIds: ['shared'])
        ..seedWorkspace('/root/b', sessionIds: ['shared'])
        ..seedSession('shared', 'Shared', sampleNow);
      final container = await _pump(tester, projectSidebar(), thisComputerOverrides(host));
      final prefs = container.read(workspacePrefsProvider.notifier);
      await prefs.showProjects();
      await _settle(tester);
      expect(_titles(tester), ['Shared']);
      // The Host lists B first. The drawer can reorder A before it locally.
      await prefs.toggleProject('ws-2');
      await _settle(tester);
      expect(_titles(tester), isEmpty);
      await prefs.setPinned('ws-1', true);
      await _settle(tester);
      expect(_titles(tester), isEmpty);
      await prefs.toggleProject('ws-2');
      await _settle(tester);
      expect(_titles(tester), ['Shared']);
    });

    testWidgets('project tree collapse removes hidden selections while leaving unrelated chats visible', (
      tester,
    ) async {
      final host = FakeWorkspaceHost()
        ..seedWorkspace('/work/', title: 'Root')
        ..seedWorkspace('/work/category/child', title: 'Child', sessionIds: ['child'])
        ..seedWorkspace('/other', title: 'Other', sessionIds: ['other'])
        ..seedSession('child', 'Nested', sampleNow)
        ..seedSession('other', 'Unrelated', sampleNow);
      final app = await _pump(tester, projectSidebar(), thisComputerOverrides(host));
      await _openSwitcher(tester);
      await tester.tap(find.text('项目树'));
      await _settle(tester);
      app.read(drawerSelectionProvider.notifier)
        ..start('child')
        ..toggle('other');
      await _settle(tester);
      await tester.tap(find.text('Root'));
      await _settle(tester);
      expect(app.read(drawerSelectionProvider), {'other'});
      expect(drawerSelectableIds(app.read(drawerBlocksProvider(null))!), ['other']);
      expect(_titles(tester), ['Unrelated']);
      app.read(drawerSelectionProvider.notifier).end();
      await app.read(workspacePrefsProvider.notifier).showProjects(startIn: 'ws-2');
      await _settle(tester);
      expect(_titles(tester), contains('Nested'));
      expect(app.read(workspacePrefsProvider).selected, 'ws-2');
    });

    testWidgets('project tree shares Windows path ownership and collapse with external agents', (tester) async {
      final host = FakeWorkspaceHost()
        ..seedWorkspace(r'C:\work', title: 'Root')
        ..seedWorkspace('c:/WORK/app', title: 'Nested')
        ..seedWorkspace(r'D:\work\app', title: 'Other');
      final app = await _pump(tester, projectSidebar(), [
        ...thisComputerOverrides(host),
        activeAgentBackendProvider.overrideWithValue('test-backend'),
        agentBackendsConnectionProvider.overrideWithValue(null),
        agentSessionRowsProvider(null).overrideWithValue(const [
          (session: AgentSessionSummary(id: 'a', title: 'Chat A', cwd: 'C:/work/app'), current: false, running: false),
          (session: AgentSessionSummary(id: 'b', title: 'Chat B', cwd: 'D:/work/app'), current: false, running: false),
        ]),
      ]);
      await _openSwitcher(tester);
      await tester.tap(find.text('项目树'));
      await _settle(tester);
      expect(tester.getTopLeft(find.text('Nested')).dx, greaterThan(tester.getTopLeft(find.text('Root')).dx));
      await tester.tap(find.text('Root'));
      await _settle(tester);
      expect(find.text('Nested'), findsNothing);
      expect(find.text('Chat A'), findsNothing);
      expect(find.text('Chat B'), findsOneWidget);
      await tester.tap(find.text('Root'));
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('project-chat-ws-2')));
      await _settle(tester);
      expect(app.read(workspacePrefsProvider).selected, 'ws-2');
      expect(app.read(workspacePrefsProvider).toJson()['nestedProjects'], isTrue);
    });

    testWidgets('desktop external agents keep all project histories when choosing a new chat directory', (
      tester,
    ) async {
      final host = FakeWorkspaceHost()
        ..seedWorkspace(r'C:\work\app', title: 'app')
        ..seedWorkspace(r'D:\work\app', title: 'app');
      final container = await _pump(tester, projectSidebar(), [
        ...thisComputerOverrides(host),
        activeAgentBackendProvider.overrideWithValue('test-backend'),
        agentBackendsConnectionProvider.overrideWithValue(null),
        agentSessionRowsProvider(null).overrideWithValue(const [
          (session: AgentSessionSummary(id: 'a', title: 'Chat A', cwd: 'C:/work/app'), current: false, running: false),
          (session: AgentSessionSummary(id: 'b', title: 'Chat B', cwd: 'D:/work/app'), current: false, running: false),
        ]),
      ]);
      await _openSwitcher(tester);
      final choices = tester.widgetList<ListPageRow>(
        find.descendant(of: find.byType(WorkspaceSheet), matching: find.byType(ListPageRow)),
      );
      expect(choices.singleWhere((r) => r.title == '项目').meta, '2');
      expect(choices.where((r) => r.title == 'app').map((r) => r.meta), ['1', '1']);
      await tester.tap(find.text('项目'));
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('project-chat-ws-2')));
      await _settle(tester);
      expect(container.read(agentNewChatCwdProvider), r'D:\work\app');
      expect(find.text(r'C:\work\app'), findsOneWidget);
      expect(find.text(r'D:\work\app'), findsOneWidget);
      expect(find.text('Chat A'), findsOneWidget);
      expect(find.text('Chat B'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('project-header-ws-1')));
      await _settle(tester);
      expect(find.text('Chat A'), findsNothing);
      expect(find.text('Chat B'), findsOneWidget);
    });

    test('project membership precedes path; full Windows paths distinguish same-named folders', () {
      const c = Workspace(workspaceId: 'c', path: r'C:\work\app', title: '', sessionIds: ['claimed']);
      const d = Workspace(workspaceId: 'd', path: r'D:\work\app', title: '', sessionIds: []);
      const paths = {'claimed': 'D:/work/app', 'matching': 'd:/WORK/app/', 'unknown': r'E:\work\app'};
      final groups = projectRows([c, d], paths.keys.toList(), sessionId: (id) => id, cwd: (id) => paths[id]);
      expect(workspaceTitle(c), 'app');
      expect(groups[c], ['claimed']);
      expect(groups[d], ['matching']);
      expect(groups[null], ['unknown']);
      expect(projectRows([c, d], paths.keys.toList(), cwd: (id) => paths[id])[d], ['claimed', 'matching']);
    });

    testWidgets('this computer falls back to the system folder picker on pickerUnavailable and retries after cancel', (
      tester,
    ) async {
      final picker = _installFakeSystemPicker()..queue.addAll([null, r'C:\work\proj']);
      final host = FakeWorkspaceHost(browse: false, folders: [r'C:\work\proj']);
      final container = await _pump(
        tester,
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(onPressed: () => addWorkspace(context), child: const Text('add')),
          ),
        ),
        [
          ...workspaceOverrides(host, livePrefs: true, connection: thisComputerConnection(host)),
          activeHostProvider.overrideWith(() => _FixedHost(HostRef.thisComputer)),
        ],
      );

      await tester.tap(find.text('add'));
      await _settle(tester);
      await tester.tap(find.text('主目录'));
      await _settle(tester);

      // First system dialog cancelled: error screen keeps 「用系统窗口选择」 for retry.
      expect(picker.calls, hasLength(1));
      expect(picker.calls.single.title, '选择文件夹');
      expect(picker.calls.single.initialDirectory, isNull);
      expect(find.text('这台主机不能在这里浏览文件夹'), findsOneWidget);
      expect(find.text('用系统窗口选择'), findsOneWidget);
      expect(host.argsOf('workspace/create'), isEmpty);

      // Second attempt picks a Windows path and registers the workspace.
      await tester.tap(find.text('用系统窗口选择'));
      await _settle(tester);
      expect(picker.calls, hasLength(2));
      expect(find.byType(DirectoryBrowserPage), findsNothing);
      expect(find.byType(DirectoryLocationsSheet), findsNothing);
      expect(host.argsOf('workspace/create').single, {
        'request': {'path': r'C:\work\proj'},
      });
      final selected = container.read(workspacePrefsProvider).selected;
      expect(container.read(workspacesProvider).byId(selected)?.path, r'C:\work\proj');
    });

    testWidgets('system folder picker ignores concurrent taps and survives unmount while pending', (tester) async {
      final pending = Completer<String?>();
      final picker = _installFakeSystemPicker()..pending.add(pending);
      final host = FakeWorkspaceHost(browse: false);
      String? picked = 'sentinel';
      await _pump(
        tester,
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                picked = await Navigator.of(context).push<String>(
                  MaterialPageRoute(builder: (_) => const DirectoryBrowserPage(start: r'C:\work')),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
        workspaceOverrides(host, connection: thisComputerConnection(host)),
      );

      await tester.tap(find.text('open'));
      await _settle(tester);
      expect(picker.calls, hasLength(1));
      expect(picker.calls.single.initialDirectory, r'C:\work');

      // Re-tapping while the OS dialog is still open must not launch a second dialog.
      await tester.tap(find.text('用系统窗口选择'));
      await tester.pump();
      expect(picker.calls, hasLength(1));

      // Pop the page before the OS dialog resolves: no crash, no stale pop.
      Navigator.of(tester.element(find.byType(DirectoryBrowserPage))).pop();
      await _settle(tester);
      expect(picked, isNull);
      pending.complete(r'C:\work\late');
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(picked, isNull);
    });

    for (final entry in <(String, HostConnection Function(FakeWorkspaceHost))>[
      ('paired computer', pairedComputerConnection),
      ('SSH', (host) => workspaceHost(host, local: false)),
      (
        'Relay',
        (host) => HostConnection(
          client: DshClient.withCarrier(host),
          isLocal: false,
          kind: HostKind.relay,
          hostId: 'remote',
        ),
      ),
    ]) {
      final (label, buildConnection) = entry;
      testWidgets('$label never opens the local system picker on pickerUnavailable and allows typing a path', (
        tester,
      ) async {
        final picker = _installFakeSystemPicker()..queue.add(r'C:\should-not-be-picked');
        final host = FakeWorkspaceHost(browse: false);
        String? picked;
        await _pump(
          tester,
          Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  picked = await Navigator.of(context).push<String>(
                    MaterialPageRoute(builder: (_) => const DirectoryBrowserPage(confirmLabel: '添加')),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
          workspaceOverrides(host, connection: buildConnection(host)),
        );

        await tester.tap(find.text('open'));
        await _settle(tester);
        expect(picker.calls, isEmpty);
        expect(find.text('这台主机不能在这里浏览文件夹'), findsOneWidget);
        expect(find.text('用系统窗口选择'), findsNothing);
        expect(find.text('重试'), findsNothing);
        expect(find.text('输入路径'), findsOneWidget);

        await tester.tap(find.text('输入路径'));
        await _settle(tester);
        await tester.enterText(find.byType(TextField), '/Users/me/proj');
        await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.byType(FilledButton)));
        await _settle(tester);
        expect(picked, '/Users/me/proj');
        expect(picker.calls, isEmpty);
      });
    }

    testWidgets('entering a path bypasses pickerUnavailable on this computer without opening the system picker', (
      tester,
    ) async {
      final picker = _installFakeSystemPicker()..queue.add(r'C:\should-not-be-picked');
      final host = FakeWorkspaceHost(browse: false, folders: [r'C:\work\proj']);
      final container = await _pump(
        tester,
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(onPressed: () => addWorkspace(context), child: const Text('add')),
          ),
        ),
        [
          ...workspaceOverrides(host, livePrefs: true, connection: thisComputerConnection(host)),
          activeHostProvider.overrideWith(() => _FixedHost(HostRef.thisComputer)),
        ],
      );

      await tester.tap(find.text('add'));
      await _settle(tester);
      await tester.tap(find.text('输入路径'));
      await _settle(tester);
      await tester.enterText(find.byType(TextField), r'C:\work\proj\');
      await tester.tap(find.text('前往'));
      await _settle(tester);

      expect(picker.calls, isEmpty);
      expect(find.byType(DirectoryBrowserPage), findsNothing);
      expect(find.text('这台主机不能在这里浏览文件夹'), findsNothing);
      expect(host.argsOf('workspace/create').single, {
        'request': {'path': r'C:\work\proj'},
      });
      final selected = container.read(workspacePrefsProvider).selected;
      expect(container.read(workspacesProvider).byId(selected)?.path, r'C:\work\proj');
    });

    testWidgets('entering a path bypasses pickerUnavailable on a paired remote computer and lets the host validate it', (
      tester,
    ) async {
      final picker = _installFakeSystemPicker()..queue.add(r'C:\should-not-be-picked');
      final host = FakeWorkspaceHost(browse: false, folders: ['/home/dev/proj']);
      final container = await _pump(
        tester,
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(onPressed: () => addWorkspace(context), child: const Text('add')),
          ),
        ),
        [
          ...workspaceOverrides(host, livePrefs: true, connection: pairedComputerConnection(host)),
          activeHostProvider.overrideWith(() => _FixedHost(const HostRef.computer('paired-mac'))),
        ],
      );

      // Invalid path on the host: submitted to workspace/create and rejected by the host.
      await tester.tap(find.text('add'));
      await _settle(tester);
      await tester.tap(find.text('输入路径'));
      await _settle(tester);
      await tester.enterText(find.byType(TextField), '/home/dev/missing');
      await tester.tap(find.text('前往'));
      await _settle(tester);
      expect(picker.calls, isEmpty);
      expect(host.argsOf('workspace/create').single, {
        'request': {'path': '/home/dev/missing'},
      });
      expect(find.text('这个文件夹不能用作工作区'), findsOneWidget);

      // Valid path on the host: registered and selected cleanly.
      await tester.tap(find.text('add'));
      await _settle(tester);
      await tester.tap(find.text('输入路径'));
      await _settle(tester);
      await tester.enterText(find.byType(TextField), '/home/dev/proj');
      await tester.tap(find.text('前往'));
      await _settle(tester);
      expect(picker.calls, isEmpty);
      expect(find.byType(DirectoryBrowserPage), findsNothing);
      expect(host.argsOf('workspace/create').last, {
        'request': {'path': '/home/dev/proj'},
      });
      final selected = container.read(workspacePrefsProvider).selected;
      expect(container.read(workspacesProvider).byId(selected)?.path, '/home/dev/proj');
    });
  });

  group('a new conversation with no workspace selected', () {
    Future<ProviderContainer> pumpOn(
      WidgetTester tester,
      FakeWorkspaceHost host,
      HostConnection connection, [
      List<Override> more = const [],
    ]) async {
      final container = await _pump(
        tester,
        HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
        [
          ...workspaceOverrides(host, livePrefs: true, connection: connection),
          if (!connection.isLocal) activeHostProvider.overrideWith(() => _RemoteHost(connection.hostId!)),
          ...more,
        ],
      );
      await container.read(sessionsProvider.future);
      await _settle(tester);
      return container;
    }

    testWidgets('a remote host without a directory uses the workspace used last', (tester) async {
      final host = sampleWorkspaceHost();
      final container = await pumpOn(tester, host, workspaceHost(host, local: false));
      expect(container.read(newChatInHostDefaultProvider), isFalse);

      await container.read(sessionsProvider.notifier).create();
      expect(host.argsOf('session/create').last, {
        'request': {'workspaceId': 'ws-3'},
      });
    });

    testWidgets('a send that beats the lists waits for them', (tester) async {
      final host = sampleWorkspaceHost();
      final late = _LateWorkspaces();
      final container = await pumpOn(tester, host, workspaceHost(host, local: false), [
        workspacesProvider.overrideWith(() => late),
      ]);

      final created = container.read(sessionsProvider.notifier).create();
      await _settle(tester);
      expect(host.argsOf('session/create'), isEmpty);

      late.arrive(host);
      await _settle(tester);
      await created;
      expect(host.argsOf('session/create').last, {
        'request': {'workspaceId': 'ws-3'},
      });
    });

    testWidgets('lists that never arrive still let the conversation start', (tester) async {
      final host = sampleWorkspaceHost();
      final container = await pumpOn(tester, host, workspaceHost(host, local: false), [
        workspacesProvider.overrideWith(_LateWorkspaces.new),
      ]);

      final created = container.read(sessionsProvider.notifier).create();
      await tester.pump(const Duration(seconds: 3));
      await _settle(tester);
      await created;
      expect(host.argsOf('session/create').last, {'request': <String, Object?>{}});
    });

    testWidgets('a remote host with its own directory keeps it', (tester) async {
      final host = sampleWorkspaceHost();
      final container = await pumpOn(tester, host, workspaceHost(host, local: false, workingDirectory: '/srv/work'));
      expect(container.read(recentWorkspaceForNewChatProvider), isNull);

      await container.read(sessionsProvider.notifier).create();
      expect(host.argsOf('session/create').last, {
        'request': {'cwd': '/srv/work'},
      });
    });

    testWidgets('this phone keeps its own default directory', (tester) async {
      final host = sampleWorkspaceHost();
      final container = await pumpOn(tester, host, workspaceHost(host));
      expect(container.read(recentWorkspaceForNewChatProvider), isNull);
      expect(container.read(newChatInHostDefaultProvider), isFalse);
    });

    testWidgets('a remote host with no workspace at all runs it in the host default, and says so', (tester) async {
      final host = FakeWorkspaceHost();
      final container = await pumpOn(tester, host, workspaceHost(host, local: false));
      expect(container.read(recentWorkspaceForNewChatProvider), isNull);
      expect(container.read(newChatInHostDefaultProvider), isTrue);

      await container.read(sessionsProvider.notifier).create();
      expect(host.argsOf('session/create').last, {'request': <String, Object?>{}});
    });
  });

  group('small screen, large text: nothing overflows', () {
    final screens = <String, (Widget Function(), String?)>{
      'drawer + switcher sheet': (
        () => HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
        'switcher',
      ),
      'browser': (() => const DirectoryBrowserPage(start: '/root/code', confirmLabel: '添加'), null),
      'management page + sheet': (() => const WorkspacesPage(), 'dsh-app'),
    };
    for (final MapEntry(key: name, value: (build, tap)) in screens.entries) {
      testWidgets(name, (tester) async {
        tester.view.devicePixelRatio = 2;
        tester.view.physicalSize = const Size(320 * 2, 568 * 2);
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          goldenApp(
            home: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.3)),
                child: build(),
              ),
            ),
            brightness: Brightness.light,
            overrides: workspaceOverrides(sampleWorkspaceHost()),
          ),
        );
        await _settle(tester);
        expect(tester.takeException(), isNull);
        if (tap == 'switcher') {
          await _openSwitcher(tester);
        } else if (tap != null) {
          await tester.tap(find.text(tap).first);
          await _settle(tester);
        }
        expect(tester.takeException(), isNull);
      });
    }
  });
}

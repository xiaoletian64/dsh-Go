// The drawer's folder and multi-select flows against an in-memory host:
// create a folder, file a conversation in it (and undo), delete a folder
// (and undo), filter, and bulk archive with undo.
//
//   flutter test test/drawer/drawer_flows_test.dart

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/notify_state.dart' show notifyPrefsProvider, resultMuteKey;
import 'package:dsh_app/state/reply_versions_state.dart';
import 'package:dsh_app/state/session_attention_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/common/capsule_chip.dart';
import 'package:dsh_app/ui/settings/appearance/icon_shortcut_sheet.dart';
import 'package:dsh_app/ui/shell/drawer/drawer_filter_bar.dart';
import 'package:dsh_app/ui/shell/drawer/folder_header.dart';
import 'package:dsh_app/ui/shell/drawer/folder_sheets.dart';
import 'package:dsh_app/ui/shell/drawer/selection_bars.dart';
import 'package:dsh_app/ui/shell/drawer/session_tile.dart';
import 'package:dsh_app/ui/shell/home_shell.dart';
import 'package:dsh_client/dsh_client.dart' show DshRemoteException, RpcError, RpcResult;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import '../workspace/support.dart';
import 'support.dart';

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 450));
  await tester.pump(const Duration(milliseconds: 450));
}

class _UnavailableHost extends DrawerHost {
  bool ready = false;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (!ready && endpoint == 'session/list') {
      return RpcError(const DshRemoteException('gateway/service-unavailable', 'internal diagnostic'));
    }
    return super.call(endpoint, args, timeout: timeout);
  }
}

Future<(DrawerHost, ProviderContainer)> _start(
  WidgetTester tester, {
  Map<String, Object> prefs = const {},
  Map<String, PendingKind> pending = const {},
  String? os,
  DrawerHost? server,
  Set<String>? unread,
  List<String> pins = const ['s3'],
}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final host = server ?? DrawerHost();
  final midnight = DateTime(DateTime.now().year, DateTime.now().month, DateTime.now().day);
  host.seedSession('s1', '修复登录按钮', midnight.add(const Duration(seconds: 3)), running: true);
  host.seedSession('s2', '深色模式', midnight.add(const Duration(seconds: 2)));
  host.seedSession('s3', 'proot 入门', midnight.add(const Duration(seconds: 1)));
  host.pinned = [...pins];
  usePhoneSurface(tester);
  await tester.pumpWidget(
    goldenApp(
      brightness: Brightness.light,
      home: HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
      overrides: [
        ...workspaceOverrides(host, prefs: const WorkspacePrefs(loaded: true), current: 's2'),
        if (unread != null) unreadSessionIdsProvider.overrideWithValue(unread),
        pendingInteractionsProvider.overrideWith(() => FixedPending(pending)),
        if (os != null) operatingSystemProvider.overrideWithValue(os),
      ],
    ),
  );
  await _settle(tester);
  final container = ProviderScope.containerOf(tester.element(find.byType(HomeShell)));
  final client = container.read(activeConnectionProvider).value!.client;
  addTearDown(client.close);
  return (host, container);
}

Finder _tile(String title) => find.widgetWithText(SessionTile, title);

void main() {
  testWidgets('session list explains a missing host service and retries without exposing raw diagnostics', (
    tester,
  ) async {
    final host = _UnavailableHost();
    await _start(tester, server: host);
    expect(find.text('引擎服务未就绪，请查看日志或导出诊断包'), findsOneWidget);
    expect(find.textContaining('internal diagnostic'), findsNothing);
    host.ready = true;
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(_tile('深色模式'), findsOneWidget);
  });

  testWidgets('mute and restore results for the pressed conversation without switching chats (#3803)', (tester) async {
    final (_, container) = await _start(tester);
    Future<void> choose(String label) async {
      await tester.longPress(_tile('proot 入门'));
      await _settle(tester);
      await tester.ensureVisible(find.text(label));
      await tester.tap(find.text(label));
      await _settle(tester);
      expect(container.read(currentSessionProvider), 's2');
    }

    await choose('静音结果通知');
    expect(container.read(notifyPrefsProvider).mutedResults, {resultMuteKey(HostRef.local, 's3')});
    await choose('恢复结果通知');
    expect(container.read(notifyPrefsProvider).mutedResults, isEmpty);
  });

  testWidgets('session mute cannot cross a host switch while the menu is open (#3803)', (tester) async {
    final (_, container) = await _start(tester);
    await tester.longPress(_tile('proot 入门'));
    await _settle(tester);
    container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    container.read(activeHostProvider.notifier).select(HostRef.local);
    await _settle(tester);
    final mute = find.text('静音结果通知');
    await tester.ensureVisible(mute);
    await tester.tap(mute);
    await _settle(tester);
    expect(container.read(notifyPrefsProvider).mutedResults, isEmpty);
  });

  for (final os in ['android', 'ios', 'ohos']) {
    testWidgets('$os keeps archive reachable and only Android offers chat shortcuts', (tester) async {
      await _start(tester, os: os);
      await tester.longPress(_tile('修复登录按钮'));
      await _settle(tester);
      expect(find.text('添加图片快捷方式到桌面'), os == 'android' ? findsOneWidget : findsNothing);
      final archive = find.text('归档');
      await tester.ensureVisible(archive);
      await _settle(tester);
      expect(archive.hitTestable(), findsOneWidget);
    });
  }

  for (final remove in [false, true]) {
    testWidgets('pressed row shortcut expires on ${remove ? 'deletion' : 'host round trip'}', (tester) async {
      final (host, container) = await _start(tester, os: 'android');
      await tester.longPress(_tile('修复登录按钮'));
      await _settle(tester);
      final picture = find.text('添加图片快捷方式到桌面');
      await tester.ensureVisible(picture);
      await tester.tap(picture);
      await _settle(tester);
      final sheet = tester.widget<IconShortcutSheet>(find.byType(IconShortcutSheet));
      expect(sheet.chat!.sessionId, 's1');
      expect(sheet.chat!.host, HostRef.local);
      expect(sheet.isCurrent!(), isTrue);
      if (remove) {
        host.sessions.removeWhere((row) => row['sessionId'] == 's1');
        await container.read(sessionsProvider.notifier).refresh();
      } else {
        container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
        container.read(activeHostProvider.notifier).select(HostRef.local);
      }
      await _settle(tester);
      expect(sheet.isCurrent!(), isFalse);
    });
  }

  testWidgets('a folder can start a new chat without creating an empty engine session', (tester) async {
    final (host, container) = await _start(
      tester,
      prefs: storedView(
        const DrawerView(
          loaded: true,
          folders: [DrawerFolder(id: 'f1', name: '工作')],
        ),
      ),
    );
    await tester.longPress(find.widgetWithText(DrawerFolderHeader, '工作'));
    await _settle(tester);
    await tester.tap(find.text('新对话').last);
    await _settle(tester);
    expect(container.read(currentSessionProvider), isNull);
    expect(container.read(pendingSessionFolderProvider), 'f1');
    expect(host.argsOf('session/create'), isEmpty);

    container.read(currentSessionProvider.notifier).select('s2');
    expect(container.read(pendingSessionFolderProvider), isNull);
  });

  testWidgets('an unread earlier edit stays out of both the badge and the filtered list', (tester) async {
    final (_, container) = await _start(tester, unread: {'s3'});
    final versions = container.read(replyVersionsProvider.notifier);
    await versions.recordFork(
      HostRef.local,
      parentSessionId: 's3',
      parentPromptSeq: 1,
      childSessionId: 's2',
      childPromptSeq: 2,
      edited: true,
    );
    await versions.select(HostRef.local, 's2');
    await _settle(tester);
    expect(_tile('深色模式'), findsOneWidget);
    expect(_tile('proot 入门'), findsNothing);
    expect(find.text('未读 1'), findsNothing);
    container.read(drawerFilterProvider.notifier).set(DrawerFilter.unread);
    await _settle(tester);
    expect(_tile('深色模式'), findsNothing);
    expect(_tile('proot 入门'), findsNothing);

    // Expanding the group restores the old unread fork without writing a read receipt.
    await container.read(drawerViewProvider.notifier).setGroupVersions(false);
    await _settle(tester);
    expect(find.text('未读 1'), findsOneWidget);
    expect(_tile('proot 入门'), findsOneWidget);
    expect(container.read(unreadSessionIdsProvider), {'s3'});
    expect(container.read(currentSessionProvider), 's2');
    expect(container.read(replyVersionsProvider).requireValue.sessionIdsFor('s2'), {'s2', 's3'});
  });

  testWidgets('#3638 grouping can be switched off and back on without losing versions or pins', (tester) async {
    final (_, container) = await _start(tester);
    await container
        .read(replyVersionsProvider.notifier)
        .recordFork(HostRef.local, parentSessionId: 's2', parentPromptSeq: 1, childSessionId: 's3', childPromptSeq: 2);
    await _settle(tester);
    int visibleVersions() => _tile('深色模式').evaluate().length + _tile('proot 入门').evaluate().length;
    Future<void> toggle() async {
      await tester.tap(find.byType(DrawerViewButton));
      await _settle(tester);
      await tester.tap(find.text('折叠同组对话版本'));
      await _settle(tester);
      Navigator.of(tester.element(find.text('折叠同组对话版本'))).pop();
      await _settle(tester);
    }

    expect(visibleVersions(), 1);
    await toggle();
    expect(visibleVersions(), 2);
    expect(container.read(workspacesProvider).pinnedSessionIds, contains('s3'));
    expect(container.read(replyVersionsProvider).requireValue.sessionIdsFor('s2'), {'s2', 's3'});
    await toggle();
    expect(visibleVersions(), 1);
    expect(container.read(workspacesProvider).pinnedSessionIds, contains('s3'));
    expect(container.read(currentSessionProvider), 's2');
  });

  testWidgets('chat times follow the drawer option without displacing a live marker or changing row height', (
    tester,
  ) async {
    final (_, container) = await _start(tester);
    final idle = _tile('深色模式');
    final active = _tile('修复登录按钮');
    final height = tester.getSize(idle).height;
    expect(tester.widget<SessionTile>(idle).time, isNull);
    await tester.tap(find.byType(DrawerViewButton));
    await _settle(tester);
    await tester.tap(find.text('显示对话时间'));
    await _settle(tester);
    await tester.tapAt(const Offset(10, 64));
    await _settle(tester);
    final settings = DrawerView.fromJson(container.read(drawerViewProvider).toJson());
    expect(settings.showTimes, isTrue);
    final date = tester.widget<SessionTile>(idle).time!;
    expect(find.descendant(of: idle, matching: find.text(date)), findsOneWidget);
    expect(find.descendant(of: active, matching: find.text(date)), findsNothing);
    expect(tester.getSize(idle).height, height);
    expect(tester.getSize(active).height, height);
  });

  testWidgets('the folder editor asks before typed text or a picked mark is dropped', (tester) async {
    await _start(tester);
    Future<void> open() async {
      await tester.tap(find.byType(DrawerViewButton));
      await _settle(tester);
      await tester.tap(find.text('新建文件夹'));
      await _settle(tester);
      expect(find.byType(FolderEditorSheet), findsOneWidget);
    }

    // Untouched: back just closes it.
    await open();
    await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(find.byType(FolderEditorSheet), findsNothing);

    await open();
    await tester.enterText(find.byType(TextField), '工作');
    await tester.pump();
    await tester.binding.handlePopRoute();
    await _settle(tester);
    await tester.tap(find.text(appL10n.botsKeepEditing));
    await _settle(tester);
    expect(find.text('工作'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await _settle(tester);
    await tester.tap(find.text(appL10n.botsDiscard));
    await _settle(tester);
    expect(find.byType(FolderEditorSheet), findsNothing);
  });

  testWidgets('新建文件夹 from the options sheet, then file a conversation in it and undo', (tester) async {
    final (_, container) = await _start(tester);
    await tester.tap(find.byType(DrawerViewButton));
    await _settle(tester);
    await tester.tap(find.text('新建文件夹'));
    await _settle(tester);
    await tester.enterText(find.byType(TextField), '工作');
    await tester.pump();
    await tester.tap(find.text('创建'));
    await _settle(tester);
    expect(find.widgetWithText(DrawerFolderHeader, '工作'), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('drawer.view.local.local'), contains('工作'));

    await tester.longPress(_tile('深色模式'));
    await _settle(tester);
    await tester.tap(find.text('移到文件夹'));
    await _settle(tester);
    await tester.tap(find.text('工作').last);
    await _settle(tester);
    final folderId = container.read(drawerViewProvider).folders.single.id;
    expect(container.read(drawerViewProvider).folderOf, {'s2': folderId});
    expect(find.text('已移到「工作」'), findsOneWidget);
    // Inside the folder: one indent in.
    final header = tester.getRect(find.widgetWithText(DrawerFolderHeader, '工作'));
    final title = tester.getRect(find.descendant(of: _tile('深色模式'), matching: find.text('深色模式')));
    expect(title.top, greaterThan(header.top));

    await tester.tap(find.text('撤销'));
    await _settle(tester);
    expect(container.read(drawerViewProvider).folderOf, isEmpty);
  });

  testWidgets('deleting a folder keeps its conversations; undo brings it back', (tester) async {
    final (_, container) = await _start(
      tester,
      prefs: storedView(
        const DrawerView(
          loaded: true,
          folders: [
            DrawerFolder(id: 'f1', name: '工作', sessionIds: ['s1']),
          ],
        ),
      ),
    );
    await tester.longPress(find.widgetWithText(DrawerFolderHeader, '工作'));
    await _settle(tester);
    await tester.tap(find.text('删除文件夹'));
    await _settle(tester);
    expect(find.byType(DrawerFolderHeader), findsNothing);
    expect(_tile('修复登录按钮'), findsOneWidget);
    await tester.tap(find.text('撤销'));
    await _settle(tester);
    expect(find.widgetWithText(DrawerFolderHeader, '工作'), findsOneWidget);
    expect(container.read(drawerViewProvider).folderOf, {'s1': 'f1'});
  });

  testWidgets('move a pin up and down without repinning on the host', (tester) async {
    final (host, container) = await _start(tester, pins: ['s2', 's3']);
    double y(String title) => tester.getCenter(_tile(title)).dy;
    expect(y('proot 入门'), greaterThan(y('深色模式')));
    await tester.longPress(_tile('proot 入门'));
    await _settle(tester);
    expect(find.byTooltip('下移置顶对话'), findsNothing);
    await tester.tap(find.byTooltip('上移置顶对话'));
    await _settle(tester);
    expect(y('proot 入门'), lessThan(y('深色模式')));
    await tester.longPress(_tile('proot 入门'));
    await _settle(tester);
    expect(find.byTooltip('上移置顶对话'), findsNothing);
    await tester.tap(find.byTooltip('下移置顶对话'));
    await _settle(tester);
    expect(y('proot 入门'), greaterThan(y('深色模式')));
    expect(host.argsOf('workspace/pinSession'), isEmpty);
    expect(host.argsOf('workspace/unpinSession'), isEmpty);
    expect(container.read(currentSessionProvider), 's2');
  });

  testWidgets('pin header hides only top-level pins and clears their selection', (tester) async {
    final (host, container) = await _start(tester);
    final header = find.byType(DrawerPinnedHeader);
    expect(find.descendant(of: header, matching: find.text('1')), findsOneWidget);
    final selection = container.read(drawerSelectionProvider.notifier);
    selection.start('s3');
    selection.toggle('s2');
    await _settle(tester);
    await tester.tap(header);
    await _settle(tester);
    expect(_tile('proot 入门'), findsNothing);
    expect(container.read(drawerSelectionProvider), {'s2'});
    await tester.tap(find.text('全选'));
    await _settle(tester);
    expect(container.read(drawerSelectionProvider), {'s1', 's2'});
    expect(container.read(drawerViewProvider).pinnedCollapsed, isTrue);
    await tester.tap(header);
    await _settle(tester);
    expect(_tile('proot 入门'), findsOneWidget);
    expect(host.pinned, ['s3']);
    expect(host.argsOf('workspace/unpinSession'), isEmpty);
  });

  testWidgets('copy the long-pressed session ID without opening it', (tester) async {
    final (_, container) = await _start(tester);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    await tester.longPress(_tile('proot 入门'));
    await _settle(tester);
    await tester.tap(find.text('复制对话 ID'));
    await _settle(tester);
    expect(copied, 's3');
    expect(container.read(currentSessionProvider), 's2');
  });

  testWidgets('filters: 运行中 and 待确认 show only their matches, or say there are none', (tester) async {
    await _start(tester, pending: {'s3': PendingKind.approval});
    expect(find.descendant(of: _tile('proot 入门'), matching: find.text('待确认')), findsOneWidget);
    await tester.tap(find.widgetWithText(CapsuleChoiceChip, '运行中'));
    await _settle(tester);
    expect(_tile('修复登录按钮'), findsOneWidget);
    expect(_tile('深色模式'), findsNothing);
    await tester.tap(find.widgetWithText(CapsuleChoiceChip, '待确认 1'));
    await _settle(tester);
    expect(_tile('proot 入门'), findsOneWidget);
    expect(_tile('修复登录按钮'), findsNothing);
    await tester.tap(find.widgetWithText(CapsuleChoiceChip, '未读'));
    await _settle(tester);
    expect(find.text('没有未读对话'), findsOneWidget);
    await tester.tap(find.widgetWithText(CapsuleChoiceChip, '已完成'));
    await _settle(tester);
    expect(_tile('深色模式'), findsOneWidget);
    expect(_tile('修复登录按钮'), findsNothing);
    expect(_tile('proot 入门'), findsNothing);
  });

  testWidgets('multi-select: delayed archive undo keeps folders, pin and the open one without Host writes', (
    tester,
  ) async {
    final (host, container) = await _start(
      tester,
      prefs: storedView(
        const DrawerView(
          loaded: true,
          folders: [
            DrawerFolder(id: 'f1', name: '工作', sessionIds: ['s2', 's3']),
          ],
        ),
      ),
    );
    await tester.tap(find.byType(DrawerViewButton));
    await _settle(tester);
    await tester.tap(find.text('多选'));
    await _settle(tester);
    expect(find.byType(SelectionActionBar), findsOneWidget);
    await tester.tap(_tile('深色模式'));
    await tester.tap(_tile('proot 入门'));
    await tester.pump();
    expect(find.text('已选 2 个'), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('归档')));
    await _settle(tester);
    expect(host.argsOf('workspace/archiveSession'), isEmpty);
    expect(host.argsOf('workspace/unarchiveSession'), isEmpty);
    expect(find.text('已归档 2 个对话'), findsOneWidget);
    expect(host.pinned, ['s3']);
    expect(container.read(drawerViewProvider).folderOf, {'s2': 'f1', 's3': 'f1'});
    expect(container.read(drawerSelectionProvider), isNull);
    expect(container.read(currentSessionProvider), isNull);
    expect(_tile('深色模式'), findsNothing);

    await tester.tap(find.text('撤销'));
    await _settle(tester);
    await tester.pump(const Duration(seconds: 5));
    expect(host.argsOf('workspace/archiveSession'), isEmpty);
    expect(host.argsOf('workspace/unarchiveSession'), isEmpty);
    expect(host.argsOf('workspace/pinSession'), isEmpty);
    expect(host.archived, isEmpty);
    expect(host.pinned, ['s3']);
    expect(container.read(drawerViewProvider).folderOf, {'s2': 'f1', 's3': 'f1'});
    expect(find.widgetWithText(DrawerFolderHeader, '工作'), findsOneWidget);
    expect(container.read(currentSessionProvider), 's2');
    expect(_tile('深色模式'), findsOneWidget);
  });

  testWidgets('long press 多选 starts with that row; 完成 ends it', (tester) async {
    final (_, container) = await _start(tester);
    await tester.longPress(_tile('深色模式'));
    await _settle(tester);
    await tester.tap(find.text('多选'));
    await _settle(tester);
    expect(container.read(drawerSelectionProvider), {'s2'});
    await tester.tap(find.byType(DoneButton));
    await _settle(tester);
    expect(container.read(drawerSelectionProvider), isNull);
  });
}

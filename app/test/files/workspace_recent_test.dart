import 'dart:async';

import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/workspace_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart' show AttachButton;
import 'package:dsh_app/ui/files/files_page.dart';
import 'package:dsh_app/ui/session/workspace_files.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';
import 'support/files_harness.dart';

Future<void> _back(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await pumpFrames(tester, 20);
}

Future<void> _visitNestedFile(WidgetTester tester) async {
  await tester.tap(find.text('lib'));
  await pumpFrames(tester, 12);
  await tester.tap(find.text('main.dart'));
  await pumpFrames(tester, 20);
  expect(tester.widget<FilePreviewPage>(find.byType(FilePreviewPage)).path, '/root/work/lib/main.dart');
  await _back(tester);
  await _back(tester);
}

void main() {
  setUpAll(loadTestFonts);

  test('visits are recent first, deduplicated and scoped to the connection, session and root', () async {
    HostConnection? connection = fakeConnection;
    var root = '/work';
    final scope = ProviderContainer(
      overrides: [
        activeConnectionProvider.overrideWith((ref) => AsyncData(connection)),
        workspaceRootProvider.overrideWith((ref, id) => root),
      ],
    );
    addTearDown(scope.dispose);
    final visible = recentWorkspaceFilesProvider('s1');
    scope.listen(visible, (_, _) {});
    final history = scope.read(workspaceVisitsProvider.notifier);
    void open(int i) => history.opened((sessionId: 's1', root: root, relative: 'lib/$i'));
    for (var i = 0; i < 7; i++) {
      open(i);
    }
    open(4);
    expect(scope.read(visible).map((v) => v.relative), ['lib/4', 'lib/6', 'lib/5', 'lib/3', 'lib/2']);
    expect(scope.read(recentWorkspaceFilesProvider('s2')), isEmpty);
    root = '/changed';
    scope.invalidate(workspaceRootProvider('s1'));
    expect(scope.read(visible), isEmpty);
    open(1);
    expect(scope.read(visible).single.relative, 'lib/1');
    connection = null;
    scope.invalidate(activeConnectionProvider);
    await scope.pump();
    expect(scope.read(workspaceVisitsProvider), isEmpty);
  });

  testWidgets('root shortcut reopens a nested file and clearing history keeps the file', (tester) async {
    usePhoneView(tester);
    final workspace = sampleWorkspace();
    await tester.pumpWidget(filesApp(const WorkspaceFilesPage(sessionId: 's1'), workspace));
    await pumpFrames(tester, 12);
    expect(find.text('最近查看'), findsNothing);
    await _visitNestedFile(tester);
    expect(find.text('最近查看'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('workspace-recent-lib/main.dart')));
    await pumpFrames(tester, 20);
    expect(tester.widget<FilePreviewPage>(find.byType(FilePreviewPage)).path, '/root/work/lib/main.dart');
    await _back(tester);
    await tester.tap(find.byTooltip('清除本对话的文件浏览记录'));
    await pumpFrames(tester, 8);
    expect(find.text('最近查看'), findsNothing);
    await _visitNestedFile(tester);
  });

  testWidgets('hiding dot folders also hides their recent shortcuts without another listing', (tester) async {
    usePhoneView(tester);
    final workspace = MemoryWorkspace(files: {'.cache/log.txt': 'note', 'file.txt': 'hello'});
    await tester.pumpWidget(filesApp(const WorkspaceFilesPage(sessionId: 's1'), workspace));
    await pumpFrames(tester, 12);
    await tester.tap(find.text('.cache'));
    await pumpFrames(tester, 12);
    await tester.tap(find.text('log.txt'));
    await pumpFrames(tester, 20);
    await _back(tester);
    await _back(tester);
    expect(find.text('最近查看'), findsOneWidget);
    final count = workspace.calls.length;
    await tester.tap(find.byTooltip('排序与显示'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckedPopupMenuItem<VoidCallback>, '显示隐藏文件和文件夹'));
    await tester.pumpAndSettle();
    expect(find.text('最近查看'), findsNothing);
    expect(find.text('.cache/log.txt'), findsNothing);
    expect(workspace.calls, hasLength(count));
  });

  testWidgets('the plus panel can resume preview without sending or replacing a draft', (tester) async {
    usePhoneView(tester);
    mockClipboard(tester);
    final workspace = sampleWorkspace();
    final harness = ChatHarness(
      session: 's1',
      extra: [
        workspaceSourceProvider.overrideWith((ref, id) => workspace),
        workspaceRootProvider.overrideWith((ref, id) => workspace.root),
      ],
    );
    await tester.pumpWidget(testApp(const ChatScreen(), overrides: harness.overrides));
    await pumpFrames(tester, 12);
    await tester.enterText(find.byType(TextField), 'draft question');
    final nav = Navigator.of(tester.element(find.byType(ChatScreen)));
    unawaited(nav.push(WorkspaceFilesPage.route('s1')));
    await pumpFrames(tester, 20);
    await _visitNestedFile(tester);
    await _back(tester);
    await tester.tap(find.byType(AttachButton));
    await pumpFrames(tester, 12);
    expect(find.text('最近查看'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('workspace-recent-lib/main.dart')));
    await pumpFrames(tester, 24);
    expect(tester.widget<FilePreviewPage>(find.byType(FilePreviewPage)).path, '/root/work/lib/main.dart');
    await _back(tester);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'draft question');
    expect(harness.controllers['s1']!.sent, isEmpty);
  });
}

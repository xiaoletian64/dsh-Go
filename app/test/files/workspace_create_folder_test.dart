import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/files/files_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';
import '../workspace/support.dart';
import 'support/files_harness.dart';

Future<MemoryWorkspace> _showFiles(
  WidgetTester tester,
  FakeWorkspaceHost host, {
  bool remote = false,
  bool knownRoot = true,
}) async {
  usePhoneView(tester);
  final ws = sampleWorkspace();
  final connection = HostConnection(
    client: DshClient.withCarrier(host),
    isLocal: !remote,
    kind: remote ? HostKind.relay : HostKind.local,
  );
  await tester.pumpWidget(
    filesApp(
      const WorkspaceFilesPage(sessionId: 's1'),
      ws,
      connection: connection,
      knownRoot: knownRoot,
    ),
  );
  await pumpFrames(tester, 8);
  return ws;
}

void main() {
  testWidgets('new folder targets the open directory and relists after success', (tester) async {
    final host = FakeWorkspaceHost(folders: ['/root/work/lib']);
    final ws = await _showFiles(tester, host);
    await tester.tap(find.text('lib'));
    await pumpFrames(tester, 8);
    await tester.tap(find.byTooltip('新建文件夹'));
    await pumpFrames(tester, 6);
    expect(find.text('在「/root/work/lib」里'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '../elsewhere');
    await tester.tap(find.text('创建'));
    await pumpFrames(tester, 4);
    expect(host.argsOf('directoryPicker/createDirectory'), isEmpty);
    await tester.enterText(find.byType(TextField).last, 'drafts');
    await tester.tap(find.text('创建'));
    await pumpFrames(tester, 8);
    expect(host.argsOf('directoryPicker/createDirectory'), [
      {'path': '/root/work/lib', 'name': 'drafts'},
    ]);
    expect(ws.calls.where((s) => s == 'list lib').length, greaterThan(1));
    expect(find.text('main.dart'), findsOneWidget);
  });

  testWidgets('Remote checks the exact folder grant and reports conflicts from the Host', (tester) async {
    final host = FakeWorkspaceHost(folders: ['/root/work/lib/drafts'])..createByPath['/root/work/lib'] = true;
    await _showFiles(tester, host, remote: true);
    expect(find.byTooltip('新建文件夹'), findsNothing);
    await tester.tap(find.text('lib'));
    await pumpFrames(tester, 8);
    await tester.tap(find.byTooltip('新建文件夹'));
    await pumpFrames(tester, 6);
    await tester.enterText(find.byType(TextField).last, 'drafts');
    await tester.tap(find.text('创建'));
    await pumpFrames(tester, 8);
    expect(find.text('已经有同名的文件夹'), findsOneWidget);
  });

  testWidgets('a folder dialog stays bound to the Host that opened it', (tester) async {
    usePhoneView(tester);
    final ws = sampleWorkspace();
    final first = FakeWorkspaceHost();
    final next = FakeWorkspaceHost();
    Widget page(FakeWorkspaceHost host) =>
        filesApp(const WorkspaceFilesPage(sessionId: 's1'), ws, connection: workspaceHost(host));
    await tester.pumpWidget(page(first));
    await pumpFrames(tester, 8);
    await tester.tap(find.byTooltip('新建文件夹'));
    await pumpFrames(tester, 6);
    await tester.enterText(find.byType(TextField).last, 'drafts');
    await tester.pumpWidget(page(next));
    await tester.tap(find.text('创建'));
    await pumpFrames(tester, 8);
    expect(first.argsOf('directoryPicker/createDirectory'), isEmpty);
    expect(next.argsOf('directoryPicker/createDirectory'), isEmpty);
  });

  testWidgets('no creation affordance for a read-only carrier', (tester) async {
    final host = FakeWorkspaceHost(canCreate: false);
    await _showFiles(tester, host);
    expect(find.byTooltip('新建文件夹'), findsNothing);
    expect(host.calls, isEmpty);
  });

  testWidgets('without the workspace root no absolute parent can be requested', (tester) async {
    final host = FakeWorkspaceHost();
    await _showFiles(tester, host, knownRoot: false);
    expect(find.byTooltip('新建文件夹'), findsNothing);
    expect(host.calls, isEmpty);
  });
}

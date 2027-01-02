import 'dart:async';

import 'package:dsh_app/state/app_info.dart';
import 'package:dsh_app/state/star_prompt.dart' show starLinkOpenerProvider;
import 'package:dsh_app/ui/common/app_sheet.dart';
import 'package:dsh_app/ui/settings/issue_draft.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';

void main() {
  testWidgets('copy and open hands GitHub a clean new issue URL only after the clipboard succeeds', (tester) async {
    usePhoneView(tester);
    final copied = <String>[];
    final links = <Uri>[];
    var reject = true;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        if (reject) throw PlatformException(code: 'clipboard-locked');
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    await tester.pumpWidget(
      testApp(
        const Scaffold(body: IssueDraftRow(platform: 'android')),
        overrides: [
          starLinkOpenerProvider.overrideWithValue((url) async {
            links.add(url);
            return false;
          }),
        ],
      ),
    );
    await tester.tap(find.text('起草 GitHub 反馈'));
    await pumpFrames(tester);
    await tester.enterText(find.byType(TextField), '网络切换问题\napiKey=sk-private-secret-123456789');
    await tester.tap(find.text('复制并打开 GitHub'));
    await pumpFrames(tester);
    expect(find.text('没能完成，再试一次'), findsOneWidget);
    expect(copied, isEmpty);
    expect(links, isEmpty);
    reject = false;
    await tester.tap(find.text('复制并打开 GitHub'));
    await pumpFrames(tester);
    expect(copied.single, contains('网络切换问题'));
    expect(copied.single, isNot(contains('private-secret')));
    expect(links.single.toString(), '${AppInfo.officialRepoUrl}/issues/new');
    expect(find.text('已复制 · 没能打开浏览器'), findsOneWidget);
    expect(find.byType(SheetHeader), findsNothing);
  });

  testWidgets('a late clipboard reply never closes the diagnostics page behind the sheet', (tester) async {
    usePhoneView(tester);
    final done = Completer<void>();
    var requests = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        requests++;
        await done.future;
      }
      return null;
    });
    await tester.pumpWidget(testApp(const Scaffold(body: Text('Home'))));
    final navigator = Navigator.of(tester.element(find.text('Home')));
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => const Scaffold(body: IssueDraftRow(platform: 'android')),
        ),
      ),
    );
    await pumpFrames(tester);
    await tester.tap(find.text('起草 GitHub 反馈'));
    await pumpFrames(tester);
    await tester.tap(find.text('复制'));
    await tester.pump();
    expect(requests, 1);
    await tester.tapAt(const Offset(200, 20));
    await pumpFrames(tester);
    expect(find.byType(SheetHeader), findsNothing);
    done.complete();
    await tester.idle();
    await pumpFrames(tester);
    expect(find.byType(IssueDraftRow), findsOneWidget);
    expect(find.byType(SheetHeader), findsNothing);
  });

  testWidgets('a clipboard reply for older text keeps a newer draft open', (tester) async {
    usePhoneView(tester);
    final done = Completer<void>();
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
        await done.future;
      }
      return null;
    });
    await tester.pumpWidget(testApp(const Scaffold(body: IssueDraftRow(platform: 'android'))));
    await tester.tap(find.text('起草 GitHub 反馈'));
    await pumpFrames(tester);
    await tester.enterText(find.byType(TextField), 'first draft');
    await tester.tap(find.text('复制'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'new draft');
    done.complete();
    await pumpFrames(tester);
    expect(find.text('new draft'), findsOneWidget);
    await tester.tap(find.text('复制'));
    await pumpFrames(tester);
    expect(copied, ['first draft', 'new draft']);
    expect(find.byType(SheetHeader), findsNothing);
  });

  testWidgets('feedback stays local until copied, with edits and credential redaction', (tester) async {
    usePhoneView(tester);
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
      return null;
    });
    await tester.pumpWidget(testApp(const Scaffold(body: IssueDraftRow(platform: 'android'))));
    Future<void> open() async {
      await tester.tap(find.text('起草 GitHub 反馈'));
      await pumpFrames(tester);
      expect(find.text(AppInfo.officialRepo), findsOneWidget);
    }

    await open();
    await tester.tapAt(const Offset(200, 20));
    await pumpFrames(tester);
    expect(find.byType(SheetHeader), findsNothing);
    expect(copied, isEmpty);

    await open();
    await tester.enterText(find.byType(TextField), 'half written');
    await tester.pump();
    await tester.tapAt(const Offset(200, 20));
    await pumpFrames(tester);
    expect(find.text('放弃修改？'), findsOneWidget, reason: 'an edited draft is not thrown away by a tap beside it');
    await tester.tap(find.text('继续编辑'));
    await pumpFrames(tester);
    expect(find.text('half written'), findsOneWidget);
    await tester.tapAt(const Offset(200, 20));
    await pumpFrames(tester);
    await tester.tap(find.text('放弃'));
    await pumpFrames(tester);
    expect(find.byType(SheetHeader), findsNothing);

    await open();
    final editor = find.byType(TextField);
    final initial = tester.widget<TextField>(editor).controller!.text;
    expect(initial, contains('## 复现步骤或使用场景'));
    expect(initial, contains('${AppInfo.version} · android'));
    await tester.enterText(editor, '$initial\n打开页面时失败\napiKey=sk-private-secret-123456789');
    expect(copied, isEmpty);
    await tester.tap(find.text('复制'));
    await pumpFrames(tester);
    expect(copied.single, contains('打开页面时失败'));
    expect(copied.single, isNot(contains('private-secret')));
    expect(find.byType(SheetHeader), findsNothing);
  });
}

// The approval card and its notification show the same reason for one request,
// in the interface language.

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/notify/chat_alerts.dart';
import 'package:dsh_app/ui/chat/widgets/approval_card.dart';
import 'package:dsh_app/ui/common/tool_glyph.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

const _request = ApprovalRequest(
  eventId: 'e1',
  sessionId: 's1',
  toolName: 'run_command',
  reason: 'raw reason',
  displayReason: {'zh-CN': '需要联网', 'en': 'Network access is required'},
);

void main() {
  tearDown(() => AppLocale.use(AppLocale.zhCN));

  for (final (locale, label) in [(AppLocale.zhCN, '打开应用或链接'), (AppLocale.en, 'Open an app or link')]) {
    testWidgets('phone MCP shows the action, original ID and reason in $locale (#4274)', (tester) async {
      AppLocale.use(locale);
      const request = ApprovalRequest(
        eventId: 'phone',
        sessionId: 's1',
        toolName: 'mcp__phone__open',
        reason: 'Open the requested app',
      );
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: ApprovalCard(request: request, onRespond: (_, _) async {}),
          ),
        ),
      );
      expect(find.text(appL10n.chatApproveTool(label)), findsOneWidget);
      expect(find.text(request.toolName), findsOneWidget);
      expect(find.textContaining('Open the requested app'), findsOneWidget);
      expect(ToolGlyphs.labelFor(request.toolName), label);
      expect(ToolGlyphs.labelFor('mcp__phone__apps'), appL10n.phoneToolListApps);
      expect(approvalText(request), allOf(contains(label), contains(request.toolName), contains(request.reason!)));
    });
  }

  test('phone MCP aliases only apply to a known action on the phone server (#4274)', () {
    for (final tool in ['open', 'mcp__browser__open', 'mcp__phone__other__open', 'mcp__phone__future']) {
      final request = ApprovalRequest(eventId: 'e', sessionId: 's', toolName: tool);
      expect(ToolGlyphs.labelFor(tool), tool.split('__').last);
      expect(approvalText(request), contains(tool));
      expect(approvalText(request), isNot(contains(appL10n.systemActionsCanOpen)));
    }
  });

  for (final (locale, shown, hidden) in [
    (AppLocale.zhCN, '需要联网', 'Network access is required'),
    (AppLocale.en, 'Network access is required', '需要联网'),
  ]) {
    testWidgets('$locale: card and notification agree', (tester) async {
      AppLocale.use(locale);
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: ApprovalCard(request: _request, onRespond: (_, _) async {}),
          ),
        ),
      );
      expect(find.textContaining(shown), findsOneWidget);
      expect(find.textContaining(hidden), findsNothing);
      expect(approvalText(_request), contains(shown));
      expect(approvalText(_request), isNot(contains(hidden)));
    });
  }

  for (final (width, scale) in [(320.0, 1.0), (288.0, 1.6)]) {
    testWidgets('a long review can be read to its end without moving the decision buttons (#4189, scale $scale)', (
      tester,
    ) async {
      final reason = List.generate(35, (i) => 'Review line $i').join('\n');
      final request = ApprovalRequest(eventId: 'long', sessionId: 's1', toolName: 'bash', reason: reason);
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: SizedBox(
                width: width,
                child: ApprovalCard(request: request, onRespond: (_, _) async => fail('reading is not a decision')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final approve = find.byType(FilledButton).hitTestable();
      final original = tester.getRect(approve);
      final text = find.text(reason);
      expect(tester.widget<Text>(text).maxLines, isNull);
      final viewport = find.ancestor(of: text, matching: find.byType(SingleChildScrollView));
      expect(tester.getRect(text).bottom, greaterThan(tester.getRect(viewport).bottom));
      await tester.fling(viewport, const Offset(0, -150), 3200);
      await tester.pumpAndSettle();
      expect(tester.getRect(text).bottom, closeTo(tester.getRect(viewport).bottom, 1));
      expect(tester.getRect(approve), original);
    });
  }

  testWidgets('a reason in neither language still shows the host original', (tester) async {
    AppLocale.use(AppLocale.en);
    const request = ApprovalRequest(eventId: 'e2', sessionId: 's1', toolName: 'run_command', reason: 'raw reason');
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: ApprovalCard(request: request, onRespond: (_, _) async {}),
        ),
      ),
    );
    expect(find.textContaining('raw reason'), findsOneWidget);
    expect(approvalText(request), contains('raw reason'));
  });
}

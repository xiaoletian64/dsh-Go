import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/state/agents_state.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/step_detail_page.dart';
import 'package:dsh_app/ui/chat/widgets/tool_row.dart';
import 'package:dsh_app/ui/session/session_detail_page.dart' show SubagentsTab;
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';
import 'support/run_info_fixture.dart';

void main() {
  for (final (host, expected) in const [
    (HostRef.relay('r'), true),
    (HostRef.direct('d'), true),
    (HostRef.ssh('s'), false),
    (HostRef.thisComputer, false),
    (HostRef.local, false),
  ]) {
    testWidgets('computer use hints at host consent only while running on ${host.kind}', (tester) async {
      usePhoneView(tester);
      Future<void> show(String name, ToolStatus status) async {
        await tester.pumpWidget(
          testApp(
            Scaffold(
              body: ToolRow(
                item: ToolChatItem(callId: 'c1', name: name, arguments: '{}', status: status),
                onRespond: (_, _) async => fail('a hint is not an approval request'),
              ),
            ),
            overrides: [activeHostProvider.overrideWithBuild((_, _) => host)],
          ),
        );
        await pumpFrames(tester);
      }

      final hint = find.textContaining('在电脑上确认');
      await show('run_code', ToolStatus.running);
      expect(hint, findsNothing);
      await show('cua_run_code', ToolStatus.running);
      expect(hint, expected ? findsOneWidget : findsNothing);
      await show('cua_run_code', ToolStatus.succeeded);
      expect(hint, findsNothing);
    });
  }

  const parent = SubagentParent(
    address: SubagentAddress(parentSessionId: 'parent', childSessionId: 's1'),
    label: 'Worker',
    parentTitle: 'Parent',
  );
  for (final (outcome, label) in [
    (ApprovalOutcome.unavailable, '审批不可用'),
    (ApprovalOutcome.cancelled, '已取消'),
    (ApprovalOutcome.rejected, '已拒绝'),
    (ApprovalOutcome.unknown, '未获批准'),
  ]) {
    final item = ToolChatItem(
      callId: 'c-test',
      name: 'bash',
      arguments: '{"command":"ls"}',
      status: ToolStatus.denied,
      approvalOutcome: outcome,
    );

    testWidgets('the tool row and expanded result report $outcome', (tester) async {
      usePhoneView(tester);
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: ToolRow(item: item, expandByDefault: true, onRespond: (_, _) async => fail('no pending request')),
          ),
        ),
      );
      await pumpFrames(tester);
      expect(find.text(label), findsWidgets);
      if (outcome != ApprovalOutcome.rejected) {
        expect(find.textContaining('已拒绝'), findsNothing);
        expect(find.text(label), findsNWidgets(2));
      }
    });

    testWidgets('the subagent overview reports $outcome', (tester) async {
      usePhoneView(tester);
      final call = ToolChatItem(
        callId: 'c-test',
        name: 'subagent',
        arguments: '{}',
        status: ToolStatus.denied,
        approvalOutcome: outcome,
      );
      final harness = ChatHarness(
        states: {
          's1': ChatState(loading: false, items: [call]),
        },
      );
      await tester.pumpWidget(
        testApp(
          const Scaffold(body: SubagentsTab(sessionId: 's1')),
          overrides: [...harness.overrides, subagentLineageProvider('s1').overrideWithValue(const [])],
        ),
      );
      await pumpFrames(tester);
      expect(find.textContaining(label), findsOneWidget);
    });

    for (final child in [true, false]) {
      testWidgets('tool details report $outcome in a child session: $child', (tester) async {
        usePhoneView(tester);
        final transcript = ChatTranscript();
        for (final line in File(runInfoFixture).readAsLinesSync()) {
          final frame = jsonDecode(line);
          final event = frame['event'];
          if (event?['type'] == 'approval/decided') event['data']['outcome'] = outcome.name;
          if (event?['type'] == 'tool/result' && event['data']['callId'] == 'c-test') {
            event['data']['message']['content'] = [];
          }
          transcript.apply(parseFollowFrame('s1', frame));
        }
        final harness = ChatHarness(
          states: {'s1': ChatState(loading: false, turns: transcript.turns, items: transcript.items)},
        );
        await tester.pumpWidget(
          testApp(
            const StepDetailPage(sessionId: 's1', turn: 1, kind: TraceKind.tool, callId: 'c-test'),
            overrides: [...harness.overrides, subagentParentProvider('s1').overrideWithValue(child ? parent : null)],
          ),
        );
        await pumpFrames(tester, 4);
        expect(find.text(label), findsWidgets);
        expect(find.textContaining(' · $label'), findsOneWidget);
        if (outcome != ApprovalOutcome.rejected) {
          expect(find.textContaining('拒绝'), findsNothing);
        }
        final show = child && outcome == ApprovalOutcome.unavailable;
        expect(find.textContaining('请在主对话重新发起'), show ? findsOneWidget : findsNothing);
      });
    }
  }
}

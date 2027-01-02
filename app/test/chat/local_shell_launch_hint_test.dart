import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/step_detail_page.dart';
import 'package:dsh_app/ui/settings/diagnostics_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';
import 'support/run_info_fixture.dart';
import 'support/sample_chat.dart';

class _ActiveRuntime extends StaticRuntime {
  @override
  LocalRuntimeState build() => const LocalRuntimeState(
    loaded: true,
    status: RuntimeStatus(phase: RuntimePhase.running, currentExecutionMode: 'tawcroot', tawcEngineActive: true),
  );
}

void main() {
  for (final reason in ['Permission denied', 'Exec format error']) {
    testWidgets('a failed run_code sandbox preserves the error and offers diagnostics: $reason', (tester) async {
      usePhoneView(tester);
      final message =
          'Error: code run failed (sandbox-unavailable): Node process exited (125, signal null): landlock-run: exec failed: $reason';
      final item = tool('c-test', 'run_code', {'code': 'return 1'}, status: ToolStatus.failed, result: message);
      final h = ChatHarness(
        runtime: _ActiveRuntime.new,
        states: {
          's1': ChatState(loading: false, turns: runInfoState(finished: true).turns, items: [item]),
        },
      );
      await tester.pumpWidget(
        testApp(
          const StepDetailPage(sessionId: 's1', turn: 1, kind: TraceKind.tool, callId: 'c-test'),
          overrides: [...h.overrides, activeHostProvider.overrideWithBuild((_, _) => HostRef.local)],
        ),
      );
      await pumpFrames(tester, 4);
      expect(find.textContaining('代码沙箱'), findsOneWidget);
      expect(find.widgetWithText(TextButton, '诊断'), findsOneWidget);
      expect(find.textContaining(reason, findRichText: true), findsWidgets);
    });
  }

  const missing = 'Error: cannot start "bash": the program or the working directory does not exist (spawn bash ENOENT)';
  for (final (isLocal, active, state, message, showHint) in [
    (true, true, ToolStatus.failed, missing, true),
    (true, true, ToolStatus.failed, 'Error: spawn bash EACCES', true),
    (false, true, ToolStatus.failed, missing, false),
    (true, false, ToolStatus.failed, missing, false),
    (true, true, ToolStatus.succeeded, missing, false),
    (true, true, ToolStatus.failed, 'ENOENT: open /root/missing', false),
    (true, true, ToolStatus.failed, 'Error: spawn missing-program ENOENT', false),
  ]) {
    testWidgets('local shell hint $isLocal / $active / $state / $message', (tester) async {
      usePhoneView(tester);
      final item = tool('c-test', 'bash', {'command': 'pwd'}, status: state, result: message);
      final h = ChatHarness(
        runtime: active ? _ActiveRuntime.new : StaticRuntime.new,
        states: {
          's1': ChatState(loading: false, turns: runInfoState(finished: true).turns, items: [item]),
        },
      );
      await tester.pumpWidget(
        testApp(
          const StepDetailPage(sessionId: 's1', turn: 1, kind: TraceKind.tool, callId: 'c-test'),
          overrides: [
            ...h.overrides,
            activeHostProvider.overrideWithBuild((_, _) => isLocal ? HostRef.local : const HostRef.ssh('test')),
          ],
        ),
      );
      await pumpFrames(tester, 4);
      expect(find.textContaining('工作目录和执行权限'), showHint ? findsOneWidget : findsNothing);
      expect(find.widgetWithText(TextButton, '诊断'), showHint ? findsOneWidget : findsNothing);
      expect(item.resultText, message);
      if (showHint && message == missing) {
        final open = find.widgetWithText(TextButton, '诊断');
        await tester.ensureVisible(open);
        await tester.tap(open);
        await pumpFrames(tester, 30);
        expect(find.byType(DiagnosticsPage), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });
  }
}

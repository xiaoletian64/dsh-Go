import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/step_detail_page.dart';
import 'package:dsh_app/ui/chat/tool_view.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';
import '../chat/support/run_info_fixture.dart';
import '../chat/support/sample_chat.dart';

void main() {
  const failure =
      'subprocess-local: Windows Job runner exited with exit code 3221225794 '
      'before proving its managed range empty';
  const command = 'dsh web --host 127.0.0.1';
  test('Windows Job runner also reports hexadecimal status in a structured tool failure', () {
    final view = ToolView.of(
      const ToolChatItem(
        callId: 'search',
        name: 'grep',
        arguments: '{}',
        status: ToolStatus.failed,
        failure: ToolFailure('Error', 'COMMAND_FAILED', 'Windows Job runner exited with exit code 0xc0000142'),
      ),
    );
    expect(view.windowsJobInitFailed, isTrue);
  });

  for (final (mode, message, status, show) in [
    (SshDshMode.managed, failure, ToolStatus.failed, true),
    (SshDshMode.attachOnly, failure, ToolStatus.failed, false),
    (null, failure, ToolStatus.failed, false),
    (SshDshMode.managed, 'pwsh exited with exit code 3221225794', ToolStatus.failed, false),
    (SshDshMode.managed, 'Windows Job runner exited with exit code 1', ToolStatus.failed, false),
    (SshDshMode.managed, failure, ToolStatus.succeeded, false),
  ]) {
    testWidgets('Windows tool details for $mode / $status / $message', (tester) async {
      usePhoneView(tester);
      final item = tool('c-test', 'pwsh', {}, status: status, result: message);
      final harness = ChatHarness(
        states: {
          's1': ChatState(loading: false, turns: runInfoState(finished: true).turns, items: [item]),
        },
      );
      await tester.pumpWidget(
        testApp(
          const StepDetailPage(sessionId: 's1', turn: 1, kind: TraceKind.tool, callId: 'c-test'),
          overrides: [
            ...harness.overrides,
            activeHostProvider.overrideWithBuild((_, _) => mode == null ? HostRef.local : const HostRef.ssh('test')),
            hostsProvider.overrideWithBuild(
              (_, _) => HostsState(
                loaded: true,
                ssh: [
                  if (mode != null) SshHostConfig(id: 'test', name: 'test', host: 'host', user: 'user', dshMode: mode),
                ],
              ),
            ),
          ],
        ),
      );
      await pumpFrames(tester, 4);
      expect(find.textContaining(command), show ? findsOneWidget : findsNothing);
      expect(find.textContaining('已有 DSH'), show ? findsOneWidget : findsNothing);
    });
  }
}

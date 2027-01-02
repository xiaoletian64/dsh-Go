import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';
import 'support/sample_chat.dart';

void main() {
  setUpAll(loadTestFonts);

  for (final error in [true, false]) {
    testWidgets('selecting a visible ${error ? 'failure detail' : 'tool result'} keeps the row in place', (
      tester,
    ) async {
      usePhoneView(tester);
      mockClipboard(tester);
      const detail = 'request failed while sending';
      final state = ChatState(
        loading: false,
        items: [
          for (var i = 0; i < 9; i++) user(i, '较早的消息 ${'上一段' * 15}'),
          if (error)
            const NoticeChatItem(
              seq: 10,
              kind: 'error',
              text: detail,
              failure: LlmFailure(code: 'TIMEOUT', message: detail),
            )
          else
            tool('print', 'bash', {'command': 'echo test'}, result: detail),
          for (var i = 11; i < 15; i++) user(i, '后续内容 $i'),
        ],
      );
      final harness = ChatHarness(
        session: 's1',
        states: {'s1': state},
        settings: const AppSettings(
          loaded: true,
          apiKey: testKey,
          foldCompletedTurns: false,
          expandProcessDetails: true,
        ),
      );
      await tester.pumpWidget(testApp(const ChatScreen(), overrides: harness.overrides));
      await pumpFrames(tester, 10);
      if (error) {
        await tester.tap(find.text('模型响应超时'));
        await pumpFrames(tester);
      }
      final field = find.byWidgetPredicate((w) => w is EditableText && w.controller.text.contains(detail));
      final editor = tester.state<EditableTextState>(field);
      final offset = editor.widget.controller.text.indexOf('failed');
      final caret = editor.renderEditable.getLocalRectForCaret(TextPosition(offset: offset));
      final at = editor.renderEditable.localToGlobal(caret.center);
      expect(at.dy, inExclusiveRange(150.0, tester.getTopLeft(find.byType(Composer)).dy - 80));
      await tester.longPressAt(at + const Offset(5, 0));
      await pumpFrames(tester);
      expect(editor.widget.controller.selection.isCollapsed, isFalse);
      // The platform asks to reveal the selection as the handle moves.
      editor.bringIntoView(editor.widget.controller.selection.extent);
      await pumpFrames(tester);
      expect(editor.renderEditable.localToGlobal(caret.center).dy, closeTo(at.dy, 1));
      expect(editor.widget.controller.selection.isCollapsed, isFalse);
    });
  }
}

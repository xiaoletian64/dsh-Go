import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/chat/assistant_text.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/widgets/assistant_message.dart';
import 'package:dsh_app/ui/chat/widgets/foldable_message.dart';
import 'package:dsh_app/ui/chat/widgets/message_selection.dart';
import 'package:dsh_app/ui/chat/widgets/thinking_pill.dart';
import 'package:dsh_app/ui/chat/widgets/user_bubble.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';
import 'support/sample_chat.dart';

void main() {
  setUpAll(loadTestFonts);

  final text = List.generate(12, (i) => 'Paragraph $i').join('\n\n');

  Future<void> show(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(testApp(Scaffold(body: SingleChildScrollView(child: child))));
    await pumpFrames(tester);
  }

  testWidgets('toggling folding updates cached prompts and final replies in an open chat', (tester) async {
    SharedPreferences.setMockInitialValues({});
    usePhoneView(tester);
    mockClipboard(tester);
    final harness = ChatHarness(
      session: 's1',
      states: {
        's1': ChatState(loading: false, items: [user(1, text), assistant(2, text, isFinalAnswer: true)]),
      },
    );
    await tester.pumpWidget(testApp(const ChatScreen(), overrides: harness.overrides));
    await pumpFrames(tester);
    final scope = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
    final settings = scope.read(settingsProvider.notifier);
    expect(find.byType(FoldableMessage), findsNothing);
    await settings.setFoldAfterLines(4);
    await pumpFrames(tester);
    expect(find.text('展开全文'), findsNWidgets(2));
    await settings.setFoldAfterLines(0);
    await pumpFrames(tester);
    expect(find.byType(FoldableMessage), findsNothing);
  });

  for (final isUser in [true, false]) {
    testWidgets('fold long bodies in place without replacing the source (user: $isUser)', (tester) async {
      final message = isUser
          ? UserBubble(text: text, foldAfterLines: 4)
          : AssistantMessage(item: assistant(1, text), showActions: true, foldAfterLines: 4);
      await show(tester, message);
      final fold = find.byType(FoldableMessage);
      final folded = tester.getSize(fold).height;
      expect(tester.widget<MessageSelection>(find.byType(MessageSelection)).text, text);
      await tester.tap(find.text('展开全文'));
      await pumpFrames(tester);
      expect(tester.getSize(fold).height, greaterThan(folded));
      await tester.ensureVisible(find.text('收起'));
      await tester.tap(find.text('收起'));
      await pumpFrames(tester);
      expect(tester.getSize(fold).height, folded);
    });
  }

  testWidgets('short prompts, streams and intermediate replies have no fold action', (tester) async {
    for (final message in [
      const UserBubble(text: '1\n2\n3\n4', foldAfterLines: 4),
      UserBubble(text: text),
      AssistantMessage(item: assistant(1, text, streaming: true), showActions: true, foldAfterLines: 4),
      AssistantMessage(item: assistant(2, text), foldAfterLines: 4),
    ]) {
      await show(tester, message);
      expect(find.text('展开全文'), findsNothing);
    }
  });

  test('automatic speech and translation skip hidden-only replies and preserve examples', () {
    const snapshot =
        'Current runtime context. This snapshot supersedes earlier runtime-context snapshots.\n'
        'Current working directory: "/private"';
    const close = '</｜｜DSML｜｜ invoke>\n</｜｜DSML｜｜ calls>';
    for (final raw in ['<thinking>private</thinking>', snapshot, close]) {
      expect(AssistantText(raw).automaticBody, isEmpty);
    }
    for (final raw in ['Example:\n$close', 'See <thinking>example</thinking>', '```text\n$snapshot\n```']) {
      expect(AssistantText(raw).automaticBody, raw);
    }
  });

  testWidgets('a leading thinking block joins native reasoning without changing the stored item', (tester) async {
    const raw = '<thinking>\nsecond part\n</thinking>\n\nanswer';
    final item = assistant(1, raw, reasoning: 'first part');
    await show(tester, AssistantMessage(item: item));
    expect(tester.widget<ThinkingPill>(find.byType(ThinkingPill)).reasoning, 'first part\n\nsecond part');
    expect(tester.widget<MessageSelection>(find.byType(MessageSelection)).text, 'answer');
    expect(item.text, raw);
  });

  testWidgets('streamed reasoning keeps Markdown indentation and avoids repeating native content', (tester) async {
    await show(tester, AssistantMessage(item: assistant(1, '<thinking>progress', streaming: true)));
    expect(tester.widget<ThinkingPill>(find.byType(ThinkingPill)).active, isTrue);
    expect(find.byType(MessageSelection), findsNothing);

    const response = '<thinking>progress</thinking>\r\n\r\n    answer';
    await show(tester, AssistantMessage(item: assistant(1, response, reasoning: 'progress')));
    expect(tester.widget<ThinkingPill>(find.byType(ThinkingPill)).reasoning, 'progress');
    expect(tester.widget<MessageSelection>(find.byType(MessageSelection)).text, '    answer');
  });

  testWidgets('literal markup, incomplete answers and ordinary prose stay visible', (tester) async {
    for (final message in [
      '<thinking>sample</thinking> is a pair of tags.',
      'Use <thinking>sample</thinking>\nwhen testing.',
      '<thinking>\nA malformed response',
      '用户问：如何展示这个示例？',
    ]) {
      await show(tester, AssistantMessage(item: assistant(1, message)));
      expect(find.byType(ThinkingPill), findsNothing);
      expect(tester.widget<MessageSelection>(find.byType(MessageSelection)).text, message);
    }
  });

  const clock = 'user(Time sampled while preparing turn 2679, step 1: 2026-11-20T14:59:14+08:00)';
  const snapshot = 'Current runtime context. This snapshot supersedes earlier runtime-context snapshots.';
  const contextBlock = '$snapshot\n\n[记忆库]\nCurrent working directory: "/work".\nPrivate working note.';

  test('#1652 keep code and quotes before the first real echo, even when a later snapshot is present', () {
    const code = '````text\r\n```\r\n$clock 示例\r\n````';
    for (final answer in [
      '先运行 `pwd`。',
      r'A literal \` mark `in text`.',
      'Literal ` character.\n\nDone.',
      'Try the following:\r\n$code',
      'A quote follows:\n> Example. $clock quoted\nDone.',
      '    Example. $clock sample\nDone.',
      'Example: ``snippet. $clock quoted``\nDone.',
      '~~~\nuser\n$contextBlock\n~~~',
    ]) {
      final raw = '$answer\n$clock 私有内容 `示例`\nuser\n$contextBlock';
      expect(AssistantText(raw).automaticBody, answer);
      expect(AssistantText(raw).original, raw);
      expect(AssistantText('$answer\r\nuser\r\n$contextBlock').body, answer);
    }
  });

  test('#1652 complete annotations after emoji modifiers and CRLF snapshots stay out of automatic actions', () {
    for (final end in ['❤️', '✌️', '👌🏼', '👍🏿']) {
      final answer = '完成 $end';
      final raw = '$answer $clock private';
      expect(AssistantText(raw).automaticBody, answer);
      expect(AssistantText(raw).original, raw);
      expect(AssistantText('$answer user input').hasContext, isFalse);
    }
    final raw = '<system-reminder>\r\n${contextBlock.replaceAll('\n', '\r\n')}';
    expect(AssistantText(raw).automaticBody, isEmpty);
    expect(AssistantText(raw).original, raw);
  });

  test('#1652 streamed annotations only fold when complete, and never inside examples', () {
    const answer = 'A complete `answer`.';
    for (var end = 1; end < clock.length; end++) {
      final partial = '$answer ${clock.substring(0, end)}';
      expect(AssistantText(partial, streaming: true).hasContext, isFalse);
    }
    expect(AssistantText('$answer $clock', streaming: true).body, answer);
    expect(AssistantText('$answer $clock 后来的内容', streaming: true).body, answer);
    for (final example in [
      'An example: `see. $clock only`',
      '> Quoted. $clock input',
      '    Indented. $clock input',
      '~~~markdown\n$clock input',
      '````text\n```\n$clock\n````',
      'A code span. `\n$clock\n`',
    ]) {
      expect(AssistantText(example, streaming: true).body, example);
    }
  });

  testWidgets('an echoed timed role after the reply can be shown, copied and collapsed', (tester) async {
    const answer = '时间是 `三点五十`。🐟💙';
    const raw = '$answer $clock 睡了吗';
    final item = assistant(1, raw);
    await show(tester, AssistantMessage(item: item, showActions: true));
    String visibleText() => tester.widget<MessageSelection>(find.byType(MessageSelection)).text;
    expect(visibleText(), answer);
    expect(find.textContaining('睡了吗', findRichText: true), findsNothing);
    await tester.tap(find.text('疑似混入上下文，查看原文'));
    await pumpFrames(tester);
    expect(visibleText(), raw);
    await tester.tap(find.text('收起'));
    await pumpFrames(tester);
    expect(visibleText(), answer);
    expect(item.text, raw);
  });

  testWidgets('an entire runtime snapshot is folded only in an assistant reply', (tester) async {
    await show(tester, AssistantMessage(item: assistant(1, contextBlock)));
    expect(find.byType(MessageSelection), findsNothing);
    await tester.tap(find.text('疑似混入上下文，查看原文'));
    await pumpFrames(tester);
    expect(tester.widget<MessageSelection>(find.byType(MessageSelection)).text, contextBlock);
    await show(tester, const UserBubble(text: contextBlock));
    expect(find.text('疑似混入上下文，查看原文'), findsNothing);
    expect(tester.widget<MessageSelection>(find.byType(MessageSelection)).text, contextBlock);
  });

  testWidgets('a user role followed by an echoed runtime snapshot folds only the leaked suffix', (tester) async {
    for (final prefix in ['回复内容\n', '', '另一段\r\n']) {
      final separator = prefix.endsWith('\r\n') ? '\r\n' : '\n';
      final raw = '${prefix}user$separator$contextBlock';
      final item = assistant(1, raw);
      await show(tester, AssistantMessage(item: item, showActions: true));
      final visible = find.byType(MessageSelection);
      if (prefix.isEmpty) {
        expect(visible, findsNothing);
      } else {
        expect(tester.widget<MessageSelection>(visible).text, prefix.trimRight());
      }
      expect(find.textContaining('Private working note.', findRichText: true), findsNothing);
      await tester.tap(find.text('疑似混入上下文，查看原文'));
      await pumpFrames(tester);
      expect(tester.widget<MessageSelection>(visible).text, raw);
      expect(item.text, raw);
      await tester.tap(find.text('收起'));
      await pumpFrames(tester);
    }
  });

  testWidgets('ordinary prompts, technical examples and quotations survive clock/context detection', (tester) async {
    for (final message in [
      'Time sampled while preparing turn 1, step 1: 09:00',
      'What does this mean?\n$contextBlock',
      '$snapshot\n\nThis is the heading alone.',
      'Here is a transcript:\n~~~text\nuser\n$contextBlock\n~~~',
      'A user\n$contextBlock',
      'user\n$snapshot\nNo working directory here',
      'Here is the log:\n~~~text\n$clock\n~~~',
      '> $clock This is a quote',
      '    $clock example',
      'Use the marker $clock as input.',
      'user(Time sampled while preparing turn is a phrase)',
    ]) {
      await show(tester, AssistantMessage(item: assistant(1, message)));
      expect(find.text('疑似混入上下文，查看原文'), findsNothing, reason: message);
      expect(tester.widget<MessageSelection>(find.byType(MessageSelection)).text, message);
    }
  });

  test('the compact reasoning preview follows headings and ignores fenced examples', () {
    const steps = '前言\n\n**检查输入**\n内容\n~~~\n## 示例\n~~~\n## 找出差异\n内容\n**确认结果**\n完成';
    expect(thinkingPreview(steps), '检查输入 → 找出差异 → 确认结果');
    expect(thinkingPreview('~~~~markdown\n~~~\n# 示例\n~~~~\n# 计划'), '计划');
    expect(thinkingPreview('~~~\n~~~example\n## 仍是示例\n~~~\n首行正文'), '首行正文');
    expect(thinkingPreview('    ## 代码注释\n## 检查'), '检查');
    expect(thinkingPreview('~~~dart\n## 未完成示例'), isEmpty);
    expect(thinkingPreview('保留首行\n不是小标题'), '保留首行');
  });
}

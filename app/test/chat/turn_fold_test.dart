// The whole-turn fold: which turns fold, what goes inside, where the answer,
// footnote and change card end up; plus the thinking preview rules. Over the
// timed fixture (support/run_info_fixture.dart), the captured cancel, and
// small synthetic transcripts for the edge cases.

import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/ui/chat/chat_rows.dart';
import 'package:dsh_app/ui/chat/widgets/thinking_pill.dart';
import 'package:dsh_app/ui/chat/widgets/turn_process.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/run_info_fixture.dart';
import 'support/sample_chat.dart';

final _t0 = DateTime(2026, 10, 23, 14, 30);

TurnTrace trace({
  required int startSeq,
  required int endSeq,
  String reason = 'completed',
  Duration took = const Duration(seconds: 42),
}) => TurnTrace(
  turn: startSeq,
  startSeq: startSeq,
  start: _t0,
  spans: const [],
  endSeq: endSeq,
  end: _t0.add(took),
  endReason: TurnEndReason(reason),
);

List<Type> types(List<ChatRow> rows) => [for (final r in rows) r.runtimeType];

void main() {
  group('the timed fixture', () {
    test('a finished turn folds its process; the answer stays out', () {
      final s = runInfoState(finished: true);
      final rows = deriveRows(items: s.items, turns: s.turns, foldTurns: true);
      expect(types(rows), [UserRow, TurnProcessRow, AssistantRow, ChangeCardRow]);

      final process = rows[1] as TurnProcessRow;
      final tools = s.items.whereType<ToolChatItem>().length;
      expect(process.toolCalls, tools);
      expect(process.trace, same(s.turns.single));
      expect(turnProcessLabel(process), startsWith('这一轮已完成 · $tools 次工具调用'));
      // Nothing is lost: every tool call is somewhere inside.
      final inside = [
        for (final r in process.rows)
          ...switch (r) {
            ToolCallRow(:final item) => [item.callId],
            ToolGroupRow(:final tools) => [for (final t in tools) t.callId],
            _ => const <String>[],
          },
      ];
      expect(inside, [for (final t in s.items.whereType<ToolChatItem>()) t.callId]);

      final answer = rows[2] as AssistantRow;
      final last = s.items.whereType<AssistantChatItem>().last;
      expect(answer.item.id, last.id);
      expect(answer.item.text, last.text);
      expect(answer.item.reasoning, isEmpty);
      expect(answer.showActions, isTrue);
      expect(answer.footnote, same(s.turns.single));
      if (last.reasoning.trim().isNotEmpty) {
        final thinking = process.rows.last as AssistantRow;
        expect(thinking.item.reasoning, last.reasoning);
        expect(thinking.item.text, isEmpty);
      }
    });

    test('off by default: the rows are what they always were', () {
      final s = runInfoState(finished: true);
      final rows = deriveRows(items: s.items, turns: s.turns);
      expect(rows.whereType<TurnProcessRow>(), isEmpty);
    });

    test('the running turn stays open; the finished one before it folds', () {
      final s = runInfoState();
      final rows = deriveRows(items: s.items, turns: s.turns, running: true, foldTurns: true);
      expect(rows.whereType<TurnProcessRow>(), hasLength(1));
      final second = rows.lastIndexWhere((r) => r is UserRow);
      expect(rows.indexWhere((r) => r is TurnProcessRow), lessThan(second));
      expect(rows.skip(second).whereType<ToolCallRow>(), isNotEmpty);
    });
  });

  test('a stopped turn stays open', () {
    final t = ChatTranscript();
    for (final line in File('../packages/dsh_client/test/fixtures/follow_cancel.jsonl').readAsLinesSync()) {
      if (line.trim().isEmpty) continue;
      t.apply(parseFollowFrame('s', jsonDecode(line)));
    }
    expect(t.turns.where((x) => !x.running), isNotEmpty);
    final rows = deriveRows(items: t.items, turns: t.turns, foldTurns: true);
    expect(rows.whereType<TurnProcessRow>(), isEmpty);
  });

  group('synthetic', () {
    test('a plain answer with its thinking does not fold', () {
      final rows = deriveRows(
        items: [
          user(1, 'q'),
          assistant(2, 'a', reasoning: 'hmm'),
        ],
        turns: [trace(startSeq: 1, endSeq: 3)],
        foldTurns: true,
      );
      expect(types(rows), [UserRow, AssistantRow]);
      expect((rows[1] as AssistantRow).item.reasoning, 'hmm');
    });

    test('interim messages count; tools after the last reply fold it too', () {
      final rows = deriveRows(
        items: [
          user(1, 'q'),
          assistant(2, '先看看', reasoning: 'r1'),
          tool('a', 'bash', {'command': 'ls'}),
          assistant(4, '', reasoning: 'r2'),
          tool('b', 'read', {'file_path': 'x'}),
        ],
        turns: [trace(startSeq: 1, endSeq: 6)],
        foldTurns: true,
      );
      expect(types(rows), [UserRow, TurnProcessRow, TurnFootnoteRow]);
      final process = rows[1] as TurnProcessRow;
      expect(process.toolCalls, 2);
      expect(process.messages, 1);
      expect(turnProcessLabel(process), '这一轮已完成 · 2 次工具调用 · 1 条消息');
      // The interim reply carries no actions inside the fold.
      expect(process.rows.whereType<AssistantRow>().every((r) => !r.showActions), isTrue);
    });

    // Steered turns and several turns between two user messages fold piece
    // by piece: see rows_fold_test.dart.

    test('#3035 a phone lookup summary identifies the calls without declaring task success', () {
      String summary(List<ToolChatItem> tools, {String reason = 'completed'}) => turnProcessLabel(
        TurnProcessRow(
          trace(startSeq: 1, endSeq: 5, reason: reason),
          tools.length == 1 ? [ToolCallRow(tools.single)] : [ToolGroupRow(tools)],
          toolCalls: tools.length,
          messages: 0,
        ),
      );
      final apps = tool('a', 'mcp__phone__apps', {});
      final screen = tool('b', 'mcp__phone__screen', {});
      final tap = tool('c', 'mcp__phone__tap', {});
      final failed = tool('d', 'mcp__phone__screen', {}, status: ToolStatus.failed);
      expect(summary([apps]), '手机查询 · 1 次工具调用');
      expect(summary([apps, screen]), '手机查询 · 2 次工具调用');
      expect(summary([apps, failed]), '手机查询 · 2 次工具调用，1 个失败');
      expect(summary([apps, tap]), '这一轮已完成 · 2 次工具调用');
      expect(summary([tool('x', 'mcp__other__screen', {})]), '这一轮已完成 · 1 次工具调用');
      expect(summary([screen], reason: 'aborted'), startsWith('已停止'));
      expect(summary([screen], reason: 'error'), startsWith('失败'));
    });

    test('a completed turn folds all steps and surfaces a failed tool without hiding the answer', () {
      final items = [
        user(1, 'q'),
        for (var i = 0; i < 9; i++) ...[
          assistant(2 + 2 * i, '', reasoning: 'step $i'),
          tool(
            'id$i',
            i == 0 ? 'exec_command' : 'run_code',
            {},
            status: i == 0 ? ToolStatus.failed : ToolStatus.succeeded,
          ),
        ],
        assistant(20, 'Result'),
      ];
      final turns = [trace(startSeq: 1, endSeq: 21)];
      final rows = deriveRows(items: items, turns: turns, foldTurns: true);
      expect(types(rows), [UserRow, TurnProcessRow, AssistantRow]);
      final process = rows.whereType<TurnProcessRow>().single;
      expect(process.rows, hasLength(18));
      expect(process.rows.whereType<ToolCallRow>().first.item.status, ToolStatus.failed);
      expect(turnProcessLabel(process), '这一轮已完成 · 9 次工具调用，1 个失败');
      expect(rows.whereType<AssistantRow>().single.item.text, 'Result');
      final open = deriveRows(items: items, turns: turns);
      expect(open.whereType<TurnProcessRow>(), isEmpty);
      expect(open.whereType<ToolCallRow>(), hasLength(9));
    });

    test('the process failure count skips a sandbox refusal recovered with permission', () {
      final rows = deriveRows(
        items: [
          user(1, 'q'),
          tool('a', 'bash', {'command': 'ls'}, status: ToolStatus.failed, result: sandboxRefusal),
          tool('b', 'bash', {'command': 'ls'}),
          assistant(4, 'Result'),
        ],
        turns: [trace(startSeq: 1, endSeq: 5)],
        foldTurns: true,
      );
      expect(turnProcessLabel(rows.whereType<TurnProcessRow>().single), '这一轮已完成 · 2 次工具调用');
    });

    test('a failed turn stays open', () {
      final rows = deriveRows(
        items: [
          user(1, 'q'),
          tool('a', 'bash', {'command': 'ls'}),
          assistant(3, 'partial'),
        ],
        turns: [trace(startSeq: 1, endSeq: 4, reason: 'error')],
        foldTurns: true,
      );
      expect(rows.whereType<TurnProcessRow>(), isEmpty);
    });
  });

  group('thinking preview', () {
    test('settled: the first line, without bold markers', () {
      expect(thinkingPreview('**看需求**\n用户想折叠工具调用'), '看需求');
    });

    test('the live window keeps the tail, without bold markers or blank runs', () {
      expect(thinkingTickerText('第一段\n**第二段**\n\n\n第三段\n正在写'), '第一段\n第二段\n第三段\n正在写');
      expect(thinkingTickerText('  先看看\n然后  '), '先看看\n然后');
    });
  });
}

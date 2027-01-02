import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';

// Captured from the actual rc.1 pruner, HistoryController and WebController.
// Pruning changes model input; the human tool card retains its append-origin result.
void main() {
  test('CREMATOR rebuild copies advance the journal without replaying human, model or tool activity', () {
    Map<String, Object?> row(int seq, String type, Map<String, Object?> data) => {
      'seq': seq,
      'time': seq,
      'type': type,
      'data': data,
    };
    Map<String, Object?> text(String value) => {
      'content': [
        {'type': 'text', 'text': value},
      ],
    };
    List<Map<String, Object?>> exchange(int seq, {bool copy = false}) {
      final marker = {if (copy) 'crematorCopy': true};
      return [
        row(seq, 'user/message', {
          'id': 'u-$seq',
          'role': 'user',
          ...text('repeat'),
          'source': {'kind': 'user', ...marker},
        }),
        row(seq + 1, 'assistant/message', {
          'turn': seq,
          'step': 1,
          ...marker,
          'message': {'id': 'a-$seq', 'role': 'assistant', ...text('answer')},
        }),
        row(seq + 2, 'tool/call', {'callId': 'lookup', 'name': 'inspect', ...marker}),
        row(seq + 3, 'tool/result', {
          'message': {'role': 'tool', 'toolCallId': 'lookup', ...text('result')},
          ...marker,
        }),
      ];
    }

    final journal = [
      ...exchange(1),
      {
        ...row(5, 'user/message', {
          'source': {'kind': 'cremator-receipt'},
        }),
        'surfaceOp': {'op': 'replace', 'startSeq': 1, 'endSeq': 4},
      },
      ...exchange(6, copy: true),
      ...exchange(10, copy: true),
      // A person can intentionally repeat the same request.
      exchange(14).first,
    ];
    SessionSnapshotEvent snapshot(int first) => SessionSnapshotEvent.fromJson('s', {
      'cursor': 14,
      'records': [
        for (final event in journal.skip(first)) {'event': event},
      ],
    });
    final live = ChatTranscript();
    for (final row in journal) {
      live.apply(SessionLogEvent.fromJson(row));
      expect(live.items, isNotEmpty); // exercise the incremental fold
    }
    final paged = ChatTranscript()..apply(snapshot(5));
    paged.prependHistory(HistoryPage(journal.take(5).map(SessionLogEvent.fromJson).toList(), false));
    for (final transcript in [live, paged, ChatTranscript()..apply(snapshot(0))]) {
      expect(transcript.cursor, 14);
      expect(transcript.events, hasLength(14));
      expect(transcript.items.whereType<UserChatItem>().map((i) => i.seq), [1, 14]);
      expect(transcript.items.whereType<AssistantChatItem>().single.seq, 2);
      expect(transcript.items.whereType<ToolChatItem>().single.resultText, 'result');
      expect(transcript.events.whereType<UserMessageEvent>().where((e) => e.isHumanPrompt), hasLength(2));
    }
  });

  final frames = loadJsonl('follow_tool_pruned.jsonl');
  final opening = parseFollowFrame('tool-result-surface-fixture', frames.first) as SessionSnapshotEvent;
  final original = opening.events.whereType<ToolResultEvent>().single;
  final expected = original.message.text;
  ToolChatItem result(ChatTranscript transcript) => transcript.items.whereType<ToolChatItem>().single;

  test('a live model-only replacement keeps the original tool card and complete log', () {
    final transcript = ChatTranscript()..apply(opening);
    final items = transcript.items;
    final first = result(transcript);
    expect(first.resultText, expected);
    for (final frame in frames.skip(1).take(2)) {
      transcript.apply(parseFollowFrame(opening.sessionId, frame));
    }
    expect(result(transcript).resultText, expected);
    expect(result(transcript), same(first));
    expect(transcript.items, same(items));
    final results = transcript.events.whereType<ToolResultEvent>().toList();
    expect(results, hasLength(2));
    expect(results.last.message.text, isNot(expected));
    expect(transcript.cursor, results.last.seq);
    expect(transcript.events.map((event) => event.seq), List.generate(transcript.cursor + 1, (seq) => seq));
  });

  test('a full opening and a reconnect snapshot preserve the same original tool result', () {
    final snapshot = parseFollowFrame(opening.sessionId, frames.last) as SessionSnapshotEvent;
    final cold = ChatTranscript()..apply(snapshot);
    expect(result(cold).resultText, expected);
    final transcript = ChatTranscript()..apply(opening);
    final key = result(transcript).key;
    transcript.apply(parseFollowFrame(opening.sessionId, frames.last, isResync: true));
    expect(result(transcript).resultText, expected);
    expect(result(transcript).key, key);
    expect(transcript.items.map((item) => item.key), cold.items.map((item) => item.key));
    expect(transcript.events.map((event) => event.seq), snapshot.events.map((event) => event.seq));
    expect(transcript.cursor, snapshot.cursor);
  });

  test('ordinary append results and legacy records without surface metadata still settle the card', () {
    final records = ((frames.first as Map)['records'] as List).cast<Map<Object?, Object?>>();
    for (final legacy in [false, true]) {
      final transcript = ChatTranscript();
      for (final record in records) {
        final wire = Map<String, Object?>.from(record['event'] as Map);
        if (legacy) wire.remove('surfaceOp');
        final event = SessionLogEvent.fromJson(wire);
        if (event.seq == original.seq) expect(result(transcript).status, ToolStatus.running);
        transcript.apply(event);
      }
      expect(result(transcript).status, ToolStatus.succeeded);
      expect(result(transcript).resultText, expected);
      expect(transcript.events.whereType<ToolResultEvent>().single.callSeq, original.callSeq);
    }
  });
}

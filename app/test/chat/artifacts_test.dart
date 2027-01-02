// Which files a turn delivered or generated (lib/state/artifacts.dart) and
// where their card sits among the chat rows, over a synthetic session in the
// DSH 0.2.1 wire shape (test/chat/fixtures/follow_artifacts.jsonl) and the
// presented-files fixture of packages/dsh_client.

import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/ui/chat/chat_rows.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

ChatTranscript _load(String path) {
  final transcript = ChatTranscript();
  for (final line in File(path).readAsLinesSync()) {
    if (line.trim().isEmpty) continue;
    transcript.apply(parseFollowFrame('s', jsonDecode(line)));
  }
  return transcript;
}

const _fixture = 'test/chat/fixtures/follow_artifacts.jsonl';
const _ws = '/root/workspace';

List<TurnArtifacts> _derive(ChatTranscript t, {List<PhoneOutput> outputs = const []}) =>
    deriveArtifacts(events: t.events, turns: t.turns, cwd: t.header?.cwd, phoneOutputs: outputs);

List<Type> _types(List<ChatRow> rows) => [for (final r in rows) r.runtimeType];

class _CountedMessage extends Message {
  _CountedMessage(Message message)
    : super(id: message.id, role: message.role, parts: message.parts, source: message.source);

  int reads = 0;

  @override
  String get text {
    reads++;
    return super.text;
  }
}

void main() {
  test('workspace replies offer only local deliverables from this folder', () {
    const text = '''
[doc](a%20b.pdf) [not a document](README.md)
[web](https://example.org/a.pdf) [foreign](file://remote/etc/a.pdf)
[escape](../secret.pdf) [other](/work-other/secret.pdf)
`/work/report.xlsx`
```sh
/work/script.pdf
```
''';
    expect(workspaceReplyFiles(text, '/work'), ['/work/a b.pdf', '/work/report.xlsx']);
    expect(workspaceReplyFiles(r'[x](report.pdf)', r'D:\docs'), [r'D:\docs\report.pdf']);
    expect(workspaceReplyFiles(r'[x](../private.pdf)', r'D:\docs'), isEmpty);
  });

  test('tool and standalone paths keep literal filenames while Markdown links decode once', () {
    for (final (cwd, prefix) in [('/work', '/work/'), (r'C:\work', r'C:\work\')]) {
      final text = '[report](a%20b.pdf#page=2)\n`${prefix}a%20b.pdf`\n${prefix}chart#2.png';
      final changed = ['v1.pdf#2.pdf', 'report%25.pdf', 'https://example.org/a.pdf'];
      expect(workspaceReplyFiles(text, cwd, changed: changed), [
        '${prefix}a b.pdf',
        '${prefix}v1.pdf#2.pdf',
        '${prefix}report%25.pdf',
        '${prefix}a%20b.pdf',
        '${prefix}chart#2.png',
      ]);
    }
  });

  test('finished artifact inputs are read once until that turn changes', () {
    final transcript = _load(_fixture);
    // The export command names its phone copy, but the listing arrives later.
    final export = transcript.events.whereType<ToolCallEvent>().firstWhere((event) => event.callId == 'c-export');
    transcript.apply(
      ToolCallEvent(
        export.seq,
        export.time,
        export.data,
        turn: export.turn,
        step: export.step,
        callId: export.callId,
        name: 'bash',
        arguments: jsonEncode({'command': 'python3 export.py --copy $phoneOutputDir/new.pdf'}),
      ),
    );
    final messages = <_CountedMessage>[];
    for (final event in transcript.events.toList()) {
      if (event is! AssistantMessageEvent) continue;
      final message = _CountedMessage(event.message);
      messages.add(message);
      transcript.apply(
        AssistantMessageEvent(
          event.seq,
          event.time,
          event.data,
          turn: event.turn,
          step: event.step,
          message: message,
          usage: event.usage,
          interrupted: event.interrupted,
        ),
      );
    }
    final cache = SessionArtifactsCache();
    var cwd = _ws;
    List<PhoneOutput> outputs = const [];
    List<TurnArtifacts> read() =>
        cache.derive(events: transcript.events, turns: transcript.turns, cwd: cwd, phoneOutputs: outputs);
    int reads() => messages.fold(0, (sum, message) => sum + message.reads);
    final first = read();
    expect(reads(), 12, reason: 'only the 12 committed messages of finished turns');
    final running = transcript.turns.last;
    transcript.apply(
      ToolCallEvent(46, running.start, const {}, turn: 4, step: 2, callId: 'next', name: 'bash', arguments: '{}'),
    );
    final again = read();
    expect(reads(), 12, reason: 'no history reply rejoined, including the turn with no artifacts');
    expect(again[0], same(first[0]));
    expect(again[1], same(first[1]));

    // A late declaration changes a reused trace, including integral JSON doubles.
    transcript.apply(
      SessionLogEvent.fromJson({
        'seq': 47,
        'time': running.start.millisecondsSinceEpoch,
        'type': presentedEventType,
        'data': {
          'turn': 3.0,
          'callId': 'late',
          'files': [
            {'path': 'late.xlsx'},
          ],
        },
      }),
    );
    final late = read();
    expect(reads(), 14, reason: 'only the two messages of turn 3 are reconsidered');
    expect(late[0], same(first[0]));
    expect(late.last.files.single.path, '$_ws/late.xlsx');

    // An older page can replace an event without replacing its TurnTrace.
    final old = transcript.events.whereType<AssistantMessageEvent>().firstWhere((event) => event.seq == 31);
    final replacement = _CountedMessage(
      Message.fromJson({
        'id': old.message.id,
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'No linked spreadsheet now.'},
        ],
      }),
    );
    messages.add(replacement);
    transcript.prependHistory(
      HistoryPage([
        AssistantMessageEvent(old.seq, old.time, old.data, turn: old.turn, step: old.step, message: replacement),
      ], false),
    );
    final changed = read();
    expect(reads(), 20, reason: 'only the six messages of the replaced turn are reconsidered');
    expect(changed[1].files.map((file) => file.path), ['$_ws/site/index.html']);
    expect(changed[0], same(first[0]));

    cwd = '/another';
    final moved = read();
    expect(reads(), 32);
    expect(moved.last.files.single.path, '/another/late.xlsx');
    outputs = [PhoneOutput(path: '$phoneOutputDir/new.pdf', modified: transcript.turns[1].start)];
    final withOutput = read();
    expect(reads(), 44);
    expect(withOutput[1].files.last.path, '$phoneOutputDir/new.pdf');
  });

  void expectWriteArtifact(String path) {
    final transcript = ChatTranscript();
    var seq = 0;
    void event(String type, Map<String, Object?> data) {
      transcript.apply(
        parseFollowFrame('s', {
          'type': 'event',
          'event': {'type': type, 'seq': seq++, 'time': 1792900000000, 'data': data},
        }),
      );
    }

    event('turn/start', {'turn': 1});
    event('tool/call', {'turn': 1, 'step': 1, 'callId': 'bad', 'name': 'bash', 'arguments': '{broken json'});
    event('tool/result', {
      'turn': 1,
      'step': 1,
      'message': {'id': 'r1', 'role': 'tool', 'toolCallId': 'bad', 'content': [], 'isError': false},
    });
    event('tool/call', {'turn': 1, 'step': 2, 'callId': 'write', 'name': 'write', 'arguments': '{not needed'});
    event('tool/result', {
      'turn': 1,
      'step': 2,
      'message': {'id': 'r2', 'role': 'tool', 'toolCallId': 'write', 'content': [], 'isError': false},
      'meta': {'operation': 'create', 'path': path},
    });
    event('turn/end', {
      'turn': 1,
      'reason': {'kind': 'completed'},
    });
    expect(_derive(transcript).single.files.single.path, path);
  }

  test('invalid bash arguments do not affect a write create artifact', () {
    expectWriteArtifact('/root/workspace/report.pdf');
  });

  test('Windows drive paths in write metadata do not need tool arguments', () {
    expectWriteArtifact(r'D:\输出\report.pdf');
  });

  group('file types', () {
    test('kinds, labels and MIME types from the extension', () {
      expect(artifactKindOf('/a/Q3.PDF'), ArtifactKind.pdf);
      expect(artifactKindOf('x.xlsx'), ArtifactKind.spreadsheet);
      expect(artifactKindOf('deck.pptx'), ArtifactKind.slides);
      expect(artifactKindOf('a.tar.gz'), ArtifactKind.archive);
      expect(artifactKindOf('Makefile'), ArtifactKind.other);
      expect(mimeTypeOf('a.docx'), 'application/vnd.openxmlformats-officedocument.wordprocessingml.document');
      expect(mimeTypeOf('a.weird'), 'application/octet-stream');
      Artifact a(String path) => Artifact(path: path, origin: ArtifactOrigin.written, turn: 1);
      expect(a('/w/r.pdf').typeLabel, 'PDF');
      expect(a('/w/s.xlsx').typeLabel, '表格 · XLSX');
      expect(a('/w/x.bin').typeLabel, 'BIN');
      expect(a('$phoneOutputDir/r.pdf').inPhoneDownloads, isTrue);
      expect(a('/sdcard/Download/DSH/r.pdf').inPhoneDownloads, isTrue);
      expect(a('/root/workspace/r.pdf').inPhoneDownloads, isFalse);
    });

    test('made for the user: documents, media, archives, pages; not code or notes', () {
      for (final path in [
        'r.pdf',
        'p.png',
        's.csv',
        'd.docx',
        'k.pptx',
        'z.zip',
        'v.mp4',
        'a.mp3',
        'i.html',
        'c.ics',
      ]) {
        expect(isArtifactPath(path), isTrue, reason: path);
      }
      for (final path in ['main.dart', 'app.py', 'README.md', 'notes.txt', 'conf.yaml', 'data.json', 'Makefile']) {
        expect(isArtifactPath(path), isFalse, reason: path);
      }
    });

    test('reply links: local paths only, resolved, anchors dropped', () {
      const reply =
          '见 [报告](<out/Q3 report.pdf>) 和 ![图](chart%20v2.png "趋势")、'
          '[年报](https://example.com/a.pdf)、[锚点](#top)、[行](<src/a.py#L3-L9>)、'
          '[绝对](/sdcard/Download/DSH/x.xlsx)、[再提一次](<out/Q3 report.pdf>)、'
          '[手机](/sdcard/Download/DSH-Go/y.pdf)。';
      expect(linkedPaths(reply, cwd: _ws), [
        '$_ws/out/Q3 report.pdf',
        '$_ws/chart v2.png',
        '$_ws/src/a.py',
        '/sdcard/Download/DSH/x.xlsx',
        '$phoneOutputDir/y.pdf',
      ]);
    });
  });

  group('per-turn artifacts', () {
    late ChatTranscript t;
    setUp(() => t = _load(_fixture));

    test('deliverables replace every other rule for their turn', () {
      final turn1 = _derive(t).firstWhere((g) => g.turn == 1);
      expect(turn1.delivered, isTrue);
      expect([for (final f in turn1.files) f.path], ['$_ws/out/report.pdf', '$_ws/out/chart.png']);
      expect(turn1.files.first.description, '2026 Q3 销售汇总');
      expect(turn1.files.last.description, isNull);
      expect(turn1.endSeq, t.turns.first.endSeq);
    });

    test('without deliverables: created pages, and linked files the turn named', () {
      final turn2 = _derive(t).firstWhere((g) => g.turn == 2);
      expect(turn2.delivered, isFalse);
      expect(
        [for (final f in turn2.files) (f.path, f.origin)],
        [('$_ws/site/index.html', ArtifactOrigin.written), ('$_ws/out/summary.xlsx', ArtifactOrigin.linked)],
      );
    });

    test('concurrent downloads are not evidence this turn produced a file', () {
      final trace = t.turns.firstWhere((tr) => tr.turn == 2);
      final outputs = [
        PhoneOutput(path: '$phoneOutputDir/other-session.apk', modified: trace.start),
        // This turn exported a file with the same name into a different folder.
        PhoneOutput(path: '$phoneOutputDir/summary.xlsx', modified: trace.start),
      ];
      final groups = _derive(t, outputs: outputs);
      expect(groups.firstWhere((g) => g.turn == 2).files.map((f) => f.path), [
        '$_ws/site/index.html',
        '$_ws/out/summary.xlsx',
      ]);
    });

    test('a successful copy to the phone folder picks up only the named output', () {
      final trace3 = t.turns.firstWhere((tr) => tr.turn == 3);
      const folder = '/sdcard/Download/DSH'; // The fixture copies to the legacy folder.
      final outputs = [
        PhoneOutput(path: '$folder/summary.xlsx', modified: trace3.start.add(const Duration(seconds: 2)), bytes: 18432),
        PhoneOutput(path: '$folder/other-session.apk', modified: trace3.start),
        PhoneOutput(path: '$folder/mary.xlsx', modified: trace3.start),
        PhoneOutput(path: '$phoneOutputDir/summary.xlsx', modified: trace3.start),
        PhoneOutput(path: '$phoneOutputDir/old.pdf', modified: t.turns.first.start.subtract(const Duration(days: 1))),
      ];
      final groups = _derive(t, outputs: outputs);
      final turn3 = groups.firstWhere((g) => g.turn == 3);
      expect(turn3.files.single.path, '$folder/summary.xlsx');
      expect(turn3.files.single.origin, ArtifactOrigin.phoneOutput);
      expect(turn3.files.single.bytes, 18432);
      expect(groups.expand((g) => g.files).where((f) => f.path.endsWith('old.pdf')), isEmpty);
      // Without the listing the turn made nothing for the user.
      expect(_derive(t).map((g) => g.turn), [1, 2]);
    });

    test('listing a shared directory and failing a copy do not claim a concurrent download', () {
      final call = t.events.whereType<ToolCallEvent>().singleWhere((event) => event.callId == 'c-cp');
      final result = t.events.whereType<ToolResultEvent>().singleWhere((event) => event.callId == call.callId);
      final output = PhoneOutput(path: '$phoneOutputDir/report.pdf', modified: call.time);
      Iterable<Artifact> phone(String command, String text, {bool failed = false}) {
        t.apply(
          ToolCallEvent(
            call.seq,
            call.time,
            call.data,
            turn: call.turn,
            step: call.step,
            callId: call.callId,
            name: call.name,
            arguments: jsonEncode({'command': command}),
          ),
        );
        t.apply(
          ToolResultEvent(
            result.seq,
            result.time,
            result.data,
            turn: result.turn,
            step: result.step,
            message: Message.fromJson({
              'id': result.message.id,
              'role': 'tool',
              'toolCallId': call.callId,
              'isError': failed,
              'content': [
                {'type': 'text', 'text': text},
              ],
            }),
          ),
        );
        return _derive(t, outputs: [output]).where((g) => g.turn == 3).expand((g) => g.files);
      }

      expect(phone('ls $phoneOutputDir/', 'report.pdf'), isEmpty);
      expect(phone('find $phoneOutputDir/', output.path), isEmpty);
      expect(phone('ls -l ${output.path}', 'report.pdf'), isEmpty);
      expect(phone('cp out/report.pdf /workspace$phoneOutputDir/', ''), isEmpty);
      expect(phone('cp out/report.pdf $phoneOutputDir/', 'failed', failed: true), isEmpty);
      expect(phone('cp out/report.pdf $phoneOutputDir/renamed.pdf', ''), isEmpty);
      expect(phone('cp out/report.pdf $phoneOutputDir', '').single.path, output.path);
      expect(phone('python3 export.py', 'Saved to ${output.path}').single.path, output.path);
    });

    test('a running turn shows nothing yet, its declaration included', () {
      expect(t.running, isTrue);
      expect(_derive(t).map((g) => g.turn), isNot(contains(4)));
    });

    test('presented-files fixture: latest description, relative path resolved', () {
      final presented = _load('../packages/dsh_client/test/fixtures/follow_presented.jsonl');
      final groups = _derive(presented);
      expect(groups.map((g) => g.turn), [1]);
      expect(
        [for (final f in groups.single.files) (f.name, f.description)],
        [('report.pdf', '季度销售报告(终版)'), ('chart.png', null), ('data.xlsx', '原始数据')],
      );
      expect(groups.single.files.last.path, '$_ws/out/data.xlsx');
    });
  });

  group('chat rows', () {
    late ChatTranscript t;
    late List<TurnArtifacts> artifacts;
    setUp(() {
      t = _load(_fixture);
      artifacts = _derive(t);
    });

    List<ChatRow> rows({bool fold = false, bool running = false}) =>
        deriveRows(items: t.items, turns: t.turns, running: running, foldTurns: fold, artifacts: artifacts);

    test('multiple delivered files and a long explanation survive reload and folding', () {
      final transcript = ChatTranscript();
      final explanation = '${"文件说明与校验方法、变动摘要。\n" * 9500}[报告](out/report.pdf) [图](out/chart.png) [表](out/data.csv)';
      var presented = false;
      for (final line in File(_fixture).readAsLinesSync()) {
        final frame = jsonDecode(line);
        if (frame case {'event': {'type': 'deliverables/presented', 'data': {'files': List files}}}) {
          files.add({'path': '$_ws/out/data.csv'});
          presented = true;
        }
        if (frame case {'event': {'type': 'assistant/message', 'data': {'message': Map message}}} when presented) {
          message['content'] = [
            {'type': 'text', 'text': explanation},
          ];
        }
        transcript.apply(parseFollowFrame('s', frame));
        if (frame case {'event': {'type': 'turn/end'}}) break;
      }
      for (final fold in [false, true]) {
        final rows = deriveRows(
          items: transcript.items,
          turns: transcript.turns,
          running: false,
          foldTurns: fold,
          artifacts: _derive(transcript),
        );
        expect(rows.whereType<AssistantRow>().last.item.text, explanation);
        final card = rows.whereType<ArtifactCardRow>().single;
        expect(card.group.files.map((f) => f.path), ['$_ws/out/report.pdf', '$_ws/out/chart.png', '$_ws/out/data.csv']);
        expect(rows.indexOf(card), greaterThan(rows.indexOf(rows.whereType<AssistantRow>().last)));
      }
    });

    test('each card follows its turn, after the change card', () {
      final all = rows(running: true);
      final cards = all.whereType<ArtifactCardRow>().toList();
      expect(cards.map((c) => c.group.turn), [1, 2]);
      final second = all.indexOf(cards[1]);
      expect(all[second - 1], isA<ChangeCardRow>());
      expect(all[second + 1], isA<UserRow>(), reason: 'turn 3 starts right after');
      final first = all.indexOf(cards[0]);
      expect(all[first + 1], isA<UserRow>());
      expect(all[first - 1], isA<ChangeCardRow>(), reason: 'turn 1 created a script');
      expect(cards[0].key, 'art${t.turns.first.endSeq}');
    });

    test('folded turns keep the cards outside the process row', () {
      final all = rows(fold: true, running: true);
      expect(_types(all.sublist(0, 5)), [UserRow, TurnProcessRow, AssistantRow, ChangeCardRow, ArtifactCardRow]);
      for (final process in all.whereType<TurnProcessRow>()) {
        expect(process.rows.whereType<ArtifactCardRow>(), isEmpty);
      }
      final second = all.whereType<ArtifactCardRow>().last;
      expect(all[all.indexOf(second) - 1], isA<ChangeCardRow>());
      expect(all[all.indexOf(second) - 2], isA<AssistantRow>());
    });

    test('a turn without a card gets none; no artifacts, no cards', () {
      expect(rows(running: true).whereType<ArtifactCardRow>().map((c) => c.group.turn), isNot(contains(3)));
      final plain = deriveRows(items: t.items, turns: t.turns, running: true);
      expect(plain.whereType<ArtifactCardRow>(), isEmpty);
    });

    test('several finished turns in one segment each get their card', () {
      // Two auto-triggered turns (no user message between them).
      final start = DateTime(2026, 10, 24, 9);
      TurnTrace trace(int turn, int startSeq, int endSeq) => TurnTrace(
        turn: turn,
        startSeq: startSeq,
        start: start,
        spans: const [],
        endSeq: endSeq,
        end: start.add(const Duration(seconds: 5)),
        endReason: const TurnEndReason('completed'),
      );
      Artifact file(int turn) => Artifact(path: '/w/t$turn.pdf', origin: ArtifactOrigin.delivered, turn: turn);
      final items = <ChatItem>[
        UserChatItem(seq: 1, time: start, text: '开始', images: const [], files: const []),
        AssistantChatItem(id: 'a3', seq: 3, text: '第一轮', reasoning: ''),
        AssistantChatItem(id: 'a6', seq: 6, text: '第二轮', reasoning: ''),
      ];
      final all = deriveRows(
        items: items,
        turns: [trace(1, 0, 4), trace(2, 5, 7)],
        artifacts: [
          TurnArtifacts(turn: 1, endSeq: 4, files: [file(1)]),
          TurnArtifacts(turn: 2, endSeq: 7, files: [file(2)]),
        ],
      );
      // Each turn closes on its own: its card right after its reply.
      expect(_types(all), [UserRow, AssistantRow, ArtifactCardRow, AssistantRow, ArtifactCardRow]);
      expect(all.whereType<ArtifactCardRow>().map((c) => c.group.turn), [1, 2]);
    });
  });
}

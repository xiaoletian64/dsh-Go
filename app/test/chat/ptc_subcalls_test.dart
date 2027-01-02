import 'package:dsh_app/ui/chat/widgets/tool_row.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

void main() {
  setUpAll(loadTestFonts);

  testWidgets('run_code exposes its logged subcalls on demand and updates an expanded result in place', (tester) async {
    final chat = ChatTranscript();
    var seq = 0;
    void log(String type, Map<String, Object?> data) => chat.apply(
      parseFollowFrame('s', {
        'type': 'event',
        'event': {'seq': ++seq, 'time': 1000 + seq, 'type': type, 'data': data},
      }),
    );
    Future<void> show() async {
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: SingleChildScrollView(
              child: ToolRow(item: chat.items.whereType<ToolChatItem>().single, onRespond: (_, _) async {}),
            ),
          ),
        ),
      );
      await pumpFrames(tester);
    }

    log('tool/call', {'turn': 1, 'step': 1, 'callId': 'r', 'name': 'run_code', 'arguments': '{"code":"lookup()"}'});
    const start = {
      'rootCallId': 'r',
      'parentCallId': 'r',
      'subCallId': 'r:ptc:1',
      'name': 'grep',
      'arguments': {'pattern': 'needle'},
    };
    log('tool/ptc-dispatch-start', start);
    await show();
    expect(find.textContaining('needle', findRichText: true), findsNothing);
    await tester.tap(find.byType(ToolRow));
    await pumpFrames(tester);
    final child = find.byType(ToolRow).last;
    expect(find.byType(ToolRow), findsNWidgets(2));
    expect(tester.widget<ToolRow>(child).item.status, ToolStatus.running);
    expect(find.textContaining('needle', findRichText: true), findsOneWidget);
    log('tool/ptc-dispatch', {
      ...start,
      'isError': false,
      'content': [
        {'type': 'text', 'text': 'sample-result'},
        {'type': 'reasoning', 'text': 'internal-content'},
      ],
      'meta': {'private': 'unrelated metadata'},
    });
    await show();
    expect(find.byType(ToolRow), findsNWidgets(2));
    final updated = tester.widget<ToolRow>(child).item;
    expect(updated.status, ToolStatus.succeeded);
    expect(updated.meta, isNull);
    expect(updated.resultParts, hasLength(1));
    expect(find.textContaining('sample-result', findRichText: true), findsNothing);
    await tester.tap(child);
    await pumpFrames(tester);
    expect(find.textContaining('sample-result', findRichText: true), findsOneWidget);
    expect(find.textContaining('internal-content', findRichText: true), findsNothing);
  });
}

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/ui/chat/chat_list.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

class _Mux extends DshMux {
  _Mux(super.carrier);

  @override
  Stream<DshConnectionState> get states => const Stream.empty();
}

class _Pages extends DshClient {
  _Pages({required this.hidden}) : super(DshConnection(Uri.parse('http://127.0.0.1:9')));

  final bool hidden;
  final requests = <int>[];
  late final _mux = _Mux(carrier);

  @override
  _Mux get mux => _mux;

  Map<String, Object?> _prompt(int seq) => {
    'seq': seq,
    'time': 1792700000000 + seq,
    'type': 'user/message',
    'data': {
      'id': 'm$seq',
      'role': 'user',
      'content': [
        {'type': 'text', 'text': 'Question $seq'},
      ],
      'source': {'kind': 'user', 'rpcId': 'r$seq'},
    },
  };

  @override
  Stream<DshEvent> watch(String sessionId, {WatchOptions options = const WatchOptions()}) => Stream.value(
    SessionSnapshotEvent.fromJson(sessionId, {
      'cursor': 30,
      'hasMore': true,
      'records': [
        {'type': 'event', 'event': _prompt(30)},
      ],
    }),
  );

  @override
  Future<HistoryPage> history(
    String sessionId, {
    required int throughSeq,
    int? beforeSeq,
    int? maxMessages,
    TurnWindow? turnWindow,
  }) async {
    final before = beforeSeq!;
    requests.add(before);
    final seq = before - 1;
    // Compaction copies remain in the journal, but add no visible row.
    final item = hidden && seq >= 21
        ? {
            'seq': seq,
            'time': 1792700000000 + seq,
            'type': 'tool/result',
            'data': {'crematorCopy': true, 'result': 'batch-$seq ' * 8192},
          }
        : _prompt(seq);
    return HistoryPage([SessionLogEvent.fromJson(item)], seq > 1);
  }
}

Future<ProviderContainer> _open(WidgetTester tester, _Pages client) async {
  usePhoneView(tester);
  final harness = ChatHarness(session: 's1');
  await tester.pumpWidget(
    testApp(
      const Scaffold(body: ChatList(sessionId: 's1', topInset: 24, bottomInset: 6)),
      overrides: [
        for (final override in harness.overrides)
          if (override.origin != activeConnectionProvider && override.origin != chatProvider) override,
        activeConnectionProvider.overrideWithValue(
          AsyncData(HostConnection(client: client, label: 'Local', isLocal: true)),
        ),
      ],
    ),
  );
  await pumpFrames(tester, 70);
  return ProviderScope.containerOf(tester.element(find.byType(ChatList)), listen: false);
}

void main() {
  testWidgets('short history fills the window without reading all earlier turns', (tester) async {
    final client = _Pages(hidden: false);
    await _open(tester, client);
    final position = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!.position;
    expect(position.maxScrollExtent, greaterThan(position.minScrollExtent));
    expect(client.requests, isNotEmpty);
    expect(client.requests, hasLength(lessThan(29)));
    final filled = client.requests.length;
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 60));
    await pumpFrames(tester, 15);
    expect(client.requests.length, greaterThan(filled));
  });

  testWidgets('a history page with only compaction copies waits for a reader before paging again', (tester) async {
    final client = _Pages(hidden: true);
    final container = await _open(tester, client);
    final chat = container.read(chatProvider('s1').notifier);
    final bytes = chat.events.fold<int>(0, (n, event) => n + (event.data['result'] as String? ?? '').length);
    expect(client.requests, [30]);
    expect(chat.events.length, 2);
    expect(bytes, 'batch-29 '.length * 8192);
    expect(find.text('Question 30'), findsOneWidget);
    await tester.tap(find.text(appL10n.hubSessionLoadEarlier));
    await pumpFrames(tester, 15);
    expect(client.requests, [30, 29]);
    expect(chat.events.length, 3);
  });
}

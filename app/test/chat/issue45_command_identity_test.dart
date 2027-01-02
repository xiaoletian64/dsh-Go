import 'dart:async';

import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/ui/chat/widgets/command_row.dart';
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

class _Client extends DshClient {
  _Client() : super(DshConnection(Uri.parse('http://127.0.0.1:9')));
  final events = StreamController<DshEvent>.broadcast();
  final calls = <Completer<CommandResult>>[];
  late final _mux = _Mux(carrier);

  @override
  _Mux get mux => _mux;

  @override
  Stream<DshEvent> watch(String sessionId, {WatchOptions options = const WatchOptions()}) => events.stream;

  @override
  Future<CommandResult> executeCommand(String sessionId, String line) {
    final result = Completer<CommandResult>();
    calls.add(result);
    return result.future;
  }
}

void main() {
  late _Client client;
  late ProviderContainer container;
  TestWidgetsFlutterBinding.ensureInitialized();
  var seq = 0;
  ChatController chat() => container.read(chatProvider('s').notifier);
  List<CommandNotice> commands() => container.read(chatProvider('s')).commands;
  void emit(String type, String id, {String? kind}) => client.events.add(
    SessionLogEvent.fromJson({
      'seq': ++seq,
      'time': 1792700000000 + seq,
      'type': type,
      'data': type == 'user/message'
          ? {
              'source': {'kind': kind ?? 'user', 'rpcId': id},
            }
          : {'commandId': id, 'name': 'compact', 'kind': ?kind},
    }),
  );

  // Build and subscribe inside testWidgets' virtual clock.
  void setUpChat() {
    seq = 0;
    client = _Client();
    container = ProviderContainer(
      overrides: [
        activeConnectionProvider.overrideWithValue(
          AsyncData(HostConnection(client: client, label: 'Local', isLocal: true)),
        ),
      ],
    );
    container.listen(chatProvider('s'), (_, _) {});
  }

  tearDown(() async {
    container.dispose();
    await client.events.close();
    client.close();
  });

  testWidgets('the durable command is shown once while execute is still waiting', (tester) async {
    setUpChat();
    final running = chat().runCommand('/compact');
    emit('command/run', 'host-command');
    await tester.pump(const Duration(milliseconds: 60));
    expect(commands().map((command) => command.id), ['host-command']);
    expect(commands().single.done, isFalse);

    emit('command/done', 'host-command', kind: 'success');
    await tester.pump(const Duration(milliseconds: 60));
    expect(commands().single.done, isTrue);
    client.calls.single.complete(const CommandResult('host-command', true, 'Finished'));
    expect(await running, isTrue);
    expect(commands().map((command) => command.id), ['host-command']);
    expect(commands().single.text, 'Finished');
  });

  testWidgets('compact summary follows its own command through a late RPC result', (tester) async {
    setUpChat();
    final running = chat().runCommand('/compact');
    emit('command/run', 'first');
    emit('command/run', 'second');
    void summary(String? id, String text) => client.events.add(
      SessionLogEvent.fromJson({
        'seq': ++seq,
        'time': 1792700000000 + seq,
        'type': 'compaction/summary',
        'data': {
          'sourceCommandId': ?id,
          'summary': [
            {'type': 'text', 'text': text},
            {'type': 'reasoning', 'text': 'hidden reasoning'},
            {'type': 'text', 'text': 'second paragraph'},
          ],
        },
      }),
    );
    summary('first', 'retained context');
    summary(null, 'automatic compaction');
    summary('missing', 'not this command');
    emit('command/done', 'second', kind: 'success');
    emit('command/done', 'first', kind: 'success');
    await tester.pump(const Duration(milliseconds: 60));
    client.calls.single.complete(const CommandResult('first', true, 'Finished'));
    expect(await running, isTrue);
    await tester.pumpWidget(
      testApp(Scaffold(body: Column(children: [for (final notice in commands()) CommandRow(notice: notice)]))),
    );
    await tester.pumpAndSettle();
    expect(find.text('查看压缩摘要'), findsOneWidget);
    expect(find.textContaining('retained context'), findsNothing);
    await tester.tap(find.text('查看压缩摘要'));
    await tester.pumpAndSettle();
    expect(find.textContaining('retained context'), findsOneWidget);
    expect(find.textContaining('second paragraph'), findsOneWidget);
    expect(find.textContaining('hidden reasoning'), findsNothing);
    expect(find.textContaining('automatic compaction'), findsNothing);
    expect(find.textContaining('not this command'), findsNothing);
  });

  testWidgets('concurrent commands with identical text keep their distinct host ids', (tester) async {
    setUpChat();
    final first = chat().runCommand('/compact');
    final second = chat().runCommand('/compact');
    emit('command/run', 'one');
    emit('command/run', 'two');
    await tester.pump(const Duration(milliseconds: 60));
    expect(commands().map((command) => command.id), ['one', 'two']);
    client.calls[1].complete(const CommandResult('two', true, 'Second'));
    expect(await second, isTrue);
    client.calls[0].complete(const CommandResult('one', false, 'First failed'));
    expect(await first, isFalse);
    expect(commands().map((command) => command.id), ['one', 'two']);
    expect(commands().map((command) => command.success), [false, true]);
  });

  testWidgets('a result before the log remains finished when command/run arrives', (tester) async {
    setUpChat();
    final running = chat().runCommand('/compact');
    client.calls.single.complete(const CommandResult('host-command', true, 'Finished'));
    await running;
    emit('command/run', 'host-command');
    await tester.pump(const Duration(milliseconds: 60));
    expect(commands(), hasLength(1));
    expect(commands().single.done, isTrue);
    expect(commands().single.seq, 1);
  });

  testWidgets('a /compact transport failure leaves the bottom when the next command starts', (tester) async {
    setUpChat();
    await tester.pump();
    final failed = chat().runCommand('/compact');
    client.calls.single.completeError(const DshTransportException('offline'));
    expect(await failed, isFalse);
    expect(commands().single.success, isFalse);
    final retry = chat().runCommand('/compact');
    expect(commands(), isEmpty);
    client.calls.last.complete(const CommandResult('second', false, 'Failed on the host'));
    await retry;
    emit('command/run', 'second');
    emit('user/message', 'later');
    await tester.pump(const Duration(milliseconds: 60));
    expect(commands().single.text, 'Failed on the host');
    expect(commands().single.seq, 1);
  });

  testWidgets('new messages retire local errors and a late refusal cannot follow the next exchange', (tester) async {
    setUpChat();
    await tester.pump();
    final failed = chat().runCommand('/compact');
    client.calls.single.complete(const CommandResult(null, false, 'Unavailable'));
    await failed;
    expect(commands().single.text, 'Unavailable');
    emit('user/message', 'scheduled', kind: 'notification');
    await tester.pump(const Duration(milliseconds: 60));
    expect(commands().single.text, 'Unavailable');
    emit('user/message', 'first');
    await tester.pump(const Duration(milliseconds: 60));
    expect(commands(), isEmpty);
    final late = chat().runCommand('/compact');
    emit('user/message', 'second');
    await tester.pump(const Duration(milliseconds: 60));
    client.calls.last.completeError(const DshTransportException('late failure'));
    expect(await late, isFalse);
    expect(commands(), isEmpty);
  });

  testWidgets('admission failures without host ids still have an inline result', (tester) async {
    setUpChat();
    // Lets the chat settle what it follows (its panels) before the test drives it.
    await tester.pump(Duration.zero);
    final running = chat().runCommand('/unknown');
    client.calls.single.complete(const CommandResult(null, false, 'Unknown command'));
    expect(await running, isFalse);
    expect(commands(), hasLength(1));
    expect(commands().single.done, isTrue);
    expect(commands().single.text, 'Unknown command');
  });
}

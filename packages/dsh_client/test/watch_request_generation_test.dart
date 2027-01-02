import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

// Synthetic protocol frames on a controlled carrier. The real SDK owns ready,
// loss, pending requests, watch delivery and transcript reduction. Fake time
// advances the default three-second request grace, not a shortened deadline.
class _Carrier extends DshCarrier {
  final links = <_Link>[];
  final response = Completer<RpcResult>();
  final resultSent = Completer<void>();

  @override
  String get kind => 'controlled-request-generation';
  @override
  DshTracer? get tracer => null;
  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) {
    if (endpoint != r'$events/result') throw StateError('unexpected unary call: $endpoint');
    resultSent.complete();
    return response.future;
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async {
    final link = _Link(links.length + 1);
    links.add(link);
    return link;
  }

  @override
  Future<void> close() async {}
}

class _Link implements DshMuxLink {
  _Link(this.number);
  final int number;
  late DshMuxFrameHandler frame;
  late DshMuxLossHandler lost;
  String? eventsId;
  bool closed = false;

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    frame = onFrame;
    lost = onLost;
  }

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    if (endpoint == r'$events') {
      eventsId = streamId;
      return;
    }
    expect(endpoint, 'session/follow');
    frame({
      'type': 'item',
      'streamId': streamId,
      'value': {
        'type': 'snapshot',
        'header': {'id': 'session-1', 'version': 4, 'createdAt': 0, 'isSeeded': false, 'depth': 0},
        'cursor': -1,
        'records': <Object?>[],
        'hasMore': false,
        'projections': <String, Object?>{},
      },
    });
  }

  void host(Object? value) {
    expect(closed, isFalse, reason: 'a retired physical link sends no more frames');
    frame({'type': 'item', 'streamId': eventsId!, 'value': value});
  }

  void ready() => host({
    'type': 'ready',
    'clientId': 'client-$number',
    'host': {'home': '/synthetic'},
  });

  void question(String sessionId, {String? callId, String prompt = 'Choose'}) => host({
    'type': 'waterfall',
    'event': 'user-questions/request',
    'eventId': 'same-id',
    'agentId': sessionId,
    'request': {
      if (callId != null) 'wait': {'callId': callId},
      'questions': [
        {'id': 'choice', 'question': prompt, 'options': <Object?>[]},
      ],
    },
  });

  void approval(String eventId) => host({
    'type': 'waterfall',
    'event': 'approval/request',
    'eventId': eventId,
    'agentId': 'session-1',
    'request': {'toolName': 'synthetic-tool', 'reason': 'test request'},
  });

  void lose() {
    expect(closed, isFalse);
    closed = true;
    lost(const DshCarrierLostException('physical link dropped'), null);
  }

  @override
  void cancel(String streamId) {}
  @override
  Future<void> close(int code, String reason) async => closed = true;
  @override
  void sendItem(String streamId, Object? value) {}
  @override
  void endUplink(String streamId) {}
}

// Broadcast cancellation can use a Future cached in the outer zone. Drain
// both zones, as the existing watch generation regressions do.
Future<void> _pump(FakeAsync clock) async {
  for (var turn = 0; turn < 32; turn++) {
    clock.elapse(Duration.zero);
    await Future<void>.value();
  }
}

void main() {
  for (final replacement in ['none', 'question', 'approval']) {
    test('a withdrawn approval cannot be answered after waiting for ready (replacement: $replacement)', () async {
      final carrier = _Carrier();
      final client = DshClient.withCarrier(carrier);
      addTearDown(client.close);
      final ready = client.mux.ready();
      await Future<void>.delayed(Duration.zero);
      final link = carrier.links.single;
      link.ready();
      link.approval('same-id');
      await ready;
      final old = (client.mux.pendingRequest('same-id') as ApprovalRequestedEvent).request;
      final answer = client.respondApproval(old, ApprovalDecision.allowOnce);
      link.host({'type': 'cancel', 'eventId': 'same-id'});
      if (replacement == 'question') {
        link.question('other', callId: 'next');
      } else if (replacement == 'approval') {
        link.approval('same-id');
      }
      carrier.response.complete(const RpcOk(null));
      await expectLater(answer, throwsStateError);
      expect(carrier.resultSent.isCompleted, isFalse);
      expect(client.mux.pendingRequests, hasLength(replacement == 'none' ? 0 : 1));
    });
  }

  for (final legacy in [false, true]) {
    for (final delayed in [false, true]) {
      test(
        'a reused event ID cannot settle a different call in the same session (legacy: $legacy, delayed: $delayed)',
        () async {
          final carrier = _Carrier();
          final client = DshClient.withCarrier(carrier);
          addTearDown(client.close);
          final ready = client.mux.ready();
          await Future<void>.delayed(Duration.zero);
          final link = carrier.links.single;
          link.ready();
          link.question('same', callId: legacy ? null : 'first');
          await ready;
          UserQuestionRequest pending() =>
              client.mux.pendingRequests.whereType<UserQuestionRequestedEvent>().single.request;
          final stale = pending();
          if (delayed) {
            final rejected = client.rejectQuestion(stale);
            await carrier.resultSent.future;
            link.question('same', callId: legacy ? null : 'second', prompt: legacy ? 'Next' : 'Choose');
            carrier.response.complete(const RpcOk(null));
            await rejected;
          } else {
            link.question('same', callId: legacy ? null : 'second', prompt: legacy ? 'Next' : 'Choose');
            carrier.response.complete(const RpcOk(null));
            await expectLater(client.rejectQuestion(stale), throwsStateError);
            expect(carrier.resultSent.isCompleted, isFalse);
          }
          expect(pending().waitCallId, legacy ? null : 'second');
          expect(pending().questions.single.question, legacy ? 'Next' : 'Choose');
        },
      );
    }
  }

  test('questions from another client cannot answer an identical pending request', () async {
    Future<(DshClient, _Carrier, UserQuestionRequest)> connect() async {
      final carrier = _Carrier();
      final client = DshClient.withCarrier(carrier);
      addTearDown(client.close);
      final ready = client.mux.ready();
      await Future<void>.delayed(Duration.zero);
      carrier.links.single.ready();
      carrier.links.single.question('session-1', callId: 'same-call');
      await ready;
      await Future<void>.delayed(Duration.zero);
      final request = (client.mux.pendingRequests.single as UserQuestionRequestedEvent).request;
      return (client, carrier, request);
    }

    final (_, _, other) = await connect();
    final (client, carrier, current) = await connect();
    carrier.response.complete(const RpcOk(null));
    await expectLater(
      client.answerQuestion(other, const [QuestionAnswer('choice', custom: 'draft')]),
      throwsStateError,
    );
    expect(carrier.resultSent.isCompleted, isFalse);
    await client.rejectQuestion(current);
    expect(carrier.resultSent.isCompleted, isTrue);
  });

  for (final scenario in ['cancel', 'cancel before reconnect', 'cancel after reconnect', 'replace', 'reconnect']) {
    test('same text after $scenario uses the right delivery', () async {
      final carrier = _Carrier();
      final client = DshClient.withCarrier(carrier);
      addTearDown(client.close);
      Future<void> connect() async {
        final ready = client.mux.ready();
        await Future<void>.delayed(Duration.zero);
        carrier.links.last.ready();
        carrier.links.last.question('session-1');
        await ready;
      }

      await connect();
      final first = (client.mux.pendingRequests.single as UserQuestionRequestedEvent).request;
      void cancel() => carrier.links.last.host({'type': 'cancel', 'eventId': first.eventId});
      switch (scenario) {
        case 'cancel':
          cancel();
          carrier.links.last.question('session-1');
        case 'cancel before reconnect':
          cancel();
          client.mux.reconnect();
          await connect();
        case 'cancel after reconnect':
        case 'replace':
          client.mux.reconnect();
          await connect();
          if (scenario == 'cancel after reconnect') cancel();
          carrier.links.last.question('session-1');
        case 'reconnect':
          client.mux.reconnect();
          await connect();
      }
      carrier.response.complete(const RpcOk(null));
      final reply = client.answerQuestion(first, const [QuestionAnswer('choice', custom: 'my answer')]);
      if (scenario != 'reconnect') {
        await expectLater(reply, throwsStateError);
        expect(carrier.resultSent.isCompleted, isFalse);
        expect(client.mux.pendingRequests, hasLength(1));
      } else {
        await reply;
        expect(carrier.resultSent.isCompleted, isTrue);
        expect(client.mux.pendingRequests, isEmpty);
      }
    });
  }

  test('a delayed result from a retired link cannot clear a new question with the same event ID', () async {
    final carrier = _Carrier();
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    Future<void> connect(String session) async {
      final ready = client.mux.ready();
      await Future<void>.delayed(Duration.zero);
      carrier.links.last.ready();
      carrier.links.last.question(session);
      await ready;
    }

    UserQuestionRequest pending() => client.mux.pendingRequests.whereType<UserQuestionRequestedEvent>().single.request;

    await connect('first');
    final rejected = client.rejectQuestion(pending());
    await carrier.resultSent.future;
    client.mux.reconnect();
    await connect('second');
    expect(pending().sessionId, 'second');
    carrier.response.complete(const RpcOk(null));
    await rejected;
    expect(pending().sessionId, 'second');
  });

  for (final includeConnectionEvents in [true, false]) {
    test('a retired ready cannot retract a request (connection events: $includeConnectionEvents)', () async {
      final clock = FakeAsync();
      final carrier = _Carrier();
      final client = clock.run(
        (_) => DshClient.withCarrier(carrier, muxOptions: const MuxOptions(retryCaps: [Duration(hours: 1)])),
      );
      final transcript = ChatTranscript();
      final cancellations = <String>[];
      final errors = <Object>[];
      final sub = clock.run(
        (_) => client
            .watch('session-1', options: WatchOptions(includeConnectionEvents: includeConnectionEvents))
            .listen((event) {
              transcript.apply(event);
              if (event is HostRequestCancelledEvent) cancellations.add(event.eventId);
            }, onError: errors.add),
      );
      try {
        await _pump(clock);
        clock.run((_) {
          carrier.links.single.ready();
          carrier.links.single.approval('approval-a');
        });
        await _pump(clock);
        expect(transcript.pendingApprovals.keys, ['approval-a']);

        clock.run((_) => client.mux.reconnect());
        await _pump(clock);
        clock.run((_) {
          carrier.links.last.ready();
          carrier.links.last.approval('approval-a');
        });
        await _pump(clock);
        expect(client.mux.generation!.number, 2);
        expect(client.mux.pendingRequests, hasLength(1));

        clock.elapse(const Duration(seconds: 1));
        clock.run((_) => carrier.links.last.lose());
        await _pump(clock);
        expect(client.mux.generation, isNull);
        expect(client.mux.pendingRequests, isEmpty);
        // The request was redelivered; only its physical link was lost.
        // Its Host waterfall has not sent cancel or accepted a response.
        clock.elapse(const Duration(seconds: 3));
        await _pump(clock);
        expect(cancellations, isEmpty, reason: 'the old ready no longer proves which requests are pending');
        expect(transcript.pendingApprovals.keys, ['approval-a']);

        // A later stable generation still gets its own grace. This time the
        // Host no longer redelivers the request, so it must be retracted.
        clock.run((_) => client.mux.reconnect());
        await _pump(clock);
        clock.run((_) => carrier.links.last.ready());
        await _pump(clock);
        expect(client.mux.generation!.number, 3);
        clock.elapse(const Duration(milliseconds: 2999));
        await _pump(clock);
        expect(cancellations, isEmpty);
        clock.elapse(const Duration(milliseconds: 1));
        await _pump(clock);
        expect(cancellations, ['approval-a']);
        expect(transcript.pendingApprovals, isEmpty);
        expect(errors, isEmpty);
      } finally {
        unawaited(sub.cancel());
        unawaited(client.close());
        await _pump(clock);
      }
    });
  }

  for (final nextSession in <String?>['session-2', null]) {
    test('a stable ready retracts an absent request after its grace (other session: $nextSession)', () async {
      final clock = FakeAsync();
      final carrier = _Carrier();
      final client = clock.run(
        (_) => DshClient.withCarrier(carrier, muxOptions: const MuxOptions(retryCaps: [Duration(hours: 1)])),
      );
      final transcript = ChatTranscript();
      final cancellations = <String>[];
      final errors = <Object>[];
      final sub = clock.run(
        (_) => client.watch('session-1').listen((event) {
          transcript.apply(event);
          if (event is HostRequestCancelledEvent) cancellations.add(event.eventId);
        }, onError: errors.add),
      );
      try {
        await _pump(clock);
        clock.run((_) {
          carrier.links.single.ready();
          carrier.links.single.approval('still-pending');
          carrier.links.single.approval('settled-elsewhere');
          carrier.links.single.question('session-1');
        });
        await _pump(clock);
        final first = transcript.pendingQuestions['same-id'];
        expect(first, isNotNull);
        clock.run((_) => client.mux.reconnect());
        await _pump(clock);
        clock.run((_) {
          carrier.links.last.ready();
          carrier.links.last.approval('still-pending');
          if (nextSession != null) carrier.links.last.question(nextSession);
        });
        await _pump(clock);
        clock.elapse(const Duration(milliseconds: 2999));
        await _pump(clock);
        expect(cancellations, isEmpty);
        clock.elapse(const Duration(milliseconds: 1));
        await _pump(clock);
        expect(cancellations, ['settled-elsewhere', 'same-id']);
        expect(transcript.pendingQuestions, isEmpty);
        expect(transcript.pendingApprovals.keys, ['still-pending']);
        // A later question with identical content starts a fresh answer.
        clock.run((_) => carrier.links.last.question('session-1'));
        await _pump(clock);
        expect(transcript.pendingQuestions['same-id'], isNot(same(first)));
        expect(errors, isEmpty);
      } finally {
        unawaited(sub.cancel());
        unawaited(client.close());
        await _pump(clock);
      }
    });
  }
}

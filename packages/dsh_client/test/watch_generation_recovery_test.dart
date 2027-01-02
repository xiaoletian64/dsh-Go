import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';

// Only transport is controlled. Watch, mux ready/generations, RPC and history
// parsing are the real SDK, driven on fake time without a live Host.
class _Carrier extends DshCarrier {
  final links = <_Link>[];
  final pages = <Completer<RpcResult>>[];
  final follows = <_Link>[];

  @override
  String get kind => 'controlled-watch-recovery';
  @override
  DshTracer? get tracer => null;
  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) {
    expect(endpoint, 'session/page');
    final reply = Completer<RpcResult>();
    pages.add(reply);
    return reply.future;
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async {
    final link = _Link(this);
    links.add(link);
    return link;
  }

  @override
  Future<void> close() async {}
}

class _Link implements MuxTransferLink {
  _Link(this.carrier);
  final _Carrier carrier;
  late DshMuxFrameHandler frame;
  String? eventsId;
  String? followId;
  final cancelled = <String>[];
  bool writeClosed = false;
  @override
  late void Function(String, MuxTransferProgress) onTransfer;

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) => frame = onFrame;
  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    if (endpoint == r'$events') {
      eventsId = streamId;
    } else {
      expect(endpoint, 'session/follow');
      followId = streamId;
      carrier.follows.add(this);
    }
  }

  void ready() => frame({
    'type': 'item',
    'streamId': eventsId!,
    'value': {
      'type': 'ready',
      'clientId': 'same-client-id',
      'host': {'home': '/synthetic'},
    },
  });
  void item(Object? value) => frame({'type': 'item', 'streamId': followId!, 'value': value});
  @override
  void cancel(String streamId) {
    cancelled.add(streamId);
    if (writeClosed) throw StateError('Client is closed');
  }

  @override
  Future<void> close(int code, String reason) async {}
  @override
  void sendItem(String streamId, Object? value) {}
  @override
  void endUplink(String streamId) {}
}

// Broadcast subscription cancellation can return an SDK-cached Future from
// the outer zone. Drain that zone too; do not mistake it for a product wait.
Future<void> pump(FakeAsync clock) async {
  for (var turn = 0; turn < 32; turn++) {
    clock.elapse(Duration.zero);
    await Future<void>.value();
  }
}

void main() {
  final frames = loadJsonl('follow_reply_ok.jsonl').cast<Map<String, Object?>>();
  final initial = frames.first;
  final sessionId = (initial['header']! as Map)['id']! as String;
  Map<String, Object?> event(int seq) =>
      frames.firstWhere((f) => f['type'] == 'event' && (f['event']! as Map)['seq'] == seq);
  final recovered = {
    ...initial,
    'cursor': 8,
    'records': [for (var seq = 5; seq <= 8; seq++) event(seq)],
  };
  final errors = <Object>[
    const DshHttpException(401, 'old request unauthorized'),
    const DshHttpException(403, 'old request forbidden'),
    const DshCarrierRefusedException('unauthorized', 'old request refused'),
  ];

  for (final situation in ['silent', 'progress', 'stalled', 'empty', 'cancel', 'closed writer', 'passive']) {
    test('#4044 initial follow $situation leaves an established connection and idle chat alone', () async {
      final clock = FakeAsync();
      final carrier = _Carrier();
      final client = clock.run(
        (_) => DshClient.withCarrier(carrier, muxOptions: const MuxOptions(retryCaps: [Duration.zero])),
      );
      final received = <DshEvent>[];
      final errors = <Object>[];
      final sub = clock.run(
        (_) => client
            .watch(
              sessionId,
              options: WatchOptions(includeSyncEvents: situation != 'passive', includeHostEvents: false),
            )
            .listen(received.add, onError: errors.add),
      );
      try {
        await pump(clock);
        final link = carrier.links.single;
        link.ready();
        await pump(clock);
        final first = link.followId!;
        if (situation == 'empty') {
          for (var i = 0; i < 6; i++) {
            link.frame({'type': 'end', 'streamId': link.followId});
            await pump(clock);
            clock.elapse(const Duration(seconds: 1));
            await pump(clock);
          }
          expect(carrier.follows, hasLength(6));
          expect(errors.single, isA<DshTransportException>());
          expect(link.cancelled, isEmpty);
          return;
        }
        if (situation == 'cancel' || situation == 'closed writer') {
          link.writeClosed = situation == 'closed writer';
          var stopped = false;
          unawaited(sub.cancel().then((_) => stopped = true, onError: errors.add));
          await pump(clock);
          clock.elapse(const Duration(minutes: 4));
          expect(link.cancelled, [first]);
          expect(carrier.follows, hasLength(1));
          expect(errors, isEmpty);
          expect(stopped, isTrue);
          return;
        }
        if (situation == 'progress' || situation == 'stalled') {
          for (var i = 1; i <= 3; i++) {
            clock.elapse(const Duration(seconds: 90));
            clock.run(
              (_) => link.onTransfer(first, (
                receivedBytes: 1024 * i,
                totalBytes: 4096,
                receivedChunks: i,
                totalChunks: 4,
              )),
            );
            await pump(clock);
          }
          expect(received.whereType<SessionSyncEvent>().last.transfer?.receivedChunks, 3);
          clock.elapse(Duration(seconds: situation == 'progress' ? 90 : 120));
        } else {
          clock.elapse(const Duration(minutes: 2));
        }
        await pump(clock);
        final retried = situation == 'silent' || situation == 'stalled';
        expect(link.cancelled, retried ? [first] : isEmpty);
        expect(carrier.follows, hasLength(retried ? 2 : 1));
        if (retried) {
          expect(received.whereType<SessionSyncEvent>().last.retry, 1);
          expect(link.followId, isNot(first));
          link.frame({'type': 'item', 'streamId': first, 'value': initial});
          await pump(clock);
          expect(received.whereType<SessionSnapshotEvent>(), isEmpty);
        }
        link.item(initial);
        await pump(clock);
        clock.elapse(const Duration(hours: 1));
        await pump(clock);
        expect(carrier.links, hasLength(1));
        expect(carrier.follows, hasLength(retried ? 2 : 1));
        expect(received.whereType<SessionSnapshotEvent>(), hasLength(1));
        expect(errors, isEmpty);
      } finally {
        unawaited(sub.cancel());
        unawaited(client.close());
        await pump(clock);
      }
    });
  }

  for (final snapshotGap in [false, true]) {
    for (final error in errors) {
      test(
        'reopens with the ready successor before old ${snapshotGap ? 'snapshot' : 'live'} history rejects with $error',
        () async {
          final async = FakeAsync();
          final carrier = _Carrier();
          final client = async.run(
            (_) => DshClient.withCarrier(carrier, muxOptions: const MuxOptions(retryCaps: [Duration.zero])),
          );
          final received = <DshEvent>[];
          final failures = <Object>[];
          var done = false;
          final sub = async.run(
            (_) => client
                .watch(sessionId, options: WatchOptions(includeSyncEvents: snapshotGap, includeHostEvents: false))
                .listen(received.add, onError: failures.add, onDone: () => done = true),
          );
          try {
            await pump(async);
            carrier.links.single.ready();
            await pump(async);
            carrier.links.single.item(initial);
            await pump(async);
            expect(received.whereType<SessionSnapshotEvent>(), hasLength(1));
            if (snapshotGap) {
              async.run((_) => client.mux.reconnect());
              await pump(async);
              carrier.links.last.ready();
              await pump(async);
              carrier.links.last.item({
                ...recovered,
                'records': [event(8)],
              });
            } else {
              carrier.links.single.item(event(8));
            }
            await pump(async);
            expect(carrier.pages, hasLength(1), reason: 'real history RPC is pending');
            final oldGeneration = client.mux.generation;
            final opensBefore = carrier.follows.length;
            async.run((_) => client.mux.reconnect());
            await pump(async);
            expect(carrier.links, hasLength(snapshotGap ? 3 : 2));
            final successor = carrier.links.last;
            successor.ready();
            await pump(async); // The non-replay generation event has been delivered.
            expect(client.mux.generation, isNotNull);
            expect(client.mux.generation, isNot(same(oldGeneration)));
            expect(client.mux.state, DshConnectionState.connected);
            expect(carrier.follows, hasLength(opensBefore + 1), reason: 'do not await the old page');
            expect(carrier.follows.last, same(successor));
            expect(done, isFalse);
            carrier.pages.single.completeError(error);
            await pump(async);
            expect(carrier.follows, hasLength(opensBefore + 1), reason: 'late refusal must not disrupt the successor');
            expect(carrier.follows.last, same(successor));
            successor.item(recovered);
            await pump(async);
            expect(received.whereType<SessionSnapshotEvent>(), hasLength(2));
            expect(failures, isEmpty);
          } finally {
            unawaited(sub.cancel());
            unawaited(client.close());
            await pump(async);
          }
        },
      );
    }
  }

  for (final ending in ['reconnect', 'stop', 'close']) {
    test('same-generation refusal waits without spinning, then $ending settles it', () async {
      final async = FakeAsync();
      final carrier = _Carrier();
      final client = async.run(
        (_) => DshClient.withCarrier(carrier, muxOptions: const MuxOptions(retryCaps: [Duration.zero])),
      );
      final failures = <Object>[];
      var done = false;
      final sub = async.run(
        (_) => client
            .watch(sessionId, options: const WatchOptions(includeHostEvents: false))
            .listen((_) {}, onError: failures.add, onDone: () => done = true),
      );
      try {
        await pump(async);
        carrier.links.single.ready();
        await pump(async);
        carrier.links.single.item(initial);
        carrier.links.single.item(event(8));
        await pump(async);
        expect(carrier.pages, hasLength(1));
        carrier.pages.single.completeError(errors.first);
        await pump(async);
        async.elapse(const Duration(minutes: 1));
        expect(carrier.follows, hasLength(1));
        expect(carrier.pages, hasLength(1));
        expect(failures, isEmpty);
        expect(done, isFalse);
        if (ending == 'reconnect') {
          async.run((_) => client.mux.reconnect());
          await pump(async);
          carrier.links.last.ready();
          await pump(async);
          expect(carrier.follows, hasLength(2));
        } else if (ending == 'stop') {
          var cancelled = false;
          unawaited(sub.cancel().then((_) => cancelled = true));
          await pump(async);
          expect(cancelled, isTrue);
          async.run((_) => client.mux.reconnect());
          await pump(async);
          carrier.links.last.ready();
          await pump(async);
          expect(carrier.follows, hasLength(1));
        } else {
          unawaited(client.close());
          await pump(async);
          expect(done, isTrue);
          expect(carrier.follows, hasLength(1));
        }
      } finally {
        unawaited(sub.cancel());
        unawaited(client.close());
        await pump(async);
      }
    });
  }
  for (final closeClient in [false, true]) {
    test(
      'late refusal after successor ready cannot revive ${closeClient ? 'closed client' : 'stopped watch'}',
      () async {
        final clock = FakeAsync();
        final carrier = _Carrier();
        final client = clock.run(
          (_) => DshClient.withCarrier(carrier, muxOptions: const MuxOptions(retryCaps: [Duration.zero])),
        );
        final failures = <Object>[];
        final sub = clock.run(
          (_) => client
              .watch(sessionId, options: const WatchOptions(includeHostEvents: false))
              .listen((_) {}, onError: failures.add),
        );
        try {
          await pump(clock);
          carrier.links.single.ready();
          await pump(clock);
          carrier.links.single.item(initial);
          carrier.links.single.item(event(8));
          await pump(clock);
          expect(carrier.pages, hasLength(1));
          clock.run((_) => client.mux.reconnect());
          await pump(clock);
          carrier.links.last.ready();
          await pump(clock);
          expect(client.mux.generation!.number, 2);
          expect(carrier.follows, hasLength(2), reason: 'replacement follows before old refusal');
          if (closeClient) {
            unawaited(client.close());
          } else {
            unawaited(sub.cancel());
          }
          await pump(clock);
          carrier.pages.single.completeError(errors.first);
          await pump(clock);
          expect(carrier.follows, hasLength(2), reason: 'the late failure cannot reopen the watch');
          expect(failures, isEmpty);
        } finally {
          unawaited(sub.cancel());
          unawaited(client.close());
          await pump(clock);
        }
      },
    );
  }
}

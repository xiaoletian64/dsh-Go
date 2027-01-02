import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/src/carrier/tunnel_carrier.dart';
import 'package:dsh_remote/src/channel/rpc_client.dart';
import 'package:dsh_remote/src/channel/secure_channel.dart';
import 'package:test/test.dart';

import 'support/fake_remote.dart' show followSnapshot, logRecord;

class _Channel implements SecureChannel {
  @override
  void checkControlHealth() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Control only the tunnel replies. Mux, watch, error mapping and RPC dispatch
// run as they do for an authenticated Remote Host.
class _Rpc implements RemoteRpcClient {
  @override
  final channel = _Channel();
  final probeReply = Completer<Object?>();
  int probes = 0;
  final _events = StreamController<RemoteEvent>.broadcast();
  final _done = Completer<SecureChannelClosed>();
  final reads = <Map<String, Object?>>[];
  final follows = <String>[];
  final followRequests = <Map<String, Object?>>[];
  final closes = <String>[];
  final openBudgets = <String, Duration?>{};
  Duration? closeBudget;
  Future<void> Function()? beforeFollow;
  RemoteRpcException? firstFailure;
  RemoteRpcException? firstTransferFailure;
  final released = <String>[];
  final budgets = <Duration?>[];
  final chunks = <String>[];
  Future<void> Function()? beforeChunk;
  static const transferId = '00000000-0000-0000-0000-000000000001';

  void transfer(String streamId, String value) {
    final bytes = utf8.encode(jsonEncode({'streamId': streamId, 'hasValue': true, 'value': value}));
    for (var offset = 0; offset < bytes.length; offset += remoteTransferChunkBytes) {
      chunks.add(base64Encode(bytes.skip(offset).take(remoteTransferChunkBytes).toList()));
    }
    _events.add(
      RemoteEvent('harness.remote.frame', {
        'streamId': streamId,
        'hasValue': true,
        'transfer': {
          'kind': 'chunked',
          'transferId': transferId,
          'totalBytes': bytes.length,
          'totalChunks': chunks.length,
        },
      }),
    );
  }

  String? eventStream;
  void sendSessionChange() => _events.add(
    RemoteEvent('harness.remote.frame', {
      'streamId': eventStream,
      'hasValue': true,
      'value': {
        'type': 'emit',
        'event': 'api-session/status',
        'args': ['s', true],
      },
    }),
  );
  FutureOr<Object?> Function(Map<String, Object?> request)? read;

  @override
  Stream<RemoteEvent> get events => _events.stream;
  @override
  Future<SecureChannelClosed> get done => _done.future;
  @override
  bool get isClosed => _done.isCompleted;

  @override
  Future<Object?> call(String method, Object? params, {Duration? timeout}) async {
    if (method == 'harness.transport.describe') {
      probes++;
      return probeReply.future;
    }
    final request = params! as Map<String, Object?>;
    if (method == 'harness.remote.call') {
      reads.add(request);
      return read!(request);
    }
    if (method == 'harness.remote.transfer.read') {
      budgets.add(timeout);
      if (firstTransferFailure case final failure?) throw failure;
      await beforeChunk?.call();
      final index = request['index']! as int;
      return {'transferId': transferId, 'index': index, 'data': chunks[index]};
    }
    if (method == 'harness.remote.transfer.close') {
      released.add(request['transferId']! as String);
      return {'closed': true};
    }
    final id = request['streamId']! as String;
    if (method == 'harness.remote.stream.close') {
      closeBudget = timeout;
      closes.add(id);
      return {'closed': true};
    }
    expect(method, 'harness.remote.stream.open');
    openBudgets[request['endpoint']! as String] = timeout;
    final events = request['endpoint'] == r'$events';
    if (events) {
      eventStream = id;
    } else {
      expect(request['endpoint'], 'session/follow');
      follows.add(id);
      if (request['payload'] case {'args': {'request': final Map<String, Object?> args}}) {
        followRequests.add(args);
      }
      if (beforeFollow != null) await beforeFollow!();
      if (follows.length == 1 && firstFailure != null) throw firstFailure!;
      if (follows.length == 1 && firstTransferFailure != null) {
        transfer(id, 'unavailable');
        return {'opened': true};
      }
    }
    _events.add(
      RemoteEvent('harness.remote.frame', {
        'streamId': id,
        'hasValue': true,
        'value': events
            ? {
                'type': 'ready',
                'clientId': 'test',
                'host': {'home': '/test'},
              }
            : followSnapshot('s'),
      }),
    );
    return {'opened': true};
  }

  @override
  Future<void> close() async {
    if (isClosed) return;
    _done.complete(const SecureChannelClosed('CLIENT_CLOSED', 'test finished', retryable: false));
    await _events.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Rpc host;
  Future<DshClient> connect({
    String? version,
    Duration callTimeout = const Duration(seconds: 65),
    Duration? controlTimeout,
    bool legacy = false,
  }) async {
    host = _Rpc();
    final carrier = RemoteTunnelCarrier(
      hostId: 'host',
      callTimeout: callTimeout,
      streamControlTimeout: controlTimeout,
      open: (_) async => RemoteHostSession(
        rpc: host,
        capabilities: legacy ? const [] : [SessionArchiveFilter.capability, 'harness.remote.stream.transfer.v1'],
        harnessVersion: version,
      ),
    );
    final client = DshClient.withCarrier(carrier, muxOptions: const MuxOptions(retryCaps: [Duration.zero]));
    addTearDown(client.close);
    await client.mux.ready();
    return client;
  }

  Map<String, Object?> rows(String id) => {
    'ok': true,
    'value': {
      'items': [
        {'sessionId': id},
      ],
    },
  };

  test('a probe belongs to the tunnel it started on, including late completion', () async {
    final old = _Rpc()..read = (_) => rows('old');
    final next = _Rpc()..read = (_) => rows('new');
    final sessions = [old, next].iterator;
    final carrier = RemoteTunnelCarrier(
      hostId: 'host',
      open: (_) async {
        expect(sessions.moveNext(), isTrue);
        return RemoteHostSession(rpc: sessions.current, capabilities: []);
      },
    );
    addTearDown(carrier.close);
    await DshRpc(carrier).call('session/list');
    final stale = carrier.probe();
    carrier.reconnect();
    await DshRpc(carrier).call('session/list');
    final fresh = carrier.probe();
    expect(next.probes, 1);
    old.probeReply.completeError(const RemoteRpcException('RPC_TIMEOUT', 'old', isLocal: true));
    await stale;
    expect(carrier.probe(), same(fresh));
    expect(next.isClosed, isFalse);
    next.probeReply.complete({});
    expect(await fresh, isTrue);
  });

  test('four readers share one in-flight list, archive filters stay distinct', () async {
    final client = await connect();
    host.read = (request) => rows(request['archivedFilter'] as String? ?? 'all');
    final results = await Future.wait([
      for (var i = 0; i < 4; i++) client.listSessions(),
      client.listSessionsFor(SessionArchiveFilter.active),
      client.listSessionsFor(SessionArchiveFilter.active),
      client.listSessionsFor(SessionArchiveFilter.archived),
    ]);
    expect(results.map((r) => r.single.sessionId), ['all', 'all', 'all', 'all', 'active', 'active', 'archived']);
    expect(host.reads, hasLength(3));
    await client.listSessions();
    expect(host.reads, hasLength(4));
  });

  test('shared failures reach all readers and release the next request', () async {
    final client = await connect();
    host.read = (_) => throw const RemoteRpcException('RPC_TIMEOUT', 'timeout', isLocal: true);
    await Future.wait([
      for (var i = 0; i < 4; i++) expectLater(client.listSessions(), throwsA(isA<DshTransportException>())),
    ]);
    expect(host.reads, hasLength(1));
    host.read = (_) => rows('ok');
    expect((await client.listSessions()).single.sessionId, 'ok');
    expect(host.reads, hasLength(2));
  });

  for (final change in ['host event', 'rename', 'reconnect']) {
    test('a $change splits in-flight reads and late cleanup preserves the new request', () async {
      final client = await connect();
      final old = Completer<Object?>();
      final next = Completer<Object?>();
      host.read = (_) => old.future;
      final stale = client.listSessions();
      await Future<void>.delayed(Duration.zero);
      switch (change) {
        case 'host event':
          final updated = client.hostEvents.first;
          host.sendSessionChange();
          await updated;
        case 'rename':
          host.read = (_) => {
            'ok': true,
            'value': {'title': 'renamed'},
          };
          await client.renameSession('s', 'renamed');
        case 'reconnect':
          host = _Rpc();
          client.mux.reconnect();
          await client.mux.ready();
      }
      host.read = (_) => next.future;
      final fresh = client.listSessions();
      expect(fresh, isNot(same(stale)));
      old.complete(rows('old'));
      await stale;
      expect(client.listSessions(), same(fresh));
      next.complete(rows('new'));
      expect((await fresh).single.sessionId, 'new');
    });
  }

  for (final legacy in [true, false]) {
    test('a slow history acknowledgement gets the RPC budget without delaying controls (legacy=$legacy)', () async {
      final client = await connect(legacy: legacy);
      host.beforeFollow = () async {
        // Simulate a Host that prepares the first snapshot before acknowledging.
        if (host.openBudgets['session/follow']! < const Duration(seconds: 45)) {
          throw const RemoteRpcException('RPC_TIMEOUT', 'slow history', isLocal: true);
        }
      };
      final snapshot = await client.watch('s').where((event) => event is SessionSnapshotEvent).first;
      expect(snapshot, isA<SessionSnapshotEvent>());
      expect(host.follows, hasLength(1));
      expect(host.openBudgets, {
        r'$events': const Duration(seconds: 15),
        'session/follow': const Duration(seconds: 65),
      });
      expect(host.closeBudget, const Duration(seconds: 15));
    });
  }

  test('explicit control budget wins and cancelling a pending open ignores its late reply', () async {
    const control = Duration(seconds: 12);
    final client = await connect(controlTimeout: control);
    final started = Completer<void>();
    final release = Completer<void>();
    host.beforeFollow = () {
      started.complete();
      return release.future;
    };
    final stream = client.mux.open('session/follow', const {});
    final received = <Object?>[];
    final sub = stream.items.listen(received.add);
    await started.future;
    await sub.cancel();
    expect(host.closes, [stream.streamId]);
    expect(host.openBudgets['session/follow'], control);
    expect(host.closeBudget, control);
    release.complete();
    await pumpEventQueue();
    expect(received, isEmpty);
    expect(host.closes, [stream.streamId]);
  });

  test('a progressing follow frame may take longer than one RPC timeout', () async {
    const budget = Duration(milliseconds: 100);
    final client = await connect(callTimeout: budget);
    host.beforeChunk = () => Future<void>.delayed(const Duration(milliseconds: 55));
    final stream = client.mux.open('session/follow', const {});
    final value = 'x' * (remoteTransferChunkBytes * 2);
    final frames = stream.items.take(2).toList();
    host.transfer(stream.streamId, value);
    expect((await frames).last, value);
    expect(host.budgets, [budget, budget, budget]);
    expect(host.released, [_Rpc.transferId]);
  });

  test('cancelling a stalled follow releases its transfer before the read completes', () async {
    final client = await connect();
    final started = Completer<void>();
    final release = Completer<void>();
    host.beforeChunk = () {
      started.complete();
      return release.future;
    };
    final stream = client.mux.open('session/follow', const {});
    final sub = stream.items.listen((_) {});
    host.transfer(stream.streamId, 'x' * remoteTransferChunkBytes);
    await started.future;
    await sub.cancel();
    final releasedOnCancel = host.released.toList();
    release.complete();
    await Future<void>.delayed(Duration.zero);
    expect(releasedOnCancel, [_Rpc.transferId]);
    expect(host.released, hasLength(1));
    expect(host.budgets, hasLength(1));
  });

  test('a failed chunk marked retryable reopens follow without replaying its consumed index', () async {
    final client = await connect();
    host.firstTransferFailure = const RemoteRpcException('RPC_TIMEOUT', 'stalled read', retryable: true);
    expect(await client.watch('s').first, isA<SessionSnapshotEvent>());
    expect(host.follows, hasLength(2));
    expect(host.budgets, hasLength(1));
    expect(host.released, [_Rpc.transferId]);
    expect(host.closes, contains(host.follows.first));
  });

  test('a refused transfer stays terminal and releases its snapshot', () async {
    final client = await connect();
    host.firstTransferFailure = const RemoteRpcException('FORBIDDEN', 'not permitted');
    await expectLater(client.watch('s').first, throwsA(isA<DshRemoteException>()));
    expect(host.follows, hasLength(1));
    expect(host.released, [_Rpc.transferId]);
  });

  test('a missing follow acknowledgement retries on the same live connection', () async {
    final client = await connect();
    final generation = client.mux.generation;
    host.firstFailure = const RemoteRpcException('RPC_TIMEOUT', 'timeout', isLocal: true, retryable: true);
    final snapshot = await client.watch('s').where((event) => event is SessionSnapshotEvent).first;
    expect(snapshot, isA<SessionSnapshotEvent>());
    expect(client.mux.generation, same(generation));
    expect(host.follows, hasLength(2));
    expect(host.closes, contains(host.follows.first));
  });

  test('oversize initial history narrows the window on the same live relay', () async {
    final client = await connect(legacy: true);
    final generation = client.mux.generation;
    host.firstFailure = const RemoteRpcException('RESPONSE_TOO_LARGE', 'snapshot');
    const options = WatchOptions(maxMessages: 60);
    expect(await client.watch('s', options: options).first, isA<SessionSnapshotEvent>());
    expect(host.followRequests.map((r) => r['maxMessages']), [60, 30]);
    expect(host.followRequests.last['turnWindow'], {'minMessages': 30, 'minTurns': 2});
    expect(host.followRequests.last['address'], host.followRequests.first['address']);
    expect(host.closes, contains(host.follows.first));
    expect(client.mux.generation, same(generation));
  });

  test('an oversized single message cannot be split by retrying', () async {
    final client = await connect(legacy: true);
    host.firstFailure = const RemoteRpcException('RESPONSE_TOO_LARGE', 'single message');
    const options = WatchOptions(maxMessages: 1, turnWindow: TurnWindow(1, 1));
    await expectLater(client.watch('s', options: options).drain<void>(), throwsA(isA<DshRemoteException>()));
    expect(host.follows, hasLength(1));
  });

  test('a terminal refusal does not reopen the stream', () async {
    final client = await connect();
    host.firstFailure = const RemoteRpcException('FORBIDDEN', 'denied');
    await expectLater(client.watch('s').drain<void>(), throwsA(isA<DshRemoteException>()));
    expect(host.follows, hasLength(1));
  });

  for (final (version, endpoint) in [
    ('0.3.0-rc.2', 'session/page'),
    ('0.3.0-rc.3', 'session/events'),
    ('0.4.0-alpha.1', 'session/events'),
  ]) {
    test('history on $version preserves cursor, window and record order', () async {
      final client = await connect(version: version);
      host.read = (_) => {
        'ok': true,
        'value': {
          'records': [
            for (final seq in [2, 3]) logRecord(seq, 'turn/start', {'turn': seq}),
          ],
          'hasMore': true,
        },
      };
      final page = await client.history(
        's',
        throughSeq: 10,
        beforeSeq: 4,
        maxMessages: 20,
        turnWindow: const TurnWindow(5, 2),
      );
      expect(host.reads.single['endpoint'], endpoint);
      expect(host.reads.single['payload'], {
        'args': {
          'request': {
            'address': {'kind': 'session', 'sessionId': 's'},
            'throughSeq': 10,
            'beforeSeq': 4,
            'maxMessages': 20,
            'turnWindow': {'minMessages': 5, 'minTurns': 2},
          },
        },
      });
      expect(page.events.map((e) => e.seq), [2, 3]);
      expect(page.hasMore, isTrue);
    });
  }

  test('an oversize page keeps both cursors, then reuses the smaller budget', () async {
    final client = await connect(legacy: true);
    final window = HistoryWindow(turnWindow: const TurnWindow(50, 2));
    host.read = (r) {
      final request = ((r['payload'] as Map)['args'] as Map)['request'] as Map;
      if (request['maxMessages'] as int > 40) throw const RemoteRpcException('RESPONSE_TOO_LARGE', 'page');
      return {
        'ok': true,
        'value': {
          'records': [
            logRecord((request['beforeSeq'] as int) - 1, 'turn/start', {'turn': 1}),
          ],
          'hasMore': true,
        },
      };
    };
    final page = await window.read(client, 's', throughSeq: 200, beforeSeq: 98, current: () => true);
    expect(page.events.single.seq, 97);
    expect(page.hasMore, isTrue);
    await window.read(client, 's', throughSeq: 200, beforeSeq: 97, current: () => true);
    final pages = host.reads.map((r) => ((r['payload'] as Map)['args'] as Map)['request'] as Map);
    expect(pages.map((r) => r['maxMessages']), [500, 250, 125, 62, 31, 31]);
    expect(pages.map((r) => r['throughSeq']), everyElement(200));
    expect(pages.map((r) => r['beforeSeq']), [98, 98, 98, 98, 98, 97]);
    expect(pages.last['turnWindow'], {'minMessages': 31, 'minTurns': 2});
  });

  test('a retired page never starts another read after an explicit size refusal', () async {
    final client = await connect(legacy: true);
    var current = true;
    host.read = (_) {
      current = false;
      throw const RemoteRpcException('RESPONSE_TOO_LARGE', 'page');
    };
    final page = HistoryWindow().read(client, 's', throughSeq: 40, beforeSeq: 20, current: () => current);
    await expectLater(page, throwsA(isA<DshRemoteException>()));
    expect(host.reads, hasLength(1));
  });

  test('unknown version falls forward only for the missing page endpoint', () async {
    final client = await connect();
    host.read = (request) => request['endpoint'] == 'session/page'
        ? {
            'ok': false,
            'error': {
              'code': 'gateway/invocation-unavailable',
              'message': 'gone',
              'details': {'endpoint': 'session/page'},
            },
          }
        : {
            'ok': true,
            'value': {'records': [], 'hasMore': false},
          };
    await client.history('s', throughSeq: 5);
    expect(host.reads.map((r) => r['endpoint']), ['session/page', 'session/events']);
    expect(host.reads.last['payload'], host.reads.first['payload']);
    host.read = (_) => {
      'ok': false,
      'error': {'code': 'session/not-found', 'message': 'gone'},
    };
    await expectLater(client.history('s', throughSeq: 5), throwsA(isA<DshRemoteException>()));
    expect(host.reads, hasLength(3));
  });
}

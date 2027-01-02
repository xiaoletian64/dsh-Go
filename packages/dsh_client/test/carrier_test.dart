import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

/// In-memory carrier: a scripted Host behind [DshClient.withCarrier].
class _MemoryCarrier extends DshCarrier {
  final Map<String, FutureOr<RpcResult> Function(Map<String, Object?> args)> handlers = {};
  final List<_MemoryLink> links = [];
  final List<(String, Map<String, Object?>)> calls = [];
  Object? refuseWith;
  bool uplink = true;
  Set<String>? allowed;
  int clientIds = 0;
  void Function(_MemoryLink link, String streamId, String endpoint, Map<String, Object?> payload)? onOpen;

  @override
  String get kind => 'memory';

  @override
  DshTracer? get tracer => null;

  @override
  bool get supportsUplink => uplink;

  @override
  bool allowsEndpoint(String endpoint) => allowed?.contains(endpoint) ?? true;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    calls.add((endpoint, args));
    if (!allowsEndpoint(endpoint)) {
      return const RpcError(DshRemoteException('METHOD_NOT_ALLOWED', 'not on the allow-list'));
    }
    return handlers[endpoint]?.call(args) ?? const RpcError(DshRemoteException('gateway/not-found', 'missing'));
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async {
    final refusal = refuseWith;
    if (refusal != null) throw refusal;
    final link = _MemoryLink(this);
    links.add(link);
    return link;
  }

  @override
  Future<void> close() async {}
}

class _MemoryLink implements DshMuxLink {
  _MemoryLink(this.carrier);

  final _MemoryCarrier carrier;
  late DshMuxFrameHandler onFrame;
  late DshMuxLossHandler onLost;
  late String eventsId;
  final List<String> cancelled = [];
  final List<Object?> uplinked = [];
  bool closed = false;

  void item(String streamId, Object? value) => onFrame({'type': 'item', 'streamId': streamId, 'value': value});

  void lose() => onLost(const DshCarrierLostException('memory link dropped'), null);

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    this.onFrame = onFrame;
    this.onLost = onLost;
  }

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    if (endpoint == r'$events') {
      eventsId = streamId;
      scheduleMicrotask(
        () => item(streamId, {
          'type': 'ready',
          'clientId': 'memory-${++carrier.clientIds}',
          'host': {'home': '/h'},
        }),
      );
      return;
    }
    carrier.onOpen?.call(this, streamId, endpoint, payload);
  }

  @override
  void sendItem(String streamId, Object? value) => uplinked.add(value);

  @override
  void endUplink(String streamId) => uplinked.add(#end);

  @override
  void cancel(String streamId) => cancelled.add(streamId);

  @override
  Future<void> close(int code, String reason) async => closed = true;
}

const fastMux = MuxOptions(readyTimeout: Duration(seconds: 2), retryCaps: [Duration(milliseconds: 10)]);

void main() {
  group('initial permission preset', () {
    late _MemoryCarrier carrier;
    late DshClient client;

    setUp(() {
      carrier = _MemoryCarrier();
      carrier.handlers['commands/execute'] = (args) => const RpcOk({
        'commandId': 'manual',
        'result': {'kind': 'success', 'text': 'preset read-only'},
      });
      client = DshClient.withCarrier(carrier);
      addTearDown(client.close);
    });

    test('initial setup uses the typed preset endpoint while manual commands remain visible', () async {
      carrier.handlers['permissionPresets/set'] = (args) {
        expect(args, {
          'request': {'sessionId': 's', 'preset': 'read-only'},
        });
        return const RpcOk({'currentValue': 'read-only'});
      };
      await client.applyInitialPermissionPreset('s', 'read-only');
      expect(carrier.calls.single.$1, 'permissionPresets/set');
      expect((await client.setPermissionPreset('s', 'read-only')).commandId, 'manual');
      expect(carrier.calls.last.$2['line'], '/permission read-only');
    });

    test('a carrier without the preset endpoint uses one legacy command', () async {
      carrier.allowed = {'commands/execute'};
      await client.applyInitialPermissionPreset('s', 'read-only');
      expect(carrier.calls.single.$1, 'commands/execute');
    });

    test('a refusal or a different effective preset never retries as a slash command', () async {
      carrier.handlers['permissionPresets/set'] = (_) => const RpcError(DshRemoteException('gateway/forbidden', 'no'));
      await expectLater(client.applyInitialPermissionPreset('s', 'read-only'), throwsA(isA<DshRemoteException>()));
      carrier.handlers['permissionPresets/set'] = (_) => const RpcOk({'currentValue': 'workspace-write'});
      await expectLater(client.applyInitialPermissionPreset('s', 'read-only'), throwsA(isA<DshProtocolException>()));
      expect(carrier.calls.map((c) => c.$1), ['permissionPresets/set', 'permissionPresets/set']);
    });
  });

  test('DshClient.withCarrier runs the same API over a custom carrier', () async {
    final carrier = _MemoryCarrier();
    carrier.handlers['session/list'] = (args) {
      expect(args, {'_request': <String, Object?>{}});
      return const RpcOk({
        'items': [
          {'sessionId': 's1'},
        ],
      });
    };
    final client = await DshClient.connectCarrier(carrier, muxOptions: fastMux);
    addTearDown(client.close);
    expect(client.mux.generation!.clientId, 'memory-1');
    expect((await client.listSessions()).single.sessionId, 's1');
    expect((await client.listSessionsFor(SessionArchiveFilter.active)).single.sessionId, 's1');
    expect((await client.listSessionsFor(SessionArchiveFilter.archived)).single.sessionId, 's1');
    expect(() => client.connection, throwsStateError);
    await expectLater(client.rpc.call('bad endpoint'), throwsArgumentError);
  });

  test('concurrent model pickers share a read until credentials or the connection change', () async {
    final carrier = _MemoryCarrier();
    final replies = <Completer<RpcResult>>[];
    carrier.handlers['models/catalog'] = (_) {
      final reply = Completer<RpcResult>();
      replies.add(reply);
      return reply.future;
    };
    final client = await DshClient.connectCarrier(carrier, muxOptions: fastMux);
    addTearDown(client.close);
    final burst = [for (var i = 0; i < 20; i++) client.listModels()];
    expect(replies, hasLength(1));
    final changed = client.hostEvents.firstWhere((e) => e is CredentialUpdatedEvent);
    carrier.links.single.item(carrier.links.single.eventsId, {
      'type': 'emit',
      'event': 'credentials/reference-updated',
      'args': ['provider'],
    });
    await changed;
    final afterUpdate = client.listModels();
    expect(replies, hasLength(2));
    replies.first.complete(const RpcOk({}));
    await Future.wait(burst);
    final joined = client.listModels();
    expect(replies, hasLength(2));
    client.mux.reconnect();
    await client.mux.ready();
    final fresh = client.listModels();
    expect(replies, hasLength(3));
    replies[1].complete(const RpcOk({}));
    replies[2].complete(const RpcOk({}));
    await Future.wait([afterUpdate, joined, fresh]);
    final next = client.listModels();
    expect(replies, hasLength(4));
    replies.last.complete(const RpcOk({}));
    await next;
  });

  test('a host-side session addition retires the earlier list before listeners refresh', () async {
    final carrier = _MemoryCarrier();
    final earlier = Completer<RpcResult>();
    carrier.handlers['session/list'] = (_) => earlier.future;
    final client = await DshClient.connectCarrier(carrier, muxOptions: fastMux);
    addTearDown(client.close);
    final stale = client.listSessions();
    final added = client.hostEvents.firstWhere((e) => e is SessionAddedEvent);
    carrier.links.single.item(carrier.links.single.eventsId, {
      'type': 'emit',
      'event': 'api-session/added',
      'args': [
        {'sessionId': 'from-web'},
      ],
    });
    await added;
    carrier.handlers['session/list'] = (_) => const RpcOk({
      'items': [
        {'sessionId': 'from-web'},
      ],
    });
    final current = client.listSessions();
    earlier.complete(const RpcOk({'items': []}));
    expect(await stale, isEmpty);
    expect((await current).single.sessionId, 'from-web');
  });

  test('readers share one list during each handshake, never across a ready boundary', () async {
    final carrier = _MemoryCarrier();
    final replies = <Completer<RpcResult>>[];
    carrier.handlers['session/list'] = (_) {
      final reply = Completer<RpcResult>();
      replies.add(reply);
      return reply.future;
    };
    final client = DshClient.withCarrier(carrier, muxOptions: fastMux);
    addTearDown(client.close);
    final groups = <List<Future<List<SessionSummary>>>>[];
    for (var attempt = 0; attempt < 2; attempt++) {
      if (attempt != 0) client.mux.reconnect();
      final ready = client.mux.ready();
      expect(client.mux.generation, isNull);
      groups.add([for (var i = 0; i < 4; i++) client.listSessions()]);
      expect(replies, hasLength(attempt * 2 + 1));
      await ready;
      groups.add([client.listSessions(), client.listSessions()]);
      expect(replies, hasLength(attempt * 2 + 2));
    }
    // The old replies arrive last. Only their original callers see them.
    for (var i = replies.length - 1; i >= 0; i--) {
      replies[i].complete(
        RpcOk({
          'items': [
            {'sessionId': 'session-$i'},
          ],
        }),
      );
      for (final result in await Future.wait(groups[i])) {
        expect(result.single.sessionId, 'session-$i');
      }
    }
  });

  test('shared session reading follows whole-record changes and replaces on reconnect', () async {
    final carrier = _MemoryCarrier();
    late String stream;
    carrier.onOpen = (link, streamId, endpoint, payload) {
      expect(endpoint, 'sessionStatus/follow');
      expect(payload, {'args': {}});
      stream = streamId;
      link.item(stream, {
        'type': 'baseline',
        'items': [
          if (carrier.links.length == 1) {'sessionId': 'a', 'completedTurn': 4, 'readTurn': 3},
        ],
      });
    };
    carrier.handlers['sessionStatus/mark'] = (_) => const RpcOk(null);
    final client = await DshClient.connectCarrier(carrier, muxOptions: fastMux);
    addTearDown(client.close);
    final updates = <Map<String, SessionReadState>>[];
    final sub = client.watchSessionReading().listen(updates.add);
    await _eventually(() => updates.isNotEmpty);
    expect(updates.single['a']!.unread, isTrue);
    final link = carrier.links.single;
    for (final marked in [false, true]) {
      link.item(stream, {
        'type': 'changed',
        'state': {'sessionId': 'a', 'completedTurn': 4, 'readTurn': 4, 'manualUnread': marked},
      });
    }
    await _eventually(() => updates.length == 3);
    expect(updates.map((records) => records['a']!.unread), [true, false, true]);
    await client.acknowledgeSession('a', 3);
    await client.acknowledgeSession('a', 4, clearManual: true);
    expect(carrier.calls.map((call) => call.$2), [
      {
        'sessionId': 'a',
        'action': {'type': 'acknowledge', 'throughTurn': 3},
      },
      {
        'sessionId': 'a',
        'action': {'type': 'read', 'throughTurn': 4},
      },
    ]);
    link.lose();
    await _eventually(() => updates.length == 4);
    expect(updates.last, isEmpty);
    await sub.cancel();
    expect(carrier.links.last.cancelled, hasLength(1));
  });

  test('an older remote without sessionStatus does not open its stream', () async {
    final carrier = _MemoryCarrier()..allowed = {};
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    expect(await client.watchSessionReading().isEmpty, isTrue);
    expect(carrier.links, isEmpty);
  });

  test('link loss reconnects, a new generation reopens streams', () async {
    final carrier = _MemoryCarrier();
    final opened = <String>[];
    carrier.onOpen = (link, streamId, endpoint, payload) {
      opened.add(endpoint);
      link.item(streamId, {
        'type': 'baseline',
        'items': <Object?>[],
        'archivedSessionIds': <Object?>[],
        'pinnedSessionIds': <Object?>[],
      });
    };
    final client = await DshClient.connectCarrier(carrier, muxOptions: fastMux);
    addTearDown(client.close);
    final updates = <WorkspaceUpdate>[];
    final sub = client.watchWorkspaces().listen(updates.add);
    await _eventually(() => updates.length == 1);
    carrier.links.single.lose();
    await _eventually(() => updates.length == 2);
    expect(client.mux.generation!.clientId, 'memory-2');
    expect(opened, ['workspace/follow', 'workspace/follow']);
    await sub.cancel();
    expect(carrier.links.last.cancelled, hasLength(1));
  });

  test('a refused link parks the mux in unauthorized with the carrier reason', () async {
    final carrier = _MemoryCarrier()
      ..refuseWith = const DshCarrierRefusedException('PEER_IDENTITY_MISMATCH', 'key changed');
    final client = DshClient.withCarrier(carrier, muxOptions: fastMux);
    addTearDown(client.close);
    await expectLater(
      client.mux.ready(),
      throwsA(isA<DshCarrierRefusedException>().having((e) => e.code, 'code', 'PEER_IDENTITY_MISMATCH')),
    );
    expect(client.mux.state, DshConnectionState.unauthorized);
    expect(carrier.links, isEmpty);
    carrier.refuseWith = null;
    client.mux.reconnect();
    await client.mux.ready(timeout: const Duration(seconds: 2));
    expect(client.mux.state, DshConnectionState.connected);
  });

  test('an explicit reconnect opens a new link now, not after the backoff', () async {
    final carrier = _MemoryCarrier();
    const slowRetry = MuxOptions(readyTimeout: Duration(seconds: 2), retryCaps: [Duration(seconds: 30)]);
    final client = await DshClient.connectCarrier(carrier, muxOptions: slowRetry);
    addTearDown(client.close);
    client.mux.reconnect();
    await client.mux.ready(timeout: const Duration(seconds: 2));
    expect(carrier.links, hasLength(2));
    expect(carrier.links.first.closed, isTrue);
    expect(client.mux.generation!.clientId, 'memory-2');
  });

  test('uplink and allow-list follow the carrier', () async {
    final carrier = _MemoryCarrier()
      ..uplink = false
      ..allowed = {r'$events', 'userQuestions/attachWait'};
    carrier.onOpen = (link, streamId, endpoint, payload) {};
    final client = await DshClient.connectCarrier(carrier, muxOptions: fastMux);
    addTearDown(client.close);
    expect(client.supportsEndpoint('fileUploads/upload'), isFalse);
    await expectLater(
      client.uploadFile('s', [1]),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'METHOD_NOT_ALLOWED')),
    );
    final stream = client.claimQuestionWait('s', 'c');
    expect(stream.supportsUplink, isFalse);
    expect(() => stream.send(1), throwsUnsupportedError);
    stream.endUplink(); // no-op
    expect(carrier.links.single.uplinked, isEmpty);
    await stream.cancel();

    carrier.uplink = true;
    final duplex = client.mux.open('userQuestions/attachWait', const {});
    duplex.send({'n': 1});
    duplex.endUplink();
    await _eventually(() => carrier.links.single.uplinked.length == 2);
    await duplex.cancel();
  });

  final mcpWatches = <String, ({Object snapshot, Stream<Object?> Function(DshClient) watch})>{
    'mcpManager/watch': (snapshot: <Object?>[], watch: (client) => client.watchMcpServers()),
    'connectors/watchServers': (
      snapshot: <String, Object?>{'available': false},
      watch: (client) => client.watchCustomMcpServers(),
    ),
    'connectorAccounts/watch': (
      snapshot: <String, Object?>{'accounts': <Object?>[]},
      watch: (client) => client.watchConnectorAccounts(),
    ),
  };
  for (final entry in mcpWatches.entries) {
    for (final afterSnapshot in [false, true]) {
      test('${entry.key} cancels while idle ${afterSnapshot ? 'after' : 'before'} its first snapshot', () async {
        final carrier = _MemoryCarrier();
        final opened = Completer<String>(), first = Completer<void>();
        carrier.onOpen = (link, id, endpoint, payload) {
          expect(endpoint, entry.key);
          opened.complete(id);
        };
        final client = await DshClient.connectCarrier(carrier, muxOptions: fastMux);
        addTearDown(client.close);
        var received = 0;
        final subscription = entry.value.watch(client).listen((value) {
          received++;
          if (!first.isCompleted) first.complete();
        });
        final id = await opened.future;
        final link = carrier.links.single;
        if (afterSnapshot) {
          link.item(id, entry.value.snapshot);
          await first.future;
        }
        // Let the generator return from yield and wait for the next item.
        await Future<void>.delayed(Duration.zero);
        final cancellation = subscription.cancel();
        var finished = false;
        unawaited(cancellation.then((_) => finished = true));
        await Future<void>.delayed(Duration.zero);
        final cancelledWhileIdle = link.cancelled.contains(id);
        final finishedWhileIdle = finished;
        // The failing implementation still needs an item to leave its await.
        // Release it before asserting so a regression never strands teardown.
        if (!cancelledWhileIdle) link.item(id, entry.value.snapshot);
        await cancellation.timeout(const Duration(seconds: 2));
        expect(cancelledWhileIdle, isTrue, reason: 'cancellation must not need another Host snapshot');
        expect(finishedWhileIdle, isTrue);
        expect(link.cancelled, [id]);
        expect(received, afterSnapshot ? 1 : 0, reason: 'late items cannot escape cancellation');
      });
    }
  }

  test('MCP one-shot listing closes its initial watch', () async {
    final carrier = _MemoryCarrier();
    String? opened;
    carrier.onOpen = (link, id, endpoint, payload) {
      opened = id;
      link.item(id, <Object?>[]);
    };
    final client = await DshClient.connectCarrier(carrier, muxOptions: fastMux);
    addTearDown(client.close);
    expect(await client.listMcpServers(), isEmpty);
    expect(carrier.links.single.cancelled, [opened]);
  });

  test('MCP pause does not postpone cancellation until another item', () async {
    final carrier = _MemoryCarrier();
    final opened = Completer<String>();
    carrier.onOpen = (link, id, endpoint, payload) => opened.complete(id);
    final client = await DshClient.connectCarrier(carrier, muxOptions: fastMux);
    addTearDown(client.close);
    final subscription = client.watchMcpServers().listen((_) => fail('no snapshot was sent'));
    final id = await opened.future;
    subscription.pause();
    final cancellation = subscription.cancel();
    await Future<void>.delayed(Duration.zero);
    final cancelledWhilePaused = carrier.links.single.cancelled.contains(id);
    if (!cancelledWhilePaused) carrier.links.single.item(id, <Object?>[]);
    await cancellation.timeout(const Duration(seconds: 2));
    expect(cancelledWhilePaused, isTrue);
    expect(carrier.links.single.cancelled, [id]);
  });

  test('MCP missing exports, remote failures and malformed snapshots remain distinct', () async {
    final carrier = _MemoryCarrier();
    var code = 'gateway/invocation-unavailable';
    String? missingEndpoint;
    var malformed = false;
    carrier.onOpen = (link, id, endpoint, payload) {
      if (malformed) {
        link.item(id, 'not a server list');
      } else {
        link.onFrame({
          'type': 'error',
          'streamId': id,
          'error': {
            'code': code,
            'message': 'synthetic failure',
            'details': {'endpoint': missingEndpoint ?? endpoint},
          },
        });
      }
    };
    final client = await DshClient.connectCarrier(carrier, muxOptions: fastMux);
    addTearDown(client.close);
    expect(await client.listMcpServers(), isNull);
    missingEndpoint = 'unrelated/endpoint';
    await expectLater(client.listMcpServers(), throwsA(isA<DshRemoteException>()));
    code = 'gateway/service-unavailable';
    await expectLater(
      client.listMcpServers(),
      throwsA(isA<DshRemoteException>().having((error) => error.code, 'code', code)),
    );
    malformed = true;
    await expectLater(client.listMcpServers(), throwsFormatException);
    expect(carrier.links.single.cancelled, hasLength(1), reason: 'decoder failure cancels the active source');
  });

  test('DshHttpCarrier decodes >= 1 MiB JSON responses directly from UTF-8 bytes in a worker isolate', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final largeText = '中文-payload-${'x' * (1100 * 1024)}';
    server.listen((request) async {
      final bodyText = await utf8.decoder.bind(request).join();
      final body = jsonDecode(bodyText) as Map<String, dynamic>;
      final responseBytes = utf8.encode(
        jsonEncode({
          'type': 'server-response',
          'rpcId': body['rpcId'],
          'result': {
            'ok': true,
            'value': {'blob': largeText},
          },
        }),
      );
      expect(responseBytes.length, greaterThan(1024 * 1024));
      request.response.headers.contentType = ContentType.json;
      request.response.add(responseBytes);
      await request.response.close();
    });
    final connection = DshConnection(Uri.parse('http://127.0.0.1:${server.port}'));
    final carrier = DshHttpCarrier(connection);
    addTearDown(carrier.close);
    final result = await carrier.call('session/page', const {});
    expect(result, isA<RpcOk>());
    expect(((result as RpcOk).value! as Map)['blob'], largeText);
  });
}

Future<void> _eventually(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

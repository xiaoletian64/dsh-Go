import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

// Only the transport is controlled. Logical end and loss pass through the real
// mux before reaching watchWorkspace, as they do when a Host service unloads.
class _Carrier extends DshCarrier {
  final links = <_Link>[];
  var closed = false;
  @override
  String? hostVersion;
  FutureOr<RpcResult> Function(String endpoint, Map<String, Object?> args)? respond;

  @override
  String get kind => 'memory';
  @override
  DshTracer? get tracer => null;
  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async =>
      respond?.call(endpoint, args) ?? (throw StateError('unexpected RPC: $endpoint'));
  @override
  Future<DshMuxLink> openLink(MuxOptions options) async {
    final link = _Link();
    links.add(link);
    return link;
  }

  @override
  Future<void> close() async => closed = true;
}

class _Link implements DshMuxLink {
  late DshMuxFrameHandler frame;
  late DshMuxLossHandler lost;
  final opened = <(String, String)>[];
  final payload = <String, Map<String, Object?>>{};
  final cancelled = <String>[];
  var closed = false;

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    frame = onFrame;
    lost = onLost;
  }

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    opened.add((streamId, endpoint));
    this.payload[streamId] = payload;
  }
  String idOf(String endpoint) => opened.lastWhere((entry) => entry.$2 == endpoint).$1;
  void ready() => item(idOf(r'$events'), {
    'type': 'ready',
    'clientId': 'memory-client',
    'host': {'home': '/memory'},
  });
  void item(String id, Object? value) => frame({'type': 'item', 'streamId': id, 'value': value});
  void end(String id) => frame({'type': 'end', 'streamId': id});
  void refuse(String id) => frame({
    'type': 'error',
    'streamId': id,
    'error': {'code': 'workspace-file/watch-unsupported', 'message': 'watch unavailable'},
  });
  void lose() => lost(const DshCarrierLostException('memory link lost'), null);
  @override
  void cancel(String streamId) => cancelled.add(streamId);
  @override
  void sendItem(String streamId, Object? value) => throw StateError('unexpected uplink');
  @override
  void endUplink(String streamId) => throw StateError('unexpected half-close');
  @override
  Future<void> close(int code, String reason) async => closed = true;
}

Future<void> _drain() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

Future<_Link> _connect(DshClient client, _Carrier carrier) async {
  final ready = client.mux.ready();
  await _drain();
  final link = carrier.links.single;
  link.ready();
  await ready;
  await _drain();
  return link;
}

void main() {
  const remote = RpcOk({
    'values': {
      'workingDirectory': '/local-placeholder',
      'workingDirectoryHost': {'id': 'build', 'cwd': '/project'},
    },
  });

  test('0.3 still sends workspace-relative paths and the binary options envelope', () async {
    final carrier = _Carrier()..hostVersion = '0.3.0-rc.2';
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    carrier.respond = (endpoint, args) {
      expect(args['workspaceFileScopeId'], 's');
      expect(args.containsKey('location'), isFalse);
      if (endpoint == 'workspaceFiles/list') {
        expect(args['path'], '.');
        return const RpcOk({'entries': []});
      }
      expect(endpoint, 'workspaceFiles/readBytes');
      expect(args['path'], 'a');
      expect(args['options'], {'range': {'offset': 2, 'length': 3}});
      return const RpcOk({'data': [1, 2, 3], 'eof': true});
    };
    expect((await client.listWorkspace('s', '')).entries, isEmpty);
    expect((await client.readWorkspaceWindow('s', 'a', offset: 2, length: 3)).data, [1, 2, 3]);
  });

  test('unknown release negotiates a Windows location and refreshes the next directory', () async {
    final carrier = _Carrier();
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    var attempts = 0;
    var projections = 0;
    carrier.respond = (endpoint, args) {
      if (endpoint == 'session/projections') {
        expect(args['request'], {'sessionId': 's'});
        return RpcOk({'values': {'workingDirectory': ++projections == 1 ? r'C:\repo' : r'D:\moved'}});
      }
      expect(args['workspaceFileScopeId'], 's');
      if (attempts++ == 0) {
        expect(args['path'], '.');
        return RpcError(DshRemoteException(
          'gateway/arguments-invalid',
          'args fields do not match the descriptor: missing "location"; unexpected "path"',
          {'endpoint': endpoint},
        ));
      }
      expect(args.containsKey('path'), isFalse);
      if (endpoint == 'workspaceFiles/list') {
        expect(args['location'], {'path': r'C:\repo'});
        return const RpcOk({'entries': [{'name': 'src', 'type': 'directory'}]});
      }
      expect(endpoint, 'workspaceFiles/read');
      expect(args['location'], {'path': r'D:\moved\src\main.dart'});
      expect(args['range'], {'offset': 4, 'limit': 16});
      return const RpcOk({'text': 'hello', 'eof': true});
    };
    expect((await client.listWorkspace('s', '')).entries.single.name, 'src');
    expect((await client.readWorkspaceText('s', 'src/main.dart', offset: 4, limit: 16)).text, 'hello');
    expect(attempts, 3);
    expect(projections, 2);
  });

  test('0.4 pins the execution host between stat and byte windows', () async {
    final carrier = _Carrier()..hostVersion = '0.4.0-rc.1';
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    final calls = <String>[];
    carrier.respond = (endpoint, args) {
      calls.add(endpoint);
      if (endpoint == 'session/projections') return remote;
      expect(args['workspaceFileScopeId'], 's');
      expect(args.containsKey('path'), isFalse);
      expect(args['location'], {'path': '/project/a', 'hostId': 'build'});
      if (endpoint == 'workspaceFiles/stat') return const RpcOk({'bytes': 2});
      final options = args['options'] as Map<String, Object?>;
      final offset = (options['range'] as Map<String, Object?>)['offset'];
      return RpcOk({'data': [offset], 'eof': offset == 1});
    };
    expect(await client.readFileBytes('s', 'a'), [0, 1]);
    expect(calls, [
      'session/projections',
      'workspaceFiles/stat',
      'workspaceFiles/readBytes',
      'workspaceFiles/readBytes',
    ]);
    expect((await client.readWorkspaceWindow('s', '/project/a', length: 1)).data, [0]);
  });

  test('0.4 reads all bytes of an absolute Windows APK delivery with the same authorized location', () async {
    const path = r'C:\work dir\build\应用-arm64.apk';
    final carrier = _Carrier()..hostVersion = '0.4.0-rc.1';
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    final offsets = <int>[];
    carrier.respond = (endpoint, args) {
      if (endpoint == 'session/projections') {
        return const RpcOk({
          'values': {'workingDirectory': r'C:\work dir'},
        });
      }
      expect(args['location'], {'path': path});
      expect(args.containsKey('path'), isFalse);
      expect(args['workspaceFileScopeId'], 's');
      if (endpoint == 'workspaceFiles/stat') {
        return const RpcOk({'absolutePath': path, 'version': 'v1', 'bytes': 4});
      }
      expect(endpoint, 'workspaceFiles/readBytes');
      final range = (args['options'] as Map)['range'] as Map;
      final offset = range['offset'] as int;
      offsets.add(offset);
      return RpcOk({
        'data': [offset, offset + 1],
        'version': 'v1',
        'eof': offset == 2,
      });
    };
    expect(await client.readFileBytes('s', path), [0, 1, 2, 3]);
    expect(offsets, [0, 2]);
  });

  test('permission errors and unresolvable remote scopes never fall back to another path', () async {
    final carrier = _Carrier();
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    final calls = <String>[];
    carrier.respond = (endpoint, args) {
      calls.add(endpoint);
      if (endpoint == 'session/projections') {
        return const RpcOk({
          'values': {'workingDirectory': '/local-placeholder', 'workingDirectoryHost': {}},
        });
      }
      return const RpcError(DshRemoteException('workspace-file/host-not-authorized', 'denied'));
    };
    await expectLater(client.listWorkspace('s', ''), throwsA(isA<DshRemoteException>()));
    carrier.hostVersion = '0.4.0';
    await expectLater(client.statFile('s', 'a'), throwsA(isA<DshRemoteException>()));
    expect(calls, ['workspaceFiles/list', 'session/projections']);
  });

  test('a watch can negotiate location before the first list request', () async {
    final carrier = _Carrier()..respond = (_, _) => remote;
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    final link = await _connect(client, carrier);
    final events = <DshWorkspaceWatchFrame>[];
    final errors = <Object>[];
    final watch = client.watchWorkspace('s', '').listen(events.add, onError: errors.add);
    addTearDown(watch.cancel);
    const endpoint = 'workspaceFiles/changes';
    final first = link.idOf(endpoint);
    link.frame({
      'type': 'error',
      'streamId': first,
      'error': {
        'code': 'gateway/arguments-invalid',
        'message': 'args fields do not match the descriptor: missing "location"; unexpected "path"',
        'details': {'endpoint': endpoint},
      },
    });
    await _drain();
    final current = link.idOf(endpoint);
    expect(current, isNot(first));
    expect(link.payload[current]?['args'], {
      'workspaceFileScopeId': 's',
      'location': {'path': '/project', 'hostId': 'build'},
    });
    link.item(current, {'kind': 'ready'});
    await _drain();
    expect(events, [isA<DshWorkspaceWatchReady>()]);
    expect(errors, isEmpty);
  });

  test('ending a watch during location lookup cannot open a late stream', () async {
    final pending = Completer<RpcResult>();
    final carrier = _Carrier()
      ..hostVersion = '0.4.0'
      ..respond = (_, _) => pending.future;
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    final link = await _connect(client, carrier);
    final watch = client.watchWorkspace('s', 'a').listen((_) {});
    await watch.cancel();
    pending.complete(remote);
    await _drain();
    expect(link.opened.where((e) => e.$2 == 'workspaceFiles/changes'), isEmpty);
  });

  test('a stale location reply after reconnect cannot replace the current watch', () async {
    final pending = Completer<RpcResult>();
    var projections = 0;
    final carrier = _Carrier()
      ..hostVersion = '0.4.0'
      ..respond = (_, _) => ++projections == 1 ? pending.future : remote;
    final client = DshClient.withCarrier(carrier, muxOptions: const MuxOptions(retryCaps: [Duration.zero]));
    addTearDown(client.close);
    final link = await _connect(client, carrier);
    final errors = <Object>[];
    final watch = client.watchWorkspace('s', 'a').listen((_) {}, onError: errors.add);
    addTearDown(watch.cancel);
    await _drain();
    expect(projections, 1);
    link.lose();
    await _drain();
    final successor = carrier.links.last;
    successor.ready();
    await _drain();
    expect(projections, 2);
    pending.complete(const RpcOk({'values': {'workingDirectory': '/old'}}));
    await _drain();
    final opened = successor.opened.where((e) => e.$2 == 'workspaceFiles/changes');
    final args = successor.payload[opened.single.$1]?['args'];
    expect(args, {
      'workspaceFileScopeId': 's',
      'location': {'path': '/project/a', 'hostId': 'build'},
    });
    expect(errors, isEmpty);
  });

  test('normal workspace end completes its owner without closing the shared mux', () async {
    final carrier = _Carrier();
    final client = DshClient.withCarrier(carrier);
    final frames = <DshWorkspaceWatchFrame>[];
    final errors = <Object>[];
    var done = 0;
    StreamSubscription<DshWorkspaceWatchFrame>? watch;
    StreamSubscription<DshWorkspaceWatchFrame>? next;
    try {
      final link = await _connect(client, carrier);
      watch = client.watchWorkspace('session-1', '').listen(frames.add, onError: errors.add, onDone: () => done++);
      final id = link.idOf('workspaceFiles/changes');
      link.item(id, {'kind': 'ready'});
      link.end(id);
      await _drain();
      print('normal end: frames=${frames.length}, errors=${errors.length}, done=$done');
      expect(frames, [isA<DshWorkspaceWatchReady>()]);
      expect(errors, isEmpty);
      expect(done, 1, reason: 'the App owner needs done to start its existing polling fallback');
      expect(client.mux.state, DshConnectionState.connected);
      expect(link.closed, isFalse);
      expect(carrier.closed, isFalse);

      final nextFrames = <DshWorkspaceWatchFrame>[];
      next = client.watchWorkspace('session-1', 'next').listen(nextFrames.add, onError: errors.add);
      final nextId = link.idOf('workspaceFiles/changes');
      expect(nextId, isNot(id));
      link.item(nextId, {'kind': 'ready'});
      await _drain();
      expect(nextFrames, [isA<DshWorkspaceWatchReady>()]);
      expect(errors, isEmpty);
      expect(link.cancelled, isEmpty);
    } finally {
      await next?.cancel();
      await watch?.cancel();
      await client.close();
      await _drain();
    }
  });

  test('loss reopens on the next generation and closed keeps its existing error path', () async {
    final carrier = _Carrier();
    final client = DshClient.withCarrier(carrier, muxOptions: const MuxOptions(retryCaps: [Duration.zero]));
    final frames = <DshWorkspaceWatchFrame>[];
    final errors = <Object>[];
    var done = 0;
    StreamSubscription<DshWorkspaceWatchFrame>? watch;
    try {
      final link = await _connect(client, carrier);
      watch = client.watchWorkspace('session-1', '.').listen(frames.add, onError: errors.add, onDone: () => done++);
      link.item(link.idOf('workspaceFiles/changes'), {'kind': 'ready'});
      await _drain();
      link.lose();
      await _drain();
      expect(done, 0);
      expect(errors, isEmpty);
      expect(carrier.links, hasLength(2));
      final successor = carrier.links.last;
      successor.ready();
      await _drain();
      successor.item(successor.idOf('workspaceFiles/changes'), {'kind': 'ready'});
      await _drain();
      expect(frames, [isA<DshWorkspaceWatchReady>(), isA<DshWorkspaceWatchReady>()]);
      expect(done, 0);
      expect(errors, isEmpty);
      await client.close();
      await _drain();
      print('loss/closed: frames=${frames.length}, errors=${errors.length}, done=$done, links=${carrier.links.length}');
      expect(done, 0, reason: 'DshClosedException must not be treated as a normal logical end');
      expect(errors, isEmpty);
    } finally {
      await watch?.cancel();
      await client.close();
      await _drain();
    }
  });

  test('Host refusal still forwards its error and completes the workspace watch', () async {
    final carrier = _Carrier();
    final client = DshClient.withCarrier(carrier);
    final errors = <Object>[];
    var done = 0;
    StreamSubscription<DshWorkspaceWatchFrame>? watch;
    try {
      final link = await _connect(client, carrier);
      watch = client.watchWorkspace('session-1', '.').listen((_) {}, onError: errors.add, onDone: () => done++);
      link.refuse(link.idOf('workspaceFiles/changes'));
      await _drain();
      print('Host refusal: errors=${errors.length}, done=$done');
      expect(
        errors.single,
        isA<DshRemoteException>().having((e) => e.code, 'code', 'workspace-file/watch-unsupported'),
      );
      expect(done, 1);
      expect(client.mux.state, DshConnectionState.connected);
    } finally {
      await watch?.cancel();
      await client.close();
      await _drain();
    }
  });
}

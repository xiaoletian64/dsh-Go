import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:test/test.dart';

import 'support/fake_remote.dart';

void main() {
  late FakeRemoteServer server;
  late FakeRemoteHost host;
  late RemoteAccount account;
  setUp(() async {
    server = await FakeRemoteServer.start();
    host = await FakeRemoteHost.start(server);
    account = RemoteAccount(secrets: MemorySecretStore(), serverUrl: server.url);
    await account.loginWithPassword(FakeRemoteServer.account, FakeRemoteServer.password);
  });
  tearDown(() async {
    expect(server.protocolErrors, isEmpty);
    await account.close();
    await host.close();
    await server.close();
  });
  Future<DshClient> connect() async => account.connectHost((await account.listHosts()).single);

  test('only a multi-chunk snapshot reports validated bytes on its own follow epoch', () async {
    host.capabilities.add('harness.remote.stream.transfer.v1');
    host.onOpen = (s) {
      final id = ((s.args['request'] as Map)['address'] as Map)['sessionId'] as String;
      s.pushTransferred({...followSnapshot(id), if (id == 'long') 'padding': 'x' * (1024 * 1024)});
    };
    final client = await connect();
    Future<List<MuxTransferProgress>> read(String id) async {
      final updates = <SessionSyncEvent>[];
      final event = await client.watch(id, options: const WatchOptions(includeSyncEvents: true)).firstWhere((event) {
        if (event is SessionSyncEvent && event.transfer != null) updates.add(event);
        return event is SessionSnapshotEvent;
      });
      final snapshot = event as SessionSnapshotEvent;
      expect(snapshot.sessionId, id);
      expect(updates.every((update) => identical(update.epoch, snapshot.followEpoch)), isTrue);
      return [for (final update in updates) update.transfer!];
    }

    final results = await Future.wait([read('long'), read('short')]);
    expect(results.last, isEmpty);
    final updates = results.first;
    expect(updates.map((p) => p.receivedChunks), [0, 1, 2, 3]);
    final size = updates.last.totalBytes;
    expect(size, greaterThan(1024 * 1024));
    expect(updates.map((p) => p.receivedBytes), [0, remoteTransferChunkBytes, 2 * remoteTransferChunkBytes, size]);
    expect(updates.every((p) => p.totalBytes == size && p.totalChunks == 3), isTrue);
  });

  test('old Host receives no new open field and keeps inline frames', () async {
    host.onOpen = (s) {
      s.push('inline');
      s.complete();
    };
    final client = await connect();
    expect(await client.mux.open('session/follow', const {}).items.toList(), ['inline']);
    expect(host.openedStreamParams.every((p) => !p.containsKey('transferFrames')), isTrue);
  });

  test('a complete history snapshot reaches the watch before transfer cleanup is acknowledged', () async {
    host.capabilities.add('harness.remote.stream.transfer.v1');
    host.onOpen = (s) => s.pushTransferred({...followSnapshot('long'), 'padding': 'x' * (1024 * 1024)});
    final closing = Completer<void>();
    final acknowledge = Completer<void>();
    host.beforeTransferCloseResponse = () {
      closing.complete();
      return acknowledge.future;
    };
    final client = await connect();
    final snapshot = Completer<SessionSnapshotEvent>();
    final sub = client.watch('long').listen((event) {
      if (event is SessionSnapshotEvent) snapshot.complete(event);
    });
    try {
      await closing.future.timeout(const Duration(seconds: 5));
      expect(host.connections.values.every((c) => c.transfers.isEmpty), isTrue);
      final event = await snapshot.future.timeout(const Duration(seconds: 2));
      expect(event.sessionId, 'long');
    } finally {
      acknowledge.complete();
      await sub.cancel();
    }
    expect(host.rpcMethods.where((method) => method == 'harness.remote.transfer.close'), hasLength(1));
  });

  test('new Host chunked frame precedes the following inline frame and close', () async {
    host.capabilities.add('harness.remote.stream.transfer.v1');
    final large = 'x' * (5 * 1024 * 1024);
    host.onOpen = (s) {
      s.pushTransferred(large);
      s.push('after');
      s.complete();
    };
    final client = await connect();
    expect(await client.mux.open('session/follow', const {}).items.toList(), [large, 'after']);
    expect(host.openedStreamParams.every((p) => p['transferFrames'] == true), isTrue);
    expect(host.rpcMethods, contains('harness.remote.transfer.close'));
    expect(host.connections.values.every((c) => c.transfers.isEmpty), isTrue);
  });

  test('invalid transferred frame is refused and its Host allocation is released', () async {
    host.capabilities.add('harness.remote.stream.transfer.v1');
    host.onOpen = (s) => s.pushTransferred('bad', changeFrame: (frame) => {...frame, 'streamId': 'another-stream'});
    final client = await connect();
    await expectLater(
      client.mux.open('session/follow', const {}).items.drain<void>(),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'INVALID_MESSAGE')),
    );
    expect(host.connections.values.every((c) => c.transfers.isEmpty), isTrue);
  });

  test('oversized descriptor is refused before downloading any bytes', () async {
    host.capabilities.add('harness.remote.stream.transfer.v1');
    host.onOpen = (s) => s.pushTransferred('bad', changeDescriptor: (d) => {...d, 'totalBytes': 288 * 1024 * 1024 + 1});
    final client = await connect();
    await expectLater(
      client.mux.open('session/follow', const {}).items.drain<void>(),
      throwsA(isA<DshRemoteException>()),
    );
    expect(host.rpcMethods, isNot(contains('harness.remote.transfer.read')));
    expect(host.connections.values.every((c) => c.transfers.isEmpty), isTrue);
  });

  test('a malformed chunk releases the transfer without exposing a partial item', () async {
    host.capabilities.add('harness.remote.stream.transfer.v1');
    host.onOpen = (s) => s.pushTransferred('bad');
    host.transferRead = (chunk) async => {...chunk, 'data': '!'};
    final client = await connect();
    await expectLater(
      client.mux.open('session/follow', const {}).items.drain<void>(),
      throwsA(isA<DshRemoteException>()),
    );
    expect(host.connections.values.every((c) => c.transfers.isEmpty), isTrue);
  });

  for (final viaWatch in [false, true]) {
    test('cancelling during a chunk stops further reads and releases allocation (watch=$viaWatch)', () async {
      host.capabilities.add('harness.remote.stream.transfer.v1');
      host.onOpen = (s) => s.pushTransferred({...followSnapshot('long'), 'padding': 'x' * (1024 * 1024)});
      final reading = Completer<void>();
      final release = Completer<void>();
      var reads = 0;
      host.transferRead = (chunk) async {
        reads++;
        if (!reading.isCompleted) reading.complete();
        await release.future;
        return chunk;
      };
      final client = await connect();
      final events = viaWatch ? client.watch('long') : client.mux.open('session/follow', const {}).items;
      final values = <Object?>[];
      final sub = events.listen(values.add);
      try {
        await reading.future.timeout(const Duration(seconds: 3));
        await sub.cancel().timeout(const Duration(seconds: 3));
      } finally {
        release.complete();
      }
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (host.connections.values.any(
        (c) => c.transfers.isNotEmpty || c.streams.values.any((s) => s.endpoint == 'session/follow'),
      )) {
        if (DateTime.now().isAfter(deadline)) fail('transfer or follow was not released');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(reads, 1);
      expect(values, isEmpty);
    });
  }

  test('unnegotiated transfer is never interpreted as a null inline value', () async {
    host.onOpen = (s) => s.pushTransferred('bad');
    final client = await connect();
    await expectLater(
      client.mux.open('session/follow', const {}).items.drain<void>(),
      throwsA(isA<DshRemoteException>()),
    );
    expect(host.rpcMethods, isNot(contains('harness.remote.transfer.read')));
  });
}

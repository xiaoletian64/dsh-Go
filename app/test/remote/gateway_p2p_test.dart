// Seamless `relay → p2p` handover through GatewayRoad + ComputerLink, plus platform
// WebRTC provider gating (HarmonyOS stays relay-only; Android/iOS/desktop enable P2P).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/remote/computer/computer_link.dart';
import 'package:dsh_app/remote/computer/computer_road.dart';
import 'package:dsh_app/remote/link_status.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/computers_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_remote/dsh_remote.dart' hide MemorySecretStore, SecretStore;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Lightweight in-memory gateway host that tunnels `agents` streams to a local [HttpServer]
/// while counting how many streams arrived over this specific transport path.
class _TunnelHostPeer {
  _TunnelHostPeer._(this._httpPort, this.keys, this.knownDevices, this.caps);

  final int _httpPort;
  final X25519KeyPair keys;
  final Set<String> knownDevices;
  final List<String> caps;
  final Map<int, Socket> _sockets = {};
  NoiseIkSession? _noise;
  GatewayByteChannel? _channel;
  int openedStreams = 0;

  static _TunnelHostPeer create({
    required int httpPort,
    required X25519KeyPair keys,
    required String deviceKey,
    List<String> caps = const ['p2p'],
  }) => _TunnelHostPeer._(httpPort, keys, {deviceKey}, caps);

  Future<GatewaySession> connectClient(
    GatewayIdentity identity, {
    GatewayPath? tagPath,
  }) async {
    final toHost = StreamController<List<int>>();
    final toClient = StreamController<List<int>>();
    final clientChan = _MemChannel(toClient.stream, toHost);
    final hostChan = _MemChannel(toHost.stream, toClient);
    _attach(hostChan);
    final session = await GatewaySession.connect(
      clientChan,
      identity: identity,
      hostKey: keys.publicKeyBase64Url,
      name: 'Phone',
      platform: 'android',
      caps: const ['p2p'],
    );
    if (tagPath != null) attachGatewaySessionMetadata(session, initialPath: tagPath);
    return session;
  }

  void _attach(GatewayByteChannel channel) {
    _closeAllSockets();
    _noise = null;
    _channel = channel;
    final reader = GatewayFrameReader();
    // The gateway can send data right after open, before Socket.connect
    // completes. Preserve frame order instead of losing the first HTTP bytes.
    channel.input
        .asyncMap<void>((chunk) async {
          if (!identical(_channel, channel)) return;
          for (final message in reader.add(chunk)) {
            if (_noise == null) {
              _handshake(message);
            } else {
              await _transport(message);
            }
          }
        })
        .listen(
          null,
          onDone: () {
            if (identical(_channel, channel)) _closeAllSockets();
          },
          onError: (_) {
            if (identical(_channel, channel)) _closeAllSockets();
          },
        );
  }

  void _handshake(Uint8List message) {
    final prologue = utf8.encode('dsh-go-gateway/1');
    final opened = NoiseIkSession.openFirstMessage(recipient: keys, prologue: prologue, message: message);
    final noise = NoiseIkSession(
      role: NoiseRole.responder,
      localPrivateKey: keys.privateKeyBase64Url,
      localPublicKey: keys.publicKeyBase64Url,
      remotePublicKey: base64Url.encode(opened.senderPublicKey).replaceAll('=', ''),
      prologue: prologue,
    );
    noise.readHandshake(message);
    final reply = {
      'v': 1,
      'name': 'Desk',
      'id': 'desk-1',
      'platform': 'windows',
      'version': '2.1.0',
      'token': 'host-token',
      if (caps.isNotEmpty) 'caps': caps,
    };
    _channel!.write(gatewayFrame(noise.writeHandshake(utf8.encode(jsonEncode(reply)))));
    _noise = noise;
  }

  Future<void> _transport(Uint8List message) async {
    final plain = _noise!.decrypt(message);
    final type = plain[0];
    final id = ByteData.sublistView(plain).getUint32(1);
    final content = Uint8List.sublistView(plain, 5);
    switch (type) {
      case 5: // ping -> pong
        _send(6, 0);
      case 0: // open
        openedStreams++;
        await _openSocket(id);
      case 1: // data
        _sockets[id]?.add(content);
      case 2: // end
        unawaited(_sockets[id]?.close());
      case 3: // reset
        _sockets.remove(id)?.destroy();
    }
  }

  Future<void> _openSocket(int id) async {
    try {
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, _httpPort);
      _sockets[id] = socket;
      socket.listen(
        (data) => _send(1, id, data),
        onDone: () {
          _sockets.remove(id);
          _send(2, id);
        },
        onError: (_) {
          _sockets.remove(id);
          _send(3, id);
        },
      );
    } on Object {
      _send(3, id);
    }
  }

  void _send(int type, int stream, [List<int> content = const []]) {
    final noise = _noise;
    final channel = _channel;
    if (noise == null || channel == null) return;
    final plain = Uint8List(5 + content.length);
    plain[0] = type;
    ByteData.sublistView(plain).setUint32(1, stream);
    plain.setRange(5, plain.length, content);
    channel.write(gatewayFrame(noise.encrypt(plain)));
  }

  void closeFromHost() {
    _closeAllSockets();
    _channel?.destroy();
  }

  void _closeAllSockets() {
    final sockets = _sockets.values.toList();
    _sockets.clear();
    for (final socket in sockets) {
      socket.destroy();
    }
  }
}

class _MemChannel implements GatewayByteChannel {
  _MemChannel(this.input, this._out);

  @override
  final Stream<List<int>> input;
  final StreamController<List<int>> _out;

  @override
  void write(List<int> bytes) {
    if (!_out.isClosed) _out.add(Uint8List.fromList(bytes));
  }

  @override
  Future<void> close() => _out.close();

  @override
  void destroy() => unawaited(_out.close());
}

Future<HttpServer> _startAgentHttpHost({bool Function(HttpRequest)? hold}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    await request.drain<void>();
    final path = request.uri.path;
    if (hold?.call(request) == true) return;
    final body = switch (path) {
      '/dsh-go/v1/agent-host' => {'v': 1, 'version': '0.1.0', 'build': 'p2p-test'},
      '/dsh-go/v1/dsh' => {'v': 1, 'installed': false},
      _ => {'error': 'not_found'},
    };
    request.response
      ..statusCode = path.startsWith('/dsh-go/v1/') ? 200 : 404
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await request.response.close();
  });
  return server;
}

void main() {
  group('GatewayRoad + ComputerLink seamless relay -> p2p handover', () {
    late HttpServer httpHost;
    late GatewayIdentity identity;
    late X25519KeyPair hostKeys;

    setUp(() async {
      httpHost = await _startAgentHttpHost();
      identity = GatewayIdentity.generate();
      hostKeys = X25519KeyPair.generate();
    });

    tearDown(() async {
      await httpHost.close(force: true);
    });

    test('resume finds LAN after a relay-only connection and tolerates the host retiring relay first', () async {
      final relay = _TunnelHostPeer.create(
        httpPort: httpHost.port,
        keys: hostKeys,
        deviceKey: identity.publicKey,
        caps: const [],
      );
      final lan = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);
      final found = Completer<void>();
      final ready = Completer<void>();
      final started = Completer<void>();
      var checks = 0;
      final road = GatewayRoad(
        () => relay.connectClient(identity, tagPath: GatewayPath.relay),
        upgradeToLan: (old) async {
          checks++;
          if (!started.isCompleted) started.complete();
          await ready.future;
          final next = await lan.connectClient(identity, tagPath: GatewayPath.lan);
          relay.closeFromHost();
          await old.done.catchError((Object _) {});
          return next;
        },
        onPath: (path) {
          if (path == GatewayPath.lan) found.complete();
        },
      );
      final link = ComputerLink(road: road, name: 'Desk');
      addTearDown(link.close);
      final phases = <HostLinkPhase>[];
      link.statuses.listen((s) => phases.add(s.phase));
      await link.open();
      final agents = link.agents!;
      expect(link.status.path, RelayPath.relay);
      expect(checks, 0);
      link.kick();
      await started.future.timeout(const Duration(seconds: 3));
      await road.recheckLan();
      await agents.agentHostPing();
      expect(checks, 1);
      ready.complete();
      await found.future.timeout(const Duration(seconds: 3));
      expect(link.status.path, RelayPath.lan);
      await agents.agentHostPing();
      expect(lan.openedStreams, greaterThan(0));
      expect(phases, isNot(contains(HostLinkPhase.reconnecting)));
      await road.recheckLan();
      expect(checks, 1);
    });

    test('a network change during a P2P attempt waits, then keeps relay if LAN is still absent', () async {
      final relay = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);
      final p2p = Completer<GatewaySession?>();
      var checks = 0;
      final road = GatewayRoad(
        () => relay.connectClient(identity, tagPath: GatewayPath.relay),
        upgradeToP2p: (_) => p2p.future,
        upgradeToLan: (_) async {
          checks++;
          throw const GatewayException('unreachable');
        },
      );
      final link = ComputerLink(road: road, name: 'Desk');
      addTearDown(link.close);
      await link.open();
      final pending = road.recheckLan();
      expect(checks, 0);
      p2p.complete(null);
      await pending;
      expect(checks, 1);
      expect(link.status.path, RelayPath.relay);
      await link.agents!.agentHostPing();
    });

    test('promotes relay to p2p without dropping ComputerLink status and routes subsequent traffic via p2p', () async {
      final relayPeer = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);
      final p2pPeer = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);

      late GatewaySession relaySession;
      late GatewaySession p2pSession;
      final allowUpgrade = Completer<void>();
      final upgradeDone = Completer<void>();
      final paths = <GatewayPath>[];

      final road = GatewayRoad(
        () async => relaySession = await relayPeer.connectClient(identity, tagPath: GatewayPath.relay),
        onPath: (path) {
          paths.add(path);
          if (path == GatewayPath.p2p && !upgradeDone.isCompleted) upgradeDone.complete();
        },
        upgradeToP2p: (activeRelay) async {
          await allowUpgrade.future;
          p2pSession = await p2pPeer.connectClient(identity, tagPath: GatewayPath.p2p);
          return p2pSession;
        },
      );

      final link = ComputerLink(
        road: road,
        name: 'Desk',
        probeEvery: const Duration(seconds: 30),
      );
      addTearDown(link.close);

      final phases = <HostLinkPhase>[];
      link.statuses.listen((s) => phases.add(s.phase));

      await link.open();
      expect(link.status.phase, HostLinkPhase.connected);
      expect(paths, [GatewayPath.relay]);
      expect(link.status.path, RelayPath.relay);
      expect(relayPeer.openedStreams, greaterThan(0));
      expect(p2pPeer.openedStreams, 0);

      final relayStreamsBeforeHandover = relayPeer.openedStreams;

      // Trigger background relay -> p2p handover while link is connected.
      allowUpgrade.complete();
      await upgradeDone.future.timeout(const Duration(seconds: 5));

      expect(paths, [GatewayPath.relay, GatewayPath.p2p]);
      expect(road.currentPath, GatewayPath.p2p);
      expect(relaySession.closed, isTrue);
      expect(p2pSession.closed, isFalse);
      expect(link.status.path, isNull, reason: 'a DataChannel does not prove a direct ICE path');

      // ComputerLink never flickered into reconnecting or failed!
      expect(link.status.phase, HostLinkPhase.connected);
      expect(phases.where((p) => p == HostLinkPhase.reconnecting || p == HostLinkPhase.failed), isEmpty);

      // Subsequent HTTP call over the SAME LocalForwarder port routes through p2pSession!
      await link.agents!.agentHostPing();
      expect(p2pPeer.openedStreams, greaterThan(0));
      expect(relayPeer.openedStreams, relayStreamsBeforeHandover);
    });

    for (final early in [false, true]) {
      test('an in-flight resume ping on the old relay cannot tear down P2P (early close: $early)', () async {
        final probe = Completer<void>();
        var hold = false;
        final slow = await _startAgentHttpHost(
          hold: (request) {
            if (!hold || request.uri.path != '/dsh-go/v1/agent-host') return false;
            probe.complete();
            return true;
          },
        );
        addTearDown(() => slow.close(force: true));
        final relay = _TunnelHostPeer.create(httpPort: slow.port, keys: hostKeys, deviceKey: identity.publicKey);
        final p2p = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);
        final promoted = Completer<void>();
        final road = GatewayRoad(
          () => relay.connectClient(identity, tagPath: GatewayPath.relay),
          upgradeToP2p: (_) async {
            await probe.future;
            final next = await p2p.connectClient(identity, tagPath: GatewayPath.p2p);
            if (early) {
              relay.closeFromHost();
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            return next;
          },
          onPath: (path) {
            if (path == GatewayPath.p2p) promoted.complete();
          },
        );
        final link = ComputerLink(road: road, name: 'Desk');
        addTearDown(link.close);
        final phases = <HostLinkPhase>[];
        link.statuses.listen((status) => phases.add(status.phase));
        await link.open();
        hold = true;
        link.kick();
        await promoted.future.timeout(const Duration(seconds: 5));
        expect(phases, isNot(contains(HostLinkPhase.reconnecting)));
        await link.agents!.agentHostPing();
        expect(phases, isNot(contains(HostLinkPhase.reconnecting)));
        expect(link.status.phase, HostLinkPhase.connected);
        expect(p2p.openedStreams, 1);
      });
    }

    test('a real failure of the current resume probe still requests reconnection', () async {
      final peer = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);
      final road = GatewayRoad(() => peer.connectClient(identity, tagPath: GatewayPath.relay));
      final link = ComputerLink(road: road, name: 'Desk');
      addTearDown(link.close);
      await link.open();
      final lost = link.statuses.firstWhere((status) => status.phase == HostLinkPhase.reconnecting);
      await httpHost.close(force: true);
      link.kick();
      expect((await lost.timeout(const Duration(seconds: 8))).error?.kind, HostLinkErrorKind.unreachable);
    });

    test('an interrupted in-flight write is reported and never replayed on P2P', () async {
      final received = Completer<void>();
      var writes = 0;
      final server = await _startAgentHttpHost(
        hold: (request) {
          if (request.method != 'POST') return false;
          if (++writes > 1) return false;
          received.complete();
          return true;
        },
      );
      addTearDown(() => server.close(force: true));
      final relay = _TunnelHostPeer.create(httpPort: server.port, keys: hostKeys, deviceKey: identity.publicKey);
      final p2p = _TunnelHostPeer.create(httpPort: server.port, keys: hostKeys, deviceKey: identity.publicKey);
      final road = GatewayRoad(
        () => relay.connectClient(identity, tagPath: GatewayPath.relay),
        upgradeToP2p: (_) async {
          await received.future;
          return p2p.connectClient(identity, tagPath: GatewayPath.p2p);
        },
      );
      final link = ComputerLink(road: road, name: 'Desk');
      addTearDown(link.close);
      await link.open();
      await expectLater(link.agents!.postJson('/write', {'id': 1}), throwsA(isA<DshTransportException>()));
      expect(road.currentPath, GatewayPath.p2p);
      await link.agents!.agentHostPing();
      expect(writes, 1);
      expect(link.status.phase, HostLinkPhase.connected);
    });

    test('survives host closing old relay wire right before upgradeToP2p resolves', () async {
      final relayPeer = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);
      final p2pPeer = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);

      final allowUpgrade = Completer<void>();
      final upgraded = Completer<void>();
      final paths = <GatewayPath>[];

      final road = GatewayRoad(
        () => relayPeer.connectClient(identity, tagPath: GatewayPath.relay),
        onPath: (path) {
          paths.add(path);
          if (path == GatewayPath.p2p && !upgraded.isCompleted) upgraded.complete();
        },
        upgradeToP2p: (_) async {
          await allowUpgrade.future;
          final next = await p2pPeer.connectClient(identity, tagPath: GatewayPath.p2p);
          // Simulate host-side #adopt closing the old relay wire right before client swap!
          relayPeer.closeFromHost();
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return next;
        },
      );

      final link = ComputerLink(road: road, name: 'Desk', probeEvery: const Duration(seconds: 30));
      addTearDown(link.close);
      final phases = <HostLinkPhase>[];
      link.statuses.listen((s) => phases.add(s.phase));

      await link.open();
      expect(link.status.phase, HostLinkPhase.connected);

      allowUpgrade.complete();
      await upgraded.future.timeout(const Duration(seconds: 5));

      expect(paths, [GatewayPath.relay, GatewayPath.p2p]);
      expect(link.status.phase, HostLinkPhase.connected);
      expect(phases.where((p) => p == HostLinkPhase.reconnecting || p == HostLinkPhase.failed), isEmpty);
      await link.agents!.agentHostPing();
      expect(p2pPeer.openedStreams, greaterThan(0));
    });

    test('keeps relay alive when upgradeToP2p returns null or throws', () async {
      final relayPeer = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);
      late GatewaySession relaySession;
      final upgradeFinished = Completer<void>();
      final paths = <GatewayPath>[];

      final road = GatewayRoad(
        () async => relaySession = await relayPeer.connectClient(identity, tagPath: GatewayPath.relay),
        onPath: paths.add,
        upgradeToP2p: (_) async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          upgradeFinished.complete();
          return null;
        },
      );

      final link = ComputerLink(road: road, name: 'Desk', probeEvery: const Duration(seconds: 30));
      addTearDown(link.close);

      await link.open();
      await upgradeFinished.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(paths, [GatewayPath.relay]);
      expect(road.currentPath, GatewayPath.relay);
      expect(relaySession.closed, isFalse);
      expect(link.status.phase, HostLinkPhase.connected);

      await link.agents!.agentHostPing();
      expect(relayPeer.openedStreams, greaterThan(0));
    });

    test('skips upgradeToP2p for LAN sessions and legacy hosts without p2p capability', () async {
      var upgradeCalls = 0;

      // 1) LAN session
      final lanPeer = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);
      final lanRoad = GatewayRoad(
        () => lanPeer.connectClient(identity, tagPath: GatewayPath.lan),
        upgradeToP2p: (_) async {
          upgradeCalls++;
          return null;
        },
      );
      await lanRoad.connectAgents();
      expect(lanRoad.observedPath, RelayPath.lan);
      lanRoad.onConnected();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(upgradeCalls, 0);
      await lanRoad.close();

      // 2) Relay session on host without caps: ['p2p']
      final legacyPeer = _TunnelHostPeer.create(
        httpPort: httpHost.port,
        keys: hostKeys,
        deviceKey: identity.publicKey,
        caps: const [],
      );
      final legacyRoad = GatewayRoad(
        () => legacyPeer.connectClient(identity, tagPath: GatewayPath.relay),
        upgradeToP2p: (_) async {
          upgradeCalls++;
          return null;
        },
      );
      await legacyRoad.connectAgents();
      legacyRoad.onConnected();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(upgradeCalls, 0);
      await legacyRoad.close();
    });

    test('defers immediately-ready P2P upgrade until initial agentHostPing/startDsh/login finishes', () async {
      final dshStarted = Completer<void>();
      final slowDshServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => slowDshServer.close(force: true));
      final writes = <(String?, String?, String)>[];
      slowDshServer.listen((request) async {
        final path = request.uri.path;
        if (path == '/write' && request.method == 'POST') {
          writes.add((
            request.headers.value(HttpHeaders.hostHeader),
            request.headers.value(HttpHeaders.cookieHeader),
            await utf8.decoder.bind(request).join(),
          ));
          request.response.write('done');
          await request.response.close();
          return;
        }
        await request.drain<void>();
        if (path == '/dsh-go/v1/agent-host') {
          request.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'v': 1, 'version': '0.1.0', 'build': 'p2p-race-test'}));
          await request.response.close();
          return;
        }
        if (path == '/dsh-go/v1/dsh' && request.method == 'GET') {
          request.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'v': 1, 'installed': true, 'running': false}));
          await request.response.close();
          return;
        }
        if (path == '/dsh-go/v1/dsh' && request.method == 'POST') {
          // Simulate slow cold-start of DSH while P2P upgrade would otherwise race in immediately.
          await Future<void>.delayed(const Duration(milliseconds: 80));
          if (!dshStarted.isCompleted) dshStarted.complete();
          request.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({'v': 1, 'installed': true, 'running': true, 'port': slowDshServer.port, 'token': 'dsh-tok'}),
            );
          await request.response.close();
          return;
        }
        request.response.statusCode = 404;
        await request.response.close();
      });

      final relayPeer = _TunnelHostPeer.create(
        httpPort: slowDshServer.port,
        keys: hostKeys,
        deviceKey: identity.publicKey,
      );
      final p2pPeer = _TunnelHostPeer.create(
        httpPort: slowDshServer.port,
        keys: hostKeys,
        deviceKey: identity.publicKey,
      );

      final timeline = <String>[];
      final upgraded = Completer<void>();

      final road = GatewayRoad(
        () => relayPeer.connectClient(identity, tagPath: GatewayPath.relay),
        onPath: (path) {
          if (path == GatewayPath.p2p && !upgraded.isCompleted) upgraded.complete();
        },
        upgradeToP2p: (_) async {
          timeline.add('upgrade-start');
          return p2pPeer.connectClient(identity, tagPath: GatewayPath.p2p);
        },
      );

      final link = ComputerLink(
        road: road,
        name: 'Desk',
        probeEvery: const Duration(seconds: 30),
        connectClient: ({required baseUri, required token, required hostHeader}) async {
          expect(dshStarted.isCompleted, isTrue);
          expect(timeline, isEmpty, reason: 'upgradeToP2p must not start before DSH login finishes');
          timeline.add('dsh-login');
          final connection = DshConnection(
            baseUri,
            hostHeader: hostHeader,
            cookie: DshCookie(name: 'test-session', value: 'example', authority: hostHeader),
          );
          await connection.agentHostPing(); // Warm the DSH forwarder's own keep-alive.
          return DshClient(connection);
        },
      );
      addTearDown(link.close);

      final client = await link.open();
      expect(link.status.phase, HostLinkPhase.connected);
      expect(link.hasDsh, isTrue, reason: 'in-flight startDshOnComputer/login must not be dropped to agents-only');
      expect(timeline.first, 'dsh-login');

      await upgraded.future.timeout(const Duration(seconds: 5));
      expect(timeline, ['dsh-login', 'upgrade-start']);
      expect(road.currentPath, GatewayPath.p2p);
      expect(link.hasDsh, isTrue);
      expect(link.status.phase, HostLinkPhase.connected);
      // Start both in the path notification's turn, before the old TCP
      // sockets have time to leave the two independent HttpClient pools.
      final (written, _) = await (client.connection.postJson('/write', {'id': 1}), link.agents!.agentHostPing()).wait;
      expect(written.text, 'done');
      expect(writes, [('127.0.0.1:${slowDshServer.port}', 'test-session=example', '{"id":1}')]);
      expect(p2pPeer.openedStreams, 2);
    });

    test('triggers onBroken and reconnects if promoted p2p session later breaks', () async {
      final relayPeer = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);
      final p2pPeer = _TunnelHostPeer.create(httpPort: httpHost.port, keys: hostKeys, deviceKey: identity.publicKey);

      final allowUpgrade = Completer<void>();
      final upgraded = Completer<void>();
      final allowSecond = Completer<void>();
      final upgradedAgain = Completer<void>();
      final firstPair = Completer<RemoteTransportMode?>();
      final nextPair = Completer<RemoteTransportMode?>();
      var dials = 0;

      final road = GatewayRoad(
        () {
          dials++;
          return relayPeer.connectClient(identity, tagPath: GatewayPath.relay);
        },
        onPath: (path) {
          if (path == GatewayPath.p2p) (upgraded.isCompleted ? upgradedAgain : upgraded).complete();
        },
        upgradeToP2p: (_) async {
          await (dials == 1 ? allowUpgrade : allowSecond).future;
          final rtc = await p2pPeer.connectClient(identity, tagPath: GatewayPath.p2p);
          attachGatewaySessionMetadata(rtc, icePath: (dials == 1 ? firstPair : nextPair).future);
          return rtc;
        },
      );

      final link = ComputerLink(
        road: road,
        name: 'Desk',
        probeEvery: const Duration(seconds: 30),
        backoff: Backoff(initial: const Duration(milliseconds: 10), max: const Duration(milliseconds: 20)),
      );
      addTearDown(link.close);

      final phases = <HostLinkPhase>[];
      link.statuses.listen((s) => phases.add(s.phase));

      await link.open();
      allowUpgrade.complete();
      await upgraded.future.timeout(const Duration(seconds: 5));

      // Now break the active p2p session -> ComputerLink must notice and recover via redial.
      p2pPeer.closeFromHost();
      for (var i = 0; i < 100 && !(phases.contains(HostLinkPhase.reconnecting) && dials >= 2 && link.status.isConnected); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(phases, contains(HostLinkPhase.reconnecting));
      expect(dials, greaterThanOrEqualTo(2));
      expect(link.status.phase, HostLinkPhase.connected);
      expect(road.currentPath, GatewayPath.relay);
      firstPair.complete(RemoteTransportMode.p2p);
      await firstPair.future;
      expect(link.status.path, RelayPath.relay, reason: 'the retired session cannot replace the new path');
      final agents = link.agents!;
      await agents.agentHostPing();

      final before = p2pPeer.openedStreams;
      allowSecond.complete();
      await upgradedAgain.future.timeout(const Duration(seconds: 5));
      expect(link.status.path, isNull);
      nextPair.complete(RemoteTransportMode.turn);
      await agents.agentHostPing();
      expect(link.status.path, RelayPath.turn);
      expect(p2pPeer.openedStreams, before + 1);
      expect(road.currentPath, GatewayPath.p2p);
      expect(link.agents, same(agents));
      await link.close();
      expect(road.currentPath, isNull);
      expect(road.onHandover, isNull);
      expect(road.onPathMeasured, isNull);
    });
  });

  group('Riverpod P2P wiring', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('enables peerConnector on Android/Windows and disables it on HarmonyOS', () {
      final identity = GatewayIdentity.generate();

      final androidContainer = ProviderContainer(
        overrides: [operatingSystemProvider.overrideWithValue('android')],
      );
      addTearDown(androidContainer.dispose);
      final androidDialer = androidContainer.read(gatewayDialerFactoryProvider)(
        identity,
        (name: 'Phone', platform: 'android'),
      );
      expect(androidDialer.peerConnector, isNotNull);

      final ohosContainer = ProviderContainer(
        overrides: [operatingSystemProvider.overrideWithValue('ohos')],
      );
      addTearDown(ohosContainer.dispose);
      final ohosDialer = ohosContainer.read(gatewayDialerFactoryProvider)(
        identity,
        (name: 'Harmony', platform: 'ohos'),
      );
      expect(ohosDialer.peerConnector, isNull);
    });

    test('computerRoadProvider wires upgradeToP2p for paired computers', () async {
      final hostKey = X25519KeyPair.generate().publicKeyBase64Url;
      final hostId = gatewayKeyHash(hostKey);
      SharedPreferences.setMockInitialValues({
        ComputersController.prefsKey: jsonEncode([
          {
            'name': 'Studio',
            'key': hostKey,
            'addresses': <String>[],
            'relay': 'https://relay.example.com',
          },
        ]),
      });
      final container = ProviderContainer(
        overrides: [
          secretStoreProvider.overrideWithValue(MemorySecretStore()),
          operatingSystemProvider.overrideWithValue('android'),
        ],
      );
      addTearDown(container.dispose);

      await container.read(computersProvider.notifier).ready;
      final road = container.read(computerRoadProvider(HostRef.computer(hostId)));
      expect(road, isA<GatewayRoad>());
      expect((road! as GatewayRoad).upgradeToP2p, isNotNull);
      expect((road as GatewayRoad).upgradeToLan, isNotNull);
    });
  });
}

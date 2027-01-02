// SshHostLink orchestration with a fake transport and remote: step order,
// host-key TOFU, reconnect / reuse, restart detection, backoff and kicks.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/remote/link_status.dart';
import 'package:dsh_app/remote/ssh/local_forward.dart';
import 'package:dsh_app/remote/ssh/remote_shell.dart';
import 'package:dsh_app/remote/ssh/ssh_host_config.dart';
import 'package:dsh_app/remote/ssh/ssh_link.dart';
import 'package:dsh_app/remote/ssh/ssh_transport.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_ssh.dart';
import 'support/wait.dart';

/// Fast backoff so reconnect tests take milliseconds.
Backoff quick({int? maxAttempts = 5}) =>
    Backoff(initial: const Duration(milliseconds: 10), max: const Duration(milliseconds: 40), maxAttempts: maxAttempts);

void main() {
  late FakeSshServer server;
  late FakeConnector connector;
  final links = <SshHostLink>[];

  setUp(() {
    server = FakeSshServer();
    connector = FakeConnector();
  });

  tearDown(() async {
    for (final link in links) {
      await link.close();
    }
    links.clear();
  });

  SshHostLink link({
    SshHostConfig config = sampleSsh,
    HostKeyPrompter? prompt,
    HostKeyPinner? pin,
    Future<bool> Function()? hasRunningAgentHost,
    Backoff? backoff,
    bool retryFirstOpen = true,
    SshSecrets secrets = const SshSecrets(password: 'pw'),
    StreamController<void>? kicks,
  }) {
    final l = SshHostLink(
      config: config,
      loadSecrets: () async => secrets,
      promptHostKey: prompt,
      pinHostKey: pin,
      hasRunningAgentHost: hasRunningAgentHost,
      transportFactory: server.connect,
      connectClient: connector.call,
      backoff: backoff ?? quick(),
      retryFirstOpen: retryFirstOpen,
      kicks: kicks?.stream,
      keepAliveInterval: const Duration(milliseconds: 20),
      keepAliveTimeout: const Duration(milliseconds: 20),
    );
    links.add(l);
    return l;
  }

  test(
    'closing releases every reader waiting for a transport before its timeout',
    () async {
      final l = link();
      final reads = [l.transport, l.transport];
      final released = Future.wait([
        for (final read in reads) expectLater(read, throwsStateError),
      ]);
      await l.close();
      await released.timeout(const Duration(seconds: 2));
    },
  );

  test('closing a link cancels its in-flight transport handshake', () async {
    final started = Completer<SshConnectParams>();
    final l = SshHostLink(
      config: sampleSsh,
      loadSecrets: () async => const SshSecrets(),
      transportFactory: (params, verify) async {
        started.complete(params);
        await params.cancelled;
        throw const SshExecClosed();
      },
      retryFirstOpen: false,
    );
    links.add(l);
    final opening = expectLater(l.open(), throwsA(isA<HostLinkError>()));
    final params = await started.future;
    await l.close();
    expect(params.cancelled, isNotNull);
    await opening.timeout(const Duration(seconds: 2));
    expect(l.status.phase, HostLinkPhase.idle);
  });

  test('a mux stuck reconnecting over live SSH restarts a dead DSH', () async {
    final l = link();
    final original = await l.open();
    final transport = server.last;
    final replaced = l.clients.first;
    server.remote.killServer();
    // The client points at a closed port: its mux keeps retrying, as through a dead tunnel.
    original.mux.ready().ignore();
    expect(await replaced.timeout(const Duration(seconds: 5)), isNot(same(original)));
    expect(server.remote.launches, 2);
    expect(server.transports, hasLength(1), reason: 'live SSH transport is reused');
    expect(transport.isClosed, isFalse);
    expect(connector.calls.last.hostHeader, '127.0.0.1:${server.remote.port}');
  });

  test('transport is available before DSH bootstrap completes', () async {
    final bootstrapEntered = Completer<void>();
    final allowBootstrap = Completer<void>();
    final l = SshHostLink(
      config: sampleSsh,
      loadSecrets: () async => const SshSecrets(password: 'pw'),
      transportFactory: (params, verify) async {
        final ok = await verify(server.hostKey);
        if (!ok) throw const HostLinkError(HostLinkErrorKind.hostKeyRejected, 'rejected');
        final t = _BlockedBootstrapTransport(server.remote, bootstrapEntered, allowBootstrap);
        server.transports.add(t);
        return t;
      },
      connectClient: connector.call,
      backoff: quick(),
    );
    links.add(l);
    final opening = l.open();
    await bootstrapEntered.future.timeout(const Duration(seconds: 5));
    expect(await l.transport.timeout(const Duration(seconds: 1)), same(server.last));
    expect(l.status.phase, HostLinkPhase.connecting);
    allowBootstrap.complete();
    await opening;
    expect(l.status.isConnected, isTrue);
  });

  test('missing dsh keeps the authenticated SSH transport alive', () async {
    server.remote.dshInstalled = false;
    final l = link();
    await expectLater(
      l.open(),
      throwsA(isA<HostLinkError>().having((e) => e.kind, 'kind', HostLinkErrorKind.dshNotFound)),
    );
    expect(server.last.isClosed, isFalse);
    expect(await l.transport.timeout(const Duration(seconds: 1)), same(server.last));
  });

  test('one-shot test link closes the SSH transport on missing dsh', () async {
    server.remote.dshInstalled = false;
    final l = link(retryFirstOpen: false);
    await expectLater(
      l.open(),
      throwsA(isA<HostLinkError>().having((e) => e.kind, 'kind', HostLinkErrorKind.dshNotFound)),
    );
    expect(server.last.isClosed, isTrue);
  });

  test('explicit managed stop disconnects and never starts recovery', () async {
    final l = link();
    await l.open();
    final target = l.endpoint!;
    final transport = server.last;
    expect(await l.stopManaged(target), isTrue);
    expect(l.status.phase, HostLinkPhase.idle);
    expect(transport.isClosed, isTrue);
    expect(server.remote.pid, isNull);
    l.kick();
    expect(server.transports, hasLength(1));
    expect(await l.stopManaged(target), isFalse);
  });

  test('a stale stop dialog cannot retire a replacement SSH session', () async {
    final l = link();
    await l.open();
    final previous = l.endpoint!;
    await l.restartManaged();
    expect(await l.stopManaged(previous), isFalse);
    expect(l.status.isConnected, isTrue);
    expect(server.remote.pid, l.endpoint!.pid);
  });

  test('restartManaged reuses the live SSH transport', () async {
    final l = link();
    await l.open();
    final transport = server.last;
    await l.restartManaged();
    expect(server.transports, hasLength(1));
    expect(transport.isClosed, isFalse);
    expect(server.remote.launches, 2);
  });

  test('unauthorized DSH mux re-logs in over the same SSH transport', () async {
    var status = 401;
    final authServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => authServer.close(force: true));
    authServer.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = status;
      status = 404;
      await request.response.close();
    });
    final l = SshHostLink(
      config: sampleSsh,
      loadSecrets: () async => const SshSecrets(password: 'pw'),
      transportFactory: server.connect,
      connectClient: ({required baseUri, required token, required hostHeader}) async {
        connector.calls.add((baseUri: baseUri, token: token, hostHeader: hostHeader));
        final client = DshClient(DshConnection(Uri(scheme: 'http', host: '127.0.0.1', port: authServer.port)));
        connector.clients.add(client);
        return client;
      },
      backoff: quick(),
      keepAliveInterval: const Duration(milliseconds: 20),
      keepAliveTimeout: const Duration(milliseconds: 20),
    );
    links.add(l);
    final original = await l.open();
    final transport = server.last;
    final replaced = l.clients.first;
    original.mux.ready().ignore();
    expect(await replaced.timeout(const Duration(seconds: 5)), isNot(same(original)));
    expect(server.transports, hasLength(1));
    expect(transport.isClosed, isFalse);
  });

  test('a live DSH is left alone while the mux retries', () async {
    final l = link();
    final original = await l.open();
    original.mux.ready().ignore();
    // A few keepalive ticks, each probing the DSH port.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.last.tunnels.length, greaterThan(2));
    expect(server.transports, hasLength(1));
    expect(server.remote.launches, 1);
    expect(l.currentClient, same(original));
  });

  test('a refused reused port never replaces a live server', () async {
    server.remote.pid = 500;
    server.remote.tunnelErrors.add(const TunnelRefused());
    final l = link();
    await l.open();
    expect(server.remote.launches, 0);
    expect(l.status.isConnected, isTrue);
  });

  test('one transport login failure does not restart a reusable process', () async {
    server.remote.pid = 500;
    connector.failNext.add(const DshTransportException('temporary'));
    final l = link();
    await l.open();
    expect(server.remote.launches, 0);
    expect(l.status.isConnected, isTrue);
  });

  test('forbidden forwarding never repeatedly restarts the server', () async {
    server.remote.tunnelErrors.addAll(List<Object>.filled(8, StateError('forwarding forbidden')));
    final l = link();
    await expectLater(l.open(), throwsA(isA<HostLinkError>()));
    expect(server.remote.launches, 1);
  });

  test('a token rejected by a reused DSH is final and never kills it', () async {
    server.remote.pid = 500;
    connector.failNext.add(const DshHttpException(401, 'stale'));
    final l = link();
    await expectLater(l.open(), throwsA(isA<HostLinkError>().having((e) => e.retryable, 'retryable', isFalse)));
    expect(connector.calls, hasLength(1));
    expect(server.remote.launches, 0);
    expect(server.remote.pid, 500);
  });

  test('a forbidden DSH upgrade waits for an explicit retry over the open SSH transport', () async {
    server.remote.pid = 500;
    connector.failNext.add(const DshHttpException(403, 'private detail', stage: DshHttpStage.webSocketUpgrade));
    final l = link();
    await expectLater(l.open(), throwsA(isA<HostLinkError>()));
    expect(l.status.error!.retryable, isFalse);
    expect(l.status.error!.message, contains('WebSocket'));
    expect(l.status.error!.message, contains('403'));
    expect(l.status.error!.detail, isNull);
    expect(connector.calls, hasLength(1));

    await l.open();
    expect(connector.calls, hasLength(2));
    expect(server.connects, hasLength(1));
    expect(server.remote.pid, 500);
    expect(server.remote.launches, 0);
  });

  for (final stage in [...DshHttpStage.values, null]) {
    test('attach distinguishes a 401 at $stage', () async {
      server.remote.pid = 500;
      connector.failNext.add(DshHttpException(401, 'private detail', stage: stage));
      final l = link(
        config: sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: server.remote.port),
        secrets: const SshSecrets(password: 'pw', attachToken: 'existing-token'),
      );
      await expectLater(l.open(), throwsA(isA<HostLinkError>()));
      final error = l.status.error!;
      expect(error.kind, HostLinkErrorKind.loginFailed);
      expect(error.message, contains('401'));
      expect(error.message.contains('WebSocket'), stage == DshHttpStage.webSocketUpgrade);
      expect(error.message.contains('令牌'), stage == DshHttpStage.tokenExchange);
      expect(error.toString(), isNot(contains('private detail')));
      expect(error.retryable, isFalse);
      expect(connector.calls, hasLength(1));
      expect(server.last.scripts, isEmpty);
      expect(server.remote.pid, 500);
    });
  }

  for (final missingLog in [false, true]) {
    test('only the matching process waiting for its launch line may retry (missing log: $missingLog)', () async {
      server.remote.pid = 500;
      server.remote.sameCommand = missingLog;
      server.remote.hasLaunchLine = !missingLog;
      final l = link(retryFirstOpen: false);
      await expectLater(
        l.open(),
        throwsA(
          isA<HostLinkError>()
              .having((e) => e.retryable, 'retryable', missingLog)
              .having(
                (e) => e.kind,
                'kind',
                missingLog ? HostLinkErrorKind.dshTimeout : HostLinkErrorKind.dshStartFailed,
              ),
        ),
      );
      expect(server.remote.launches, 0);
      expect(server.remote.pid, 500);
      expect(server.last.scripts, hasLength(1));
      expect(server.last.tunnels, isEmpty);
    });
  }

  test('a managed reconnect waits out a delayed launch line without restarting the live instance', () async {
    final l = link();
    await l.open();
    server.remote
      ..pid = 500
      ..hasLaunchLine = false
      ..port = 40500
      ..token = 'replacement';
    final waiting = nextStatus(
      l,
      (s) => s.error?.kind == HostLinkErrorKind.dshTimeout || s.phase == HostLinkPhase.failed,
      what: '等待托管启动日志',
    );
    server.last.drop();
    final status = await waiting;
    expect(status.phase, HostLinkPhase.reconnecting);
    expect(status.error?.retryable, isTrue);
    expect(server.last.tunnels, isEmpty);
    final connected = nextStatus(l, (s) => s.isConnected, what: '复用已启动托管引擎');
    server.remote.hasLaunchLine = true;
    await connected;
    expect(server.remote.launches, 1);
    expect(server.transports, hasLength(2));
    expect(connector.calls.last.token, 'replacement');
    expect(l.endpoint?.pid, 500);
    expect(l.endpoint?.reused, isTrue);
  });

  test('a failed login to a replacement cannot make the old client current again', () async {
    final l = link();
    final previous = await l.open();
    server.remote.token = 'replacement';
    connector.failNext.add(const DshTransportException('temporary'));
    final connected = nextStatus(l, (s) => s.isConnected, what: '登录新实例');
    server.last.drop();
    await connected;
    expect(connector.calls.map((c) => c.token), ['tok-1', 'replacement', 'replacement']);
    expect(l.currentClient, isNot(same(previous)));
    expect(l.currentClient, same(connector.clients.last));
    expect(server.remote.launches, 1);
  });

  test('explicit managed restart replaces a live instance', () async {
    server.remote.pid = 500;
    final l = link();
    await l.restartManaged();
    expect(server.remote.launches, 1);
    expect(server.last.scripts.single, contains('kill "\$P"'));
  });

  test('one restart action is not reused after a transient login failure', () async {
    server.remote.pid = 500;
    connector.failNext.add(const DshTransportException('temporary'));
    final l = link();
    await l.restartManaged();
    expect(server.remote.launches, 1);
    expect(server.transports.expand((t) => t.scripts).where((s) => s.contains(r'kill "$P"')), hasLength(1));
  });

  test('failed SSH authentication consumes restart consent before ordinary open', () async {
    server.remote.pid = 500;
    server.failNext.add(const HostLinkError(HostLinkErrorKind.authFailed, 'denied'));
    final l = link();
    await expectLater(l.restartManaged(), throwsA(isA<HostLinkError>()));
    await l.open();
    expect(server.remote.pid, 500);
    expect(server.remote.launches, 0);
    expect(server.last.scripts, hasLength(1));
    expect(server.last.scripts.single, isNot(contains(r'kill "$P"')));
  });

  test('a network retry cannot inherit restart consent from the failed SSH attempt', () async {
    server.remote.pid = 500;
    server.failNext.add(const HostLinkError(HostLinkErrorKind.unreachable, 'offline', retryable: true));
    final l = link();
    await l.restartManaged();
    expect(server.connects, hasLength(2));
    expect(server.remote.pid, 500);
    expect(server.remote.launches, 0);
    expect(server.last.scripts.single, isNot(contains(r'kill "$P"')));
  });

  test('compression preference reaches SSH connection parameters', () {
    expect(SshConnectParams.of(sampleSsh, const SshSecrets()).compression, isTrue);
    expect(SshConnectParams.of(sampleSsh.copyWith(compression: false), const SshSecrets()).compression, isFalse);
  });

  test('attach-only opens the fixed loopback port and never executes shell commands', () async {
    server.remote.pid = 500;
    final l = link(
      config: sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: server.remote.port),
      secrets: const SshSecrets(password: 'pw', attachToken: 'existing-token'),
    );
    await l.open();
    expect(server.last.scripts, isEmpty);
    expect(server.last.tunnels.single, ('127.0.0.1', server.remote.port));
    expect(connector.calls.single.token, 'existing-token');
    expect(connector.calls.single.hostHeader, '127.0.0.1:${server.remote.port}');
    await expectLater(l.restartManaged(), throwsStateError);
    await l.close();
    expect(server.remote.launches, 0);
    expect(server.remote.pid, 500);
    expect(server.transports.expand((t) => t.scripts), isEmpty);
  });

  for (final (destination, authority) in [('dsh.lan', 'dsh.lan'), ('2001:db8::1', '[2001:db8::1]')]) {
    test('attach probes and forwards to $destination through SSH on a local loopback socket', () async {
      server.remote.pid = 500;
      final config = sampleSsh.copyWith(
        dshMode: SshDshMode.attachOnly,
        remoteHost: destination,
        remotePort: server.remote.port,
      );
      final l = link(
        config: config,
        secrets: const SshSecrets(password: 'pw', attachToken: 'existing-token'),
      );
      await l.open();
      expect(connector.calls.single.baseUri.host, '127.0.0.1');
      expect(connector.calls.single.hostHeader, '$authority:${server.remote.port}');
      final socket = await Socket.connect('127.0.0.1', l.localPort!);
      addTearDown(socket.destroy);
      socket.add([1, 2, 3]);
      expect(await socket.first.timeout(const Duration(seconds: 2)), [1, 2, 3]);
      final target = (destination, server.remote.port);
      expect(server.last.tunnels, [target, target]);
      expect(server.last.scripts, isEmpty);
      await l.close();
      expect(server.remote.pid, 500);
    });
  }

  test('attach-only reads just the selected file on each SSH connection and uses the rotated token', () async {
    const path = r'C:\Program Files\DSH\current.token';
    server.remote.pid = 500;
    final l = link(
      config: sampleSsh.copyWith(
        dshMode: SshDshMode.attachOnly,
        remotePort: server.remote.port,
        attachTokenFile: () => path,
      ),
    );
    final previous = await l.open();
    expect(connector.calls.single.token, 'tok-0');
    server.remote.token = 'replacement';
    final connected = nextStatus(l, (s) => s.isConnected, what: '重新读取令牌');
    server.last.drop();
    await connected;
    expect(connector.calls.last.token, 'replacement');
    expect(l.currentClient, isNot(same(previous)));
    expect(server.transports.expand((t) => t.tokenFiles), [path, path]);
    expect(server.transports.expand((t) => t.scripts), isEmpty);
    expect(server.remote.launches, 0);
  });

  test('a bad token file never falls back to saved credentials or exposes its contents', () async {
    server.remote.token = 'synthetic-private extra';
    final l = link(
      config: sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, attachTokenFile: () => '~/private-path'),
      secrets: const SshSecrets(password: 'pw', attachToken: 'stale'),
    );
    await expectLater(l.open(), throwsA(isA<HostLinkError>()));
    final error = l.status.error!;
    expect(error.kind, HostLinkErrorKind.loginFailed);
    expect(error.detail, isNull);
    expect(error.message, isNot(contains('private')));
    expect(server.last.tokenFiles, ['~/private-path']);
    expect(server.last.scripts, isEmpty);
    expect(server.last.tunnels, isEmpty);
    expect(connector.calls, isEmpty);
  });

  test('attach-only can use an independent Agent Host after 401, then retry DSH on the same SSH link', () async {
    server.remote.pid = 500;
    connector.failNext.add(const DshHttpException(401, 'denied', stage: DshHttpStage.tokenExchange));
    var probes = 0;
    final l = link(
      config: sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: server.remote.port),
      secrets: const SshSecrets(password: 'pw', attachToken: 'fixture'),
      hasRunningAgentHost: () async => ++probes == 1,
    );
    final agents = await l.open();
    expect(l.hasDsh, isFalse);
    expect(l.status.isConnected, isTrue);
    expect(l.status.error?.kind, HostLinkErrorKind.loginFailed);
    expect(l.endpoint, isNull);
    expect(l.config.dshMode, SshDshMode.attachOnly);
    final upgraded = l.clients.first;
    l.retry();
    final dsh = await upgraded;
    expect(dsh, isNot(same(agents)));
    expect(l.currentClient, same(dsh));
    expect(l.hasDsh, isTrue);
    expect(l.status.error, isNull);
    expect(server.connects, hasLength(1));
    expect(probes, 1);
    expect(connector.calls, hasLength(2));
    expect(server.last.scripts, isEmpty);
  });

  test('losing an attached DSH replaces the previous client and retries only DSH', () async {
    server.remote.pid = 500;
    final l = link(
      config: sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: server.remote.port),
      secrets: const SshSecrets(password: 'pw', attachToken: 'fixture'),
      hasRunningAgentHost: () async => true,
    );
    final dsh = await l.open();
    server.remote.killServer();
    final downgraded = l.clients.first;
    l.retry();
    final agents = await downgraded.timeout(const Duration(seconds: 5));
    expect(agents, isNot(same(dsh)));
    expect(l.hasDsh, isFalse);
    expect(l.status.error?.kind, HostLinkErrorKind.tunnelFailed);
    expect(server.connects, hasLength(1));
    expect(server.remote.launches, 0);
  });

  test('an absent Agent Host or one whose probe fails preserves the original DSH failure', () async {
    for (final bool throws in [false, true]) {
      final l = link(
        config: sampleSsh.copyWith(dshMode: SshDshMode.attachOnly),
        secrets: const SshSecrets(attachToken: 'fixture'),
        hasRunningAgentHost: () async => throws ? throw const DshTransportException('offline') : false,
      );
      await expectLater(l.open(), throwsA(isA<HostLinkError>()));
      expect(l.status.error?.kind, HostLinkErrorKind.tunnelFailed);
      expect(l.status.phase, HostLinkPhase.failed);
      expect(l.currentClient, isNull);
    }
  });

  test('attach-only missing token fails without bootstrap', () async {
    final l = link(config: sampleSsh.copyWith(dshMode: SshDshMode.attachOnly));
    await expectLater(l.open(), throwsA(isA<HostLinkError>()));
    expect(server.last.scripts, isEmpty);
    expect(server.last.tunnels, isEmpty);
  });

  test('agents-only mode skips DSH bootstrap, tunnels, and login, and reuses client across reconnects', () async {
    server.remote.dshInstalled = false;
    final l = link(config: sampleSsh.copyWith(dshMode: SshDshMode.none));
    final first = await l.open();
    expect(l.hasDsh, isFalse);
    expect(l.status.isConnected, isTrue);
    expect(server.last.scripts, isEmpty);
    expect(server.last.tunnels, isEmpty);
    expect(connector.calls, isEmpty);
    expect(await l.transport.timeout(const Duration(seconds: 1)), same(server.last));
    await expectLater(l.restartManaged(), throwsStateError);
    l.retry();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(server.last.tunnels, isEmpty);

    final reconnected = nextStatus(l, (s) => s.isConnected, what: 'agents-only SSH 断线重连');
    server.last.drop();
    await reconnected;
    expect(server.transports, hasLength(2));
    expect(server.last.scripts, isEmpty);
    expect(server.last.tunnels, isEmpty);
    expect(connector.calls, isEmpty);
    expect(identical(l.currentClient, first), isTrue);
  });

  for (final loginFailure in [false, true]) {
    test('attach-only failure never starts a server (login: $loginFailure)', () async {
      server.remote.pid = 500;
      if (loginFailure) {
        connector.failNext.add(const DshHttpException(401, 'rejected'));
      } else {
        server.remote.tunnelErrors.add(const TunnelRefused());
      }
      final l = link(
        config: sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: server.remote.port),
        secrets: const SshSecrets(password: 'pw', attachToken: 'existing-token'),
      );
      await expectLater(l.open(), throwsA(isA<HostLinkError>()));
      expect(server.transports, hasLength(1));
      expect(server.last.scripts, isEmpty);
      expect(server.remote.launches, 0);
      expect(server.remote.pid, 500);
    });
  }

  test('first connect walks every step and logs in through the tunnel', () async {
    final l = link();
    final seen = <HostLinkStatus>[];
    l.statuses.listen(seen.add);

    final client = await l.open();

    expect(l.status.phase, HostLinkPhase.connected);
    expect(
      seen.map((s) => s.step).whereType<HostLinkStep>().toSet().toList(),
      HostLinkStep.values,
      reason: 'connect → 验证主机指纹 → 启动 DSH → 建立隧道 → 登录',
    );
    expect(identical(client, connector.clients.single), isTrue);
    final call = connector.calls.single;
    expect(call.baseUri.host, '127.0.0.1');
    expect(call.baseUri.port, l.localPort);
    expect(call.hostHeader, '127.0.0.1:${server.remote.port}', reason: 'Host fence sees the remote loopback');
    expect(call.token, server.remote.token);
    expect(server.last.tunnels.first, ('127.0.0.1', server.remote.port));
    expect(l.resolvedWorkingDirectory, isNull);
  });

  test('working directory is resolved against the remote HOME', () async {
    final l = link(config: sampleSsh.copyWith(workingDirectory: () => '~/code'));
    await l.open();
    expect(l.resolvedWorkingDirectory, '/home/me/code');
  });

  group('host key (TOFU)', () {
    test('unknown key: asks, pins, connects', () async {
      PresentedHostKey? pinned;
      HostKeyPrompt? asked;
      final l = link(
        config: sampleSsh.copyWith(hostKeyType: () => null, hostKeyFingerprint: () => null),
        prompt: (p) async {
          asked = p;
          return true;
        },
        pin: (k) async => pinned = k,
      );
      await l.open();
      expect(asked?.hostName, '电脑');
      expect(asked?.key.fingerprint, server.hostKey.fingerprint);
      expect(pinned?.fingerprint, server.hostKey.fingerprint);
      expect(l.config.hostKeyFingerprint, server.hostKey.fingerprint);
    });

    test('unknown key without a prompter fails closed', () async {
      final l = link(config: sampleSsh.copyWith(hostKeyFingerprint: () => null));
      await expectLater(
        l.open(),
        throwsA(isA<HostLinkError>().having((e) => e.kind, 'kind', HostLinkErrorKind.hostKeyUnverified)),
      );
      expect(l.status.phase, HostLinkPhase.failed);
      expect(server.transports, isEmpty);
    });

    test('declined key: no connection', () async {
      final l = link(
        config: sampleSsh.copyWith(hostKeyFingerprint: () => null),
        prompt: (_) async => false,
      );
      await expectLater(
        l.open(),
        throwsA(isA<HostLinkError>().having((e) => e.kind, 'kind', HostLinkErrorKind.hostKeyRejected)),
      );
    });

    test('changed key: fails closed with a warning, never prompts, never retries', () async {
      server.hostKey = const PresentedHostKey('ssh-ed25519', 'SHA256:evilevilevilevilevilevilevilevilevil0000');
      var prompted = false;
      final l = link(prompt: (_) async => prompted = true);
      await expectLater(
        l.open(),
        throwsA(
          isA<HostLinkError>()
              .having((e) => e.kind, 'kind', HostLinkErrorKind.hostKeyMismatch)
              .having((e) => e.retryable, 'retryable', isFalse)
              .having((e) => e.detail, 'detail', contains('重置指纹'))
              .having((e) => e.detail, 'detail', contains('SHA256:evil')),
        ),
      );
      expect(prompted, isFalse);
      expect(server.connects, hasLength(1));
      expect(l.status.phase, HostLinkPhase.failed);
      expect(l.status.step, HostLinkStep.verifyHostKey);
    });
  });

  test('missing dsh is reported at 启动 DSH, without retries', () async {
    server.remote.dshInstalled = false;
    final l = link();
    await expectLater(
      l.open(),
      throwsA(isA<HostLinkError>().having((e) => e.kind, 'kind', HostLinkErrorKind.dshNotFound)),
    );
    expect(l.status.step, HostLinkStep.startDsh);
    expect(server.connects, hasLength(1));
  });

  test('auth failure is final', () async {
    server.failNext.add(const HostLinkError(HostLinkErrorKind.authFailed, '登录被拒绝'));
    final l = link();
    await expectLater(l.open(), throwsA(isA<HostLinkError>()));
    expect(l.status.phase, HostLinkPhase.failed);
    expect(server.connects, hasLength(1));
  });

  test('"测试连接" mode reports a network failure instead of retrying', () async {
    server.failNext.add(const HostLinkError(HostLinkErrorKind.unreachable, 'x', retryable: true));
    final l = link(retryFirstOpen: false);
    await expectLater(l.open(), throwsA(isA<HostLinkError>()));
    expect(server.connects, hasLength(1));
  });

  test('first connect retries network errors with backoff', () async {
    server.failNext.addAll(const [
      HostLinkError(HostLinkErrorKind.unreachable, 'a', retryable: true),
      HostLinkError(HostLinkErrorKind.unreachable, 'b', retryable: true),
    ]);
    final l = link();
    final phases = <HostLinkPhase>[];
    l.statuses.listen((s) => phases.add(s.phase));
    await l.open();
    expect(server.connects, hasLength(3));
    expect(phases, contains(HostLinkPhase.reconnecting));
    expect(l.status.isConnected, isTrue);
  });

  test('gives up after the attempt budget', () async {
    server.failNext.addAll(
      List.filled(10, const HostLinkError(HostLinkErrorKind.unreachable, '连不上。', retryable: true)),
    );
    final l = link(backoff: quick(maxAttempts: 2));
    await expectLater(l.open(), throwsA(isA<HostLinkError>().having((e) => e.detail, 'detail', contains('已重试'))));
    expect(l.status.phase, HostLinkPhase.failed);
    expect(server.connects, hasLength(3));
  });

  test('open from the first connecting status joins the same SSH attempt', () async {
    final l = link();
    Future<DshClient>? joined;
    l.statuses.listen((status) {
      if (status.phase == HostLinkPhase.connecting) joined ??= l.open();
    });
    final first = l.open();
    expect(joined, same(first));
    await first;
    expect(server.connects, hasLength(1));
    expect(server.remote.launches, 1);
  });

  test('a late DSH login cannot publish connected after its SSH link dropped', () async {
    final login = Completer<void>();
    final release = Completer<void>();
    final l = SshHostLink(
      config: sampleSsh,
      loadSecrets: () async => const SshSecrets(password: 'pw'),
      transportFactory: server.connect,
      connectClient: ({required baseUri, required token, required hostHeader}) async {
        final client = await connector.call(baseUri: baseUri, token: token, hostHeader: hostHeader);
        if (!login.isCompleted) {
          login.complete();
          await release.future;
        }
        return client;
      },
      backoff: quick(),
    );
    links.add(l);
    final connected = <FakeTransport>[];
    l.statuses.listen((status) {
      if (status.isConnected) connected.add(server.last);
    });
    final opening = l.open();
    await login.future;
    server.last.drop();
    await Future<void>.delayed(Duration.zero);
    release.complete();
    final client = await opening;
    expect(server.transports, hasLength(2));
    expect(connected, [server.last]);
    expect(server.last.isClosed, isFalse);
    expect(l.currentClient, same(client));
    expect(server.remote.launches, 1);
  });

  test('a second drop while publishing recovery still reconnects', () async {
    final l = link();
    final client = await l.open();
    final stable = Completer<void>();
    l.statuses.listen((status) {
      if (!status.isConnected) return;
      if (server.transports.length == 2) {
        server.last.drop();
      } else if (!stable.isCompleted) {
        stable.complete();
      }
    });
    server.last.drop();
    await stable.future.timeout(const Duration(seconds: 2));
    expect(server.transports, hasLength(3));
    expect(server.last.isClosed, isFalse);
    expect(l.currentClient, same(client));
    expect(server.remote.launches, 1);
  });

  test('SSH drop: reconnects and keeps the same client when dsh is still running', () async {
    final l = link();
    final first = await l.open();
    final published = <Object>[];
    l.clients.listen(published.add);

    final connected = nextStatus(l, (s) => s.isConnected, what: 'SSH 断线后重连');
    server.last.drop();
    await connected;

    expect(server.transports, hasLength(2));
    expect(l.status.isConnected, isTrue);
    expect(identical(l.currentClient, first), isTrue);
    expect(published, isEmpty);
    expect(server.remote.launches, 1, reason: 'reused the running dsh');
  });

  test('remote dsh restarted: logs in again and publishes the new client', () async {
    final l = link();
    final first = await l.open();
    final published = <Object>[];
    l.clients.listen(published.add);

    final changed = l.clients.first;
    final connected = nextStatus(l, (s) => s.isConnected, what: 'DSH 重启后连接');
    server.remote.killServer();
    server.last.drop();
    await connected;
    await changed;

    expect(server.remote.launches, 2);
    expect(published, hasLength(1));
    expect(identical(published.single, first), isFalse);
    expect(connector.calls.last.hostHeader, '127.0.0.1:${server.remote.port}');
    expect(
      connector.calls.last.baseUri.port,
      connector.calls.first.baseUri.port,
      reason: 'local forward port is stable across reconnects',
    );
  });

  test('missed keepalives trigger a reconnect', () async {
    final l = link();
    await l.open();
    final connected = nextStatus(l, (s) => s.isConnected, what: '保活失败后重连');
    server.last.pingOk = false;
    await connected;
    expect(server.transports.length, greaterThanOrEqualTo(2));
    expect(l.status.isConnected, isTrue);
  });

  test('overlapping resume and network checks share one probe on the live SSH link', () async {
    final l = link();
    await l.open();
    final transport = server.last;
    final calls = transport.pingCount;
    final ping = Completer<void>();
    transport.pendingPing = ping;
    l.kick();
    l.kick();
    expect(transport.pingCount, calls + 1);
    ping.complete();
    await pumpEventQueue();
    final before = transport.pingCount;
    l.kick();
    expect(transport.pingCount, before + 1);
    expect(server.transports, hasLength(1));
    expect(l.status.isConnected, isTrue);
  });

  test('a late foreground ping failure cannot take down the replacement SSH transport', () async {
    final l = link();
    await l.open();
    final ping = Completer<void>();
    server.last.pendingPing = ping;
    l.kick();
    final connected = nextStatus(l, (s) => s.isConnected, what: '前台探测期间 SSH 重连');
    server.last.drop();
    await connected;
    final replacement = server.last;
    ping.complete();
    await pumpEventQueue();
    expect(replacement.isClosed, isFalse);
    expect(l.status.isConnected, isTrue);
    expect(server.transports, hasLength(2));
  });

  test('an old port probe cannot take down a restarted engine on the same SSH transport', () async {
    final l = link();
    await l.open();
    final oldPort = l.endpoint!.port;
    final probe = Completer<TunnelChannel>();
    server.last.nextTunnel = probe;
    l.retry();
    expect(server.last.nextTunnel, isNull);
    final current = await l.restartManaged();
    expect(l.endpoint!.port, isNot(oldPort));
    expect(server.transports, hasLength(1));
    final phases = <HostLinkPhase>[];
    l.statuses.listen((s) => phases.add(s.phase));
    probe.completeError(const TunnelRefused());
    await pumpEventQueue();
    expect(phases, isNot(contains(HostLinkPhase.reconnecting)));
    expect(l.currentClient, same(current));
  });

  test('a network kick skips the backoff wait', () async {
    final kicks = StreamController<void>();
    final l = link(
      kicks: kicks,
      backoff: Backoff(initial: const Duration(seconds: 30), max: const Duration(seconds: 30), maxAttempts: 5),
    );
    await l.open();
    server.failNext.add(const HostLinkError(HostLinkErrorKind.unreachable, 'down', retryable: true));
    final reconnecting = nextStatus(l, (s) => s.phase == HostLinkPhase.reconnecting, what: 'SSH 开始退避');
    server.last.drop();
    await reconnecting;
    expect(l.status.phase, HostLinkPhase.reconnecting);
    // Without the kick the next attempt would be ~15–30 s away.
    final failedAttempt = nextStatus(
      l,
      (s) => s.phase == HostLinkPhase.reconnecting && s.error?.message == 'down',
      what: '第一次立即重试失败',
    );
    kicks.add(null);
    await failedAttempt;
    // The kicked attempt hit failNext; kick again for the one that works.
    final connected = nextStatus(l, (s) => s.isConnected, what: '第二次立即重试成功');
    kicks.add(null);
    await connected;
    expect(l.status.isConnected, isTrue);
    await kicks.close();
  });

  test('close stops everything and releases the local port', () async {
    final l = link();
    await l.open();
    final port = l.localPort!;
    await l.close();
    expect(l.status.phase, HostLinkPhase.idle);
    await expectLater(Socket.connect('127.0.0.1', port), throwsA(isA<SocketException>()));
  });

  test('LocalForwarder pipes bytes both ways', () async {
    final channels = <FakeChannel>[];
    final forwarder = await LocalForwarder.bind(() async {
      final c = FakeChannel(echo: true);
      channels.add(c);
      return c;
    });
    addTearDown(forwarder.close);
    final socket = await Socket.connect('127.0.0.1', forwarder.port);
    socket.add(utf8.encode('GET / HTTP/1.1\r\n\r\n'));
    final echoed = await socket.first.timeout(const Duration(seconds: 2));
    expect(utf8.decode(echoed), 'GET / HTTP/1.1\r\n\r\n');
    expect(forwarder.activeConnections, 1);
    forwarder.dropConnections();
    expect(channels.single.destroyed, isTrue);
    socket.destroy();
  });

  test('fetchHostKey reads the key without logging in', () async {
    final key = await fetchHostKey(sampleSsh, transportFactory: server.connect);
    expect(key.fingerprint, server.hostKey.fingerprint);
    expect(key.shortType, 'ED25519');
    expect(server.transports, isEmpty, reason: 'verifier refused, no session');
  });
}

class _BlockedBootstrapTransport extends FakeTransport {
  _BlockedBootstrapTransport(super.remote, this.entered, this.release);

  final Completer<void> entered;
  final Completer<void> release;

  @override
  Future<RemoteExecResult> run(String script, {Duration timeout = const Duration(seconds: 30)}) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return super.run(script, timeout: timeout);
  }
}

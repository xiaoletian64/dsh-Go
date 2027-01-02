import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/remote/computer/computer_link.dart';
import 'package:dsh_app/remote/computer/computer_road.dart';
import 'package:dsh_app/remote/computer/unified_computer_link.dart';
import 'package:dsh_app/remote/link_status.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show GatewayException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Road implements ComputerRoad {
  int connects = 0;
  bool hasDsh = false;
  Future<void> Function()? beforeDshReply;
  void Function()? afterReady;
  @override
  void Function(GatewayException reason)? onBroken;
  @override
  Future<AgentsAddress> connectAgents() async {
    connects++;
    return _Address(this);
  }

  @override
  Future<Uri> dshAddress(int port) async => Uri.parse('http://127.0.0.1:$port');
  @override
  void dropAgents() {}
  @override
  void dropDsh() {}
  @override
  void onConnected() => afterReady?.call();
  @override
  Future<void> close() async {}
}

class _Address extends AgentsAddress {
  _Address(this.road) : super(uri: Uri.parse('http://127.0.0.1:9'), token: 'fixture');
  final _Road road;
  @override
  DshConnection connect() => _Agents(road);
}

class _Agents extends Fake implements DshConnection {
  _Agents(this.road);
  final _Road road;
  @override
  DshTracer? get tracer => null;
  @override
  void close({bool force = false}) {}
  @override
  Future<WebSocket> connectWebSocket(String path, {Duration? timeout}) async =>
      throw const DshHttpException(401, 'fixture session expired');
  @override
  Future<DshHttpResponse> get(
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
    bool followRedirects = true,
    int? maxResponseBytes,
  }) async {
    final json = switch (path) {
      '/dsh-go/v1/agent-host' => '{"v":1,"version":"fixture"}',
      '/dsh-go/v1/dsh' when road.hasDsh => '{"installed":true,"running":true,"port":9,"token":"fixture"}',
      '/dsh-go/v1/dsh' => '{"installed":false}',
      _ => throw StateError(path),
    };
    if (path == '/dsh-go/v1/dsh') await road.beforeDshReply?.call();
    return DshHttpResponse(200, 'application/json', utf8.encode(json));
  }
}

void main() {
  test('a gateway lost during DSH discovery cannot be published as a healthy agents-only host', () async {
    final road = _Road();
    road.beforeDshReply = () async {
      road.onBroken!(const GatewayException('closed'));
      throw const DshTransportException('gateway closed');
    };
    final link = ComputerLink(road: road, retryFirstOpen: false);
    addTearDown(link.close);
    final phases = <HostLinkPhase>[];
    link.statuses.listen((s) => phases.add(s.phase));
    await expectLater(link.open(), throwsA(isA<HostLinkError>()));
    expect(phases, isNot(contains(HostLinkPhase.connected)));
    expect(link.status.error?.kind, HostLinkErrorKind.unreachable);
    expect(link.agents, isNull);
    road.beforeDshReply = null;
    expect(await link.open(), same(link.currentClient));
    expect(road.connects, 2);
  });

  test('a gateway lost during the first DSH login closes its late client', () async {
    final road = _Road()..hasDsh = true;
    final stale = DshClient(_Agents(road));
    final link = ComputerLink(
      road: road,
      retryFirstOpen: false,
      connectClient: ({required baseUri, required token, required hostHeader}) async {
        road.onBroken!(const GatewayException('closed'));
        return stale;
      },
    );
    addTearDown(link.close);
    await expectLater(link.open(), throwsA(isA<HostLinkError>()));
    expect(link.currentClient, isNull);
    expect(stale.mux.isClosed, isTrue);
  });

  test('losing the primary right after ready leaves the paired computer retryable', () async {
    final road = _Road();
    road.afterReady = () {
      road.afterReady = null;
      road.onBroken!(const GatewayException('closed'));
    };
    final primary = ComputerLink(road: road, backoff: Backoff(initial: const Duration(seconds: 30)));
    final link = UnifiedComputerLink(primary: primary, computerKey: '', resolveFallback: () async => null);
    addTearDown(link.close);
    final phases = <HostLinkPhase>[];
    link.statuses.listen((s) => phases.add(s.phase));
    await link.open();
    expect(link.status.phase, HostLinkPhase.reconnecting);
    expect(link.currentClient, isNull);
    expect(phases, isNot(contains(HostLinkPhase.connected)));
    link.retry();
    expect(await primary.open(), same(link.currentClient));
    expect(road.connects, 2);
  });

  test('a second drop during recovery cannot retire the only reconnect loop', () async {
    final road = _Road();
    final link = ComputerLink(road: road, backoff: Backoff(initial: Duration.zero, maxAttempts: 2));
    addTearDown(link.close);
    await link.open();
    road.afterReady = () {
      road.afterReady = null;
      road.onBroken!(const GatewayException('closed'));
    };
    road.onBroken!(const GatewayException('closed'));
    expect(await link.open(), same(link.currentClient));
    expect(road.connects, 3);
    expect(link.agents, isNotNull);
  });

  test('paired computer retry reaches the gateway during its own reconnect backoff', () async {
    const host = HostRef.computer('paired');
    final road = _Road();
    final primary = ComputerLink(
      road: road,
      retryFirstOpen: false,
      backoff: Backoff(initial: const Duration(seconds: 30), maxAttempts: 1),
    );
    final link = UnifiedComputerLink(primary: primary, computerKey: '', resolveFallback: () async => null);
    addTearDown(link.close);
    final app = ProviderContainer.test(
      overrides: [
        hostLinkProvider(host).overrideWithValue(link),
        hostNameProvider(host).overrideWithValue('Paired computer'),
      ],
    );
    final provider = remoteConnectionProvider(host);
    app.listen(provider, (_, _) {});
    final connection = await app.read(provider.future);
    expect(road.connects, 1);
    road.onBroken!(const GatewayException('unreachable', 'dropped'));
    expect(link.status.canRetry, isTrue);
    app.read(provider.notifier).retry();
    await app.pump();
    expect(road.connects, 2);
    await primary.open(); // Join the recovery already started by retry.
    expect(link.currentClient, same(connection!.client));
    expect(app.read(provider).value, same(connection));
  });

  test('an old DSH login cannot replace the client that recovered on a new gateway session', () async {
    final road = _Road();
    final pending = Completer<DshClient>();
    final entered = Completer<void>();
    final fresh = DshClient(_Agents(road));
    final link = ComputerLink(
      road: road,
      connectClient: ({required baseUri, required token, required hostHeader}) async {
        if (entered.isCompleted) return fresh;
        entered.complete();
        return pending.future;
      },
    );
    addTearDown(link.close);
    await link.open();
    road.hasDsh = true;
    final first = link.useDsh();
    await entered.future;
    road.onBroken!(const GatewayException('unreachable', 'dropped'));
    link.retry();
    expect(await link.open(), same(fresh));
    final retired = DshClient(_Agents(road));
    pending.complete(retired);
    await first;
    expect(link.currentClient, same(fresh));
    expect(fresh.mux.state, isNot(DshConnectionState.closed));
    expect(retired.mux.state, DshConnectionState.closed);
  });

  test('a late probe from a retired gateway cannot change the new install or start action', () async {
    final road = _Road()..hasDsh = true;
    final link = ComputerLink(
      road: road,
      connectClient: ({required baseUri, required token, required hostHeader}) async => DshClient(_Agents(road)),
    );
    addTearDown(link.close);
    final first = await link.open();
    final entered = Completer<void>();
    final release = Completer<void>();
    road.beforeDshReply = () {
      entered.complete();
      return release.future;
    };
    await expectLater(first.mux.ready(), throwsA(isA<DshHttpException>()));
    await entered.future;
    road.beforeDshReply = null;
    road.hasDsh = false;
    road.onBroken!(const GatewayException('unreachable', 'dropped'));
    link.retry();
    await link.open();
    expect(link.dshInstalled, isFalse);
    release.complete();
    await pumpEventQueue();
    expect(link.dshInstalled, isFalse);
  });
}

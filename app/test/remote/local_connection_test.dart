import 'dart:async';

import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/ready_mux.dart';
import 'support/wait.dart';

class _Runtime extends LocalRuntimeController {
  @override
  LocalRuntimeState build() => _running('first');

  static LocalRuntimeState _running(String token, {int port = 9}) => LocalRuntimeState(
    loaded: true,
    status: RuntimeStatus.fromMap({'phase': 'running', 'baseUrl': 'http://127.0.0.1:$port', 'token': token}),
  );

  void replace(String token) => state = _running(token);
}

class _Bridge extends RuntimeBridge {
  final changes = StreamController<RuntimeEvent>.broadcast(sync: true);
  final pending = Completer<RuntimeStatus>();
  int reads = 0;

  @override
  Stream<RuntimeEvent> get events => changes.stream;

  @override
  Future<RuntimeLogSnapshot> logSnapshot({int lines = 300}) async => const RuntimeLogSnapshot([], 0);

  @override
  Future<RuntimeStatus> status() => ++reads == 1 ? Future.value(_Runtime._running('first').status) : pending.future;
}

class _Settings extends SettingsController {
  @override
  AppSettings build() => const AppSettings(loaded: true);
}

/// Waiting out a reconnect backoff until asked to try now.
class _BackoffMux extends ReadyMux {
  var current = DshConnectionState.connected;
  var reconnects = 0;
  @override
  bool waitingToRetry = false;

  @override
  DshConnectionState get state => current;

  @override
  void reconnect() => reconnects++;
}

class _Client extends DshClient {
  _Client([DshMux? mux]) : _readyMux = mux ?? ReadyMux(), super(DshConnection(Uri.parse('http://127.0.0.1:9')));
  final DshMux _readyMux;
  @override
  DshMux get mux => _readyMux;
  bool closed = false;

  @override
  Future<void> close() async {
    closed = true;
    await super.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('a replaced build closes its late client', () async {
    final pending = <Completer<DshClient>>[];
    final c = ProviderContainer(
      overrides: [
        settingsProvider.overrideWith(_Settings.new),
        localRuntimeProvider.overrideWith(_Runtime.new),
        networkKicksProvider.overrideWithValue(const Stream.empty()),
        localClientConnectorProvider.overrideWithValue(({required baseUri, required token}) {
          final done = Completer<DshClient>();
          pending.add(done);
          return done.future;
        }),
      ],
    );
    addTearDown(c.dispose);
    final sub = c.listen(localConnectionProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(Duration.zero);
    (c.read(localRuntimeProvider.notifier) as _Runtime).replace('second');
    await Future<void>.delayed(Duration.zero);
    expect(pending, hasLength(2));
    final old = _Client();
    pending.first.complete(old);
    await Future<void>.delayed(Duration.zero);
    expect(old.closed, isTrue);
    final current = _Client();
    pending.last.complete(current);
    await until(c, localConnectionProvider, (s) => s.value != null, what: '新本机连接');
    expect(c.read(localConnectionProvider).value!.client, same(current));
    expect(current.closed, isFalse);
  });

  test('network kick restarts a failed local connection', () async {
    var attempts = 0;
    final kicks = StreamController<void>.broadcast(sync: true);
    addTearDown(kicks.close);
    final c = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        settingsProvider.overrideWith(_Settings.new),
        localRuntimeProvider.overrideWith(_Runtime.new),
        networkKicksProvider.overrideWithValue(kicks.stream),
        localClientConnectorProvider.overrideWithValue(({required baseUri, required token}) async {
          attempts++;
          if (attempts == 1) throw const DshTransportException('offline');
          return _Client();
        }),
      ],
    );
    addTearDown(c.dispose);
    final sub = c.listen(localConnectionProvider, (_, _) {});
    addTearDown(sub.close);
    await until(c, localConnectionProvider, (s) => s.hasError, what: '本机连接失败');
    kicks.add(null);
    await until(c, localConnectionProvider, (s) => s.value != null, what: '网络恢复后连接');
    expect(attempts, 2);
  });

  for (final (stale, update) in [
    (DshConnectionState.reconnecting, 'new port'),
    (DshConnectionState.unauthorized, 'unchanged'),
    (DshConnectionState.unauthorized, 'restarted'),
    (DshConnectionState.unauthorized, 'newer event'),
    (DshConnectionState.reconnecting, 'stopped'),
  ]) {
    test('#2079 resume reconciles the local endpoint while ${stale.name} ($update)', () async {
      final kicks = StreamController<void>.broadcast(sync: true);
      final bridge = _Bridge();
      addTearDown(kicks.close);
      addTearDown(bridge.changes.close);
      final mux = _BackoffMux();
      final first = _Client(mux);
      final next = _Client();
      final endpoints = <(int, String)>[];
      final c = ProviderContainer(
        overrides: [
          settingsProvider.overrideWith(_Settings.new),
          runtimeBridgeProvider.overrideWithValue(bridge),
          networkKicksProvider.overrideWithValue(kicks.stream),
          localClientConnectorProvider.overrideWithValue(({required baseUri, required token}) async {
            endpoints.add((baseUri.port, token));
            return endpoints.length == 1 ? first : next;
          }),
        ],
      );
      addTearDown(c.dispose);
      final sub = c.listen(localConnectionProvider, (_, _) {});
      addTearDown(sub.close);
      await until(c, localConnectionProvider, (s) => s.value?.client == first, what: 'first connection');
      kicks.add(null);
      expect(bridge.reads, 1);

      mux.current = stale;
      mux.waitingToRetry = stale == DshConnectionState.reconnecting;
      kicks.add(null);
      expect(bridge.reads, 2);
      expect(mux.reconnects, stale == DshConnectionState.unauthorized ? 0 : 1);
      if (update == 'unchanged') {
        bridge.pending.complete(_Runtime._running('first').status);
        await Future<void>.delayed(Duration.zero);
        expect(endpoints, [(9, 'first')]);
        expect(first.closed, isFalse);
        expect(mux.reconnects, 0);
        return;
      }
      if (update == 'stopped') {
        bridge.pending.complete(const RuntimeStatus(phase: RuntimePhase.installed));
        await until(c, localConnectionProvider, (s) => !s.isLoading && s.value == null, what: 'stopped local engine');
        expect(endpoints, [(9, 'first')]);
        expect(first.closed, isTrue);
        return;
      }
      if (update == 'newer event') bridge.changes.add(RuntimeStatusEvent(_Runtime._running('current').status));
      final moved = update == 'new port';
      bridge.pending.complete(_Runtime._running(moved ? 'first' : 'second', port: moved ? 10 : 9).status);
      await until(c, localConnectionProvider, (s) => s.value?.client == next, what: 'current local endpoint');
      final expected = moved ? (10, 'first') : (9, update == 'newer event' ? 'current' : 'second');
      expect(endpoints, [(9, 'first'), expected]);
      expect(first.closed, isTrue);
      expect(next.closed, isFalse);
    });
  }

  test('back on screen, a link waiting out its backoff tries again now on the same client', () async {
    final kicks = StreamController<void>.broadcast(sync: true);
    addTearDown(kicks.close);
    final mux = _BackoffMux();
    final client = _Client(mux);
    final c = ProviderContainer(
      overrides: [
        settingsProvider.overrideWith(_Settings.new),
        localRuntimeProvider.overrideWith(_Runtime.new),
        networkKicksProvider.overrideWithValue(kicks.stream),
        localClientConnectorProvider.overrideWithValue(({required baseUri, required token}) async => client),
      ],
    );
    addTearDown(c.dispose);
    final sub = c.listen(localConnectionProvider, (_, _) {});
    addTearDown(sub.close);
    await until(c, localConnectionProvider, (s) => s.value != null && !s.isLoading, what: '本机连接');
    kicks.add(null);
    expect(mux.reconnects, 0);
    mux.current = DshConnectionState.reconnecting;
    mux.waitingToRetry = true;
    kicks.add(null);
    mux.waitingToRetry = false;
    // Network and resume notifications can overlap while the new link awaits ready.
    kicks.add(null);
    kicks.add(null);
    expect(mux.reconnects, 1);
    expect(c.read(localConnectionProvider).value!.client, same(client));
  });
}

import 'dart:async';

import 'package:dsh_app/state/agents_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../plugins/support/fake_plugin_host.dart';

class _Active extends ActiveHostController {
  @override
  HostRef build() => const HostRef.ssh('a');
  @override
  void select(HostRef host) => state = host;
}

class _Connection extends Notifier<HostConnection?> {
  @override
  HostConnection? build() => null;
  void set(HostConnection? connection) => state = connection;
}

final _connection = NotifierProvider<_Connection, HostConnection?>(_Connection.new);

/// Answers each list read with the next of [failures] until it is empty,
/// then with [rows]: a Host or background reader that refuses for a while.
class _Client extends DshClient {
  _Client() : super.withCarrier(FakePluginCarrier());
  final hosts = StreamController<HostEvent>.broadcast();
  final workspaces = StreamController<WorkspaceUpdate>.broadcast();
  final controls = StreamController<SessionControlUpdate>.broadcast();
  final failures = <Object>[];
  List<SessionSummary> rows = [];
  int listCalls = 0;

  @override
  Stream<HostEvent> get hostEvents => hosts.stream;
  @override
  Stream<WorkspaceUpdate> watchWorkspaces() => workspaces.stream;
  @override
  Stream<SessionControlUpdate> watchSessionControl() => controls.stream;
  @override
  Future<List<SessionSummary>> listSessions() {
    listCalls++;
    return failures.isEmpty ? Future.value(rows) : Future.error(failures.removeAt(0));
  }

  @override
  Future<ModelCatalog> listModels() async => ModelCatalog.fromJson(const {});

  @override
  Future<SessionProjections?> projections(String sessionId) => Future.value(SessionProjections.empty);

  Future<void> release() async {
    await hosts.close();
    await workspaces.close();
    await controls.close();
    await close();
  }
}

SessionSummary _row(String id) => SessionSummary(
  sessionId: id,
  updatedAt: DateTime(2026, 10, 24),
  running: false,
  blank: false,
  agentAvailable: true,
  projections: SessionProjections(1, {'title': id}),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  late ProviderContainer container;
  late _Client client;
  late List<Duration> savedDelays;
  setUp(() async {
    savedDelays = SessionsController.listRetryDelays;
    SessionsController.listRetryDelays = const [Duration.zero, Duration.zero, Duration.zero];
    client = _Client();
    await client.mux.ready();
    container = ProviderContainer(
      // The controller retries a refused list itself; Riverpod's own provider
      // retry would ask a second time behind the test's back.
      retry: (_, _) => null,
      overrides: [
        activeHostProvider.overrideWith(_Active.new),
        activeConnectionProvider.overrideWith((ref) => AsyncData(ref.watch(_connection))),
        hostSessionsProvider.overrideWithValue(const {}),
        agentTeamBundleProvider.overrideWithValue(const AsyncData(null)),
      ],
    );
    container.read(_connection.notifier).set(
      HostConnection(client: client, label: 'a', isLocal: false, kind: HostKind.ssh, hostId: 'a'),
    );
  });
  tearDown(() async {
    container.dispose();
    await client.release();
    SessionsController.listRetryDelays = savedDelays;
  });

  test('a list the reader refused is asked again before the drawer says it failed', () async {
    client.rows = [_row('a1')];
    client.failures.addAll([
      const DshTransportException('session/list: background read queue is full; retry later'),
      const DshTransportException('session/list: background parse queue timed out'),
      const DshHttpException(503, 'authentication unavailable'),
    ]);
    container.listen(sessionsProvider, (_, _) {});
    final rows = await container.read(sessionsProvider.future);
    expect(rows.single.sessionId, 'a1');
    expect(client.listCalls, 4);
    expect(container.read(sessionsProvider).hasError, isFalse);
  });

  test('a refusal that outlasts the retries still fails, after one ask per delay', () async {
    client.failures.addAll(List.filled(6, const DshTransportException('queue is full')));
    container.listen(sessionsProvider, (_, _) {});
    await expectLater(container.read(sessionsProvider.future), throwsA(anything));
    expect(client.listCalls, 4);
    expect(container.read(sessionsProvider).error, isA<DshTransportException>());
  });

  test('a closed client is final: asked once, not again', () async {
    client.failures.add(const DshClosedException('closed'));
    container.listen(sessionsProvider, (_, _) {});
    await expectLater(container.read(sessionsProvider.future), throwsA(anything));
    expect(client.listCalls, 1);
    expect(container.read(sessionsProvider).error, isA<DshClosedException>());
  });

  test('the retry button asks again too, and the list it had stays until a read lands', () async {
    client.rows = [_row('a1')];
    container.listen(sessionsProvider, (_, _) {});
    await container.read(sessionsProvider.future);
    client.failures.add(const DshHttpException(503, 'authentication unavailable'));
    client.rows = [_row('a2')];
    await container.read(sessionsProvider.notifier).refresh();
    expect(client.listCalls, 3);
    expect(container.read(sessionsProvider).requireValue.single.sessionId, 'a2');
  });

  test('a retry waits near its delay, spread so readers do not ask in lockstep', () {
    final savedJitter = SessionsController.listRetryJitter;
    final savedDelays = SessionsController.listRetryDelays;
    try {
      SessionsController.listRetryDelays = const [Duration(milliseconds: 400)];
      SessionsController.listRetryJitter = 0.25;
      final waits = {
        for (var i = 0; i < 40; i++) SessionsController.listRetryWait(0).inMilliseconds,
      };
      expect(waits.every((ms) => ms >= 300 && ms <= 500), isTrue);
      expect(waits.length, greaterThan(1));
      SessionsController.listRetryJitter = 0;
      expect(SessionsController.listRetryWait(0), const Duration(milliseconds: 400));
      SessionsController.listRetryDelays = const [Duration.zero];
      SessionsController.listRetryJitter = 0.25;
      expect(SessionsController.listRetryWait(0), Duration.zero);
    } finally {
      SessionsController.listRetryDelays = savedDelays;
      SessionsController.listRetryJitter = savedJitter;
    }
  });
}

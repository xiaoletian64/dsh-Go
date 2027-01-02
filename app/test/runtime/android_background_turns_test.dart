import 'dart:async';
import 'dart:io';

import 'package:dsh_app/runtime/android_background_turns.dart';
import 'package:dsh_app/runtime/background_protection.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../packages/dsh_client/test/support/companion_signal_host.dart';

class _Client extends DshClient {
  _Client(this.source) : super.withCarrier(source.carrier);
  final DshClient source;
  final snapshots = <Completer<List<SessionSummary>>>[];

  @override
  DshMux get mux => source.mux;

  @override
  Future<List<SessionSummary>> listSessions() {
    final read = Completer<List<SessionSummary>>();
    snapshots.add(read);
    return read.future;
  }
}

class _Local extends LocalConnectionController {
  _Local(this.client);
  final DshClient client;

  @override
  Future<HostConnection?> build() async => HostConnection(client: client, isLocal: true);
}

class _Selected extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;

  @override
  void select(HostRef host) => state = host;
}

class _Bridge extends RuntimeBridge {
  final signals = <bool>[];
  final localWorkSignals = <bool>[];

  @override
  Future<void> setTurnRunning(bool running) async => signals.add(running);

  @override
  Future<void> setLocalWorkRunning(bool running) async => localWorkSignals.add(running);
}

List<SessionSummary> _running(String id) => [
  SessionSummary.fromJson({'sessionId': id, 'running': true}),
];

void main() {
  // The session lifecycle reads the phone channel; without a native host it reports not ready.
  TestWidgetsFlutterBinding.ensureInitialized();
  // Only these tests talk to a real loopback host. Other files sharing the
  // Flutter binding must keep their own HTTP override.
  setUp(() {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
  });
  test('keeps only current local work, never restoring a finished turn from a late snapshot', () async {
    final host = await CompanionSignalTestHost.start();
    addTearDown(host.close);
    final client = _Client(await host.connect());
    final bridge = _Bridge();
    final container = ProviderContainer(
      overrides: [
        operatingSystemProvider.overrideWithValue('android'),
        activeHostProvider.overrideWith(_Selected.new),
        localConnectionProvider.overrideWith(() => _Local(client)),
        runtimeBridgeProvider.overrideWithValue(bridge),
        backgroundProtectionProvider.overrideWith(
          (ref) => const BackgroundProtection(supported: true, audioEnabled: true),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(androidBackgroundTurnsProvider, (_, _) {});
    await container.read(backgroundProtectionProvider.future);
    await container.read(localConnectionProvider.future);
    await container.pump();
    expect(client.snapshots, hasLength(1));

    await host.proof(client, session: 'first', running: true);
    await host.proof(client, session: 'second', running: true);
    await host.proof(client, session: 'first');
    expect(bridge.signals, [true]);
    await host.proof(client, session: 'second');
    expect(bridge.signals, [true, false]);
    client.snapshots[0].complete(_running('first'));
    await container.pump();
    expect(bridge.signals, [true, false]);

    await host.proof(client, running: true);
    final selected = container.read(activeHostProvider.notifier);
    selected.select(const HostRef.ssh('remote'));
    await container.pump();
    expect(bridge.signals, [true, false, true, false]);
    expect(bridge.localWorkSignals, [true, false, true]);
    await host.proof(client, running: true);
    expect(bridge.signals, [true, false, true, false]);
    expect(bridge.localWorkSignals, [true, false, true]);

    selected.select(HostRef.local);
    await container.pump();
    expect(client.snapshots, hasLength(2));
    // A completed local turn may have lost its stop event while the remote host was selected.
    client.snapshots[1].complete([SessionSummary.fromJson({'sessionId': 'task', 'running': false})]);
    await container.pump();
    expect(bridge.localWorkSignals, [true, false, true, false]);
    expect(bridge.signals, [true, false, true, false, true, false]);
    bridge.signals.clear();
    bridge.localWorkSignals.clear();

    await host.proof(client, running: true);
    selected.select(const HostRef.ssh('remote'));
    selected.select(HostRef.local);
    await container.pump();
    // A missed removal also retires the turn when the next full list no longer has it.
    client.snapshots[2].complete(const []);
    await container.pump();
    expect(bridge.localWorkSignals, [true, false]);
    expect(bridge.signals, [true, false, true, false]);
    bridge.signals.clear();
    bridge.localWorkSignals.clear();

    await host.proof(client, running: true);
    selected.select(const HostRef.ssh('remote'));
    selected.select(HostRef.local);
    await container.pump();
    await client.mux.close();
    client.snapshots[3].complete(_running('task'));
    await container.pump();
    expect(bridge.signals, [true, false, true, false]);
    expect(bridge.localWorkSignals, [true, false]);
  });

  test('reports live local turn edges even when audio and location opt-ins are off', () async {
    final host = await CompanionSignalTestHost.start();
    addTearDown(host.close);
    final client = _Client(await host.connect());
    final bridge = _Bridge();
    final container = ProviderContainer(
      overrides: [
        operatingSystemProvider.overrideWithValue('android'),
        activeHostProvider.overrideWith(_Selected.new),
        localConnectionProvider.overrideWith(() => _Local(client)),
        runtimeBridgeProvider.overrideWithValue(bridge),
        backgroundProtectionProvider.overrideWith(
          (ref) => const BackgroundProtection(supported: true, audioEnabled: false, locationEnabled: false),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.listen(androidBackgroundTurnsProvider, (_, _) {});
    await container.read(localConnectionProvider.future);
    await container.pump();
    expect(client.snapshots, hasLength(1));
    client.snapshots[0].complete(const []);
    await container.pump();
    expect(bridge.signals, isEmpty);
    expect(bridge.localWorkSignals, isEmpty);

    await host.proof(client, session: 'turn-1', running: true);
    expect(bridge.signals, [true]);
    expect(bridge.localWorkSignals, [true]);

    // Switching to a remote host while a local turn is still running clears turnRunning
    // for local-only enhancements, yet preserves localWorkRunning until the local turn ends.
    final selected = container.read(activeHostProvider.notifier);
    selected.select(const HostRef.ssh('remote'));
    await container.pump();
    expect(bridge.signals, [true, false]);
    expect(bridge.localWorkSignals, [true]);

    await host.proof(client, session: 'turn-1');
    expect(bridge.signals, [true, false]);
    expect(bridge.localWorkSignals, [true, false]);

    // Returning to local after the local turn finished does not re-emit turnRunning(true).
    selected.select(HostRef.local);
    await container.pump();
    expect(bridge.signals, [true, false]);
    expect(bridge.localWorkSignals, [true, false]);

    // A newly announced session can already be running, with no separate status edge.
    bridge.signals.clear();
    bridge.localWorkSignals.clear();
    final announced = client.mux.hostEventReceipts.firstWhere((r) => r.event is SessionAddedEvent);
    host.event({
      'type': 'emit',
      'event': 'api-session/added',
      'args': [
        {'sessionId': 'turn-2', 'running': true},
      ],
    });
    await announced;
    expect(bridge.localWorkSignals, [true]);
    client.snapshots.last.complete(const []); // The list started before the announcement.
    await container.pump();
    expect(bridge.signals, [true]);
    await host.proof(client, session: 'turn-2');
    expect(bridge.localWorkSignals, [true, false]);
    expect(bridge.signals, [true, false]);
  });
}

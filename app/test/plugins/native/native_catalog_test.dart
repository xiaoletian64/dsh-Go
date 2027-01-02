import 'dart:async';

import 'package:dsh_app/plugins/native/native_model.dart';
import 'package:dsh_app/plugins/native/native_state.dart';
import 'package:dsh_app/plugins/native/native_surface.dart';
import 'package:dsh_app/ui/plugins/native/native_panel.dart';
import 'package:dsh_app/ui/plugins/native/native_plugin_section.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../chat/support/harness.dart';
import 'support.dart';

const _pkg = 'dsh-go-example-usage';

class _EventsClient extends Fake implements DshClient {
  final events = StreamController<HostEvent>.broadcast();
  @override
  Stream<HostEvent> get hostEvents => events.stream;
}

class _RecoveringBridge extends FakeBridge implements ClientNativeBridge {
  _RecoveringBridge() : super(null);
  @override
  final _EventsClient client = _EventsClient();
  int reads = 0;
  DshException? error;

  @override
  Future<DshGoView> view(String pkg, String id, {DshGoScope scope = DshGoScope.none, required DshGoCaps caps}) async {
    reads++;
    if (error case final failure?) throw failure;
    return super.view(pkg, id, scope: scope, caps: caps);
  }
}

class _DelayedBridge extends FakeBridge {
  Completer<DshGoContributions>? pending;
  DshGoContributions? lastPrevious;

  @override
  Future<DshGoContributions?> contributions(DshGoCaps caps, {DshGoContributions? previous}) {
    lastPrevious = previous;
    return pending?.future ?? super.contributions(caps, previous: previous);
  }
}

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('empty plugin details follow registrations and catch up after reconnect', (tester) async {
    usePhoneView(tester);
    final bridge = FakeBridge(contributions([]));
    await tester.pumpWidget(
      testApp(
        const Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                NativePluginSection(package: _pkg),
                NativePluginPanels(package: _pkg),
              ],
            ),
          ),
        ),
        overrides: nativeOverrides(bridge),
      ),
    );
    await pumpFrames(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(NativePluginSection)));
    expect(bridge.sockets, hasLength(1));
    final stream = container.read(nativeStreamProvider)!;
    expect(stream.subscriptionCount, 0);
    expect(container.read(nativeContributionsProvider).plugin(_pkg), isNull);
    bridge.raw = contributions([usagePlugin()], rev: 'r2');
    bridge.socket.push({'t': 'changed'});
    await pumpFrames(tester);
    expect(container.read(nativeContributionsProvider).plugin(_pkg), isNotNull);

    await bridge.socket.close();
    bridge.raw = contributions([], rev: 'r3');
    await tester.pump(const Duration(seconds: 2));
    await pumpFrames(tester);
    expect(bridge.sockets, hasLength(2));
    expect(container.read(nativeContributionsProvider).plugin(_pkg), isNull);
    await tester.pumpWidget(const SizedBox());
    await pumpFrames(tester);
    expect(bridge.socket.closedWith, 1000);
  });

  testWidgets('an unregistered panel gets one catalog reread even when no surface was mounted', (tester) async {
    final early = contributions([
      plugin(
        _pkg,
        panels: [
          {'id': 'usage', 'title': 'Usage', 'ready': false},
        ],
        issues: [
          {'path': '/panels/usage', 'code': 'no-handler'},
        ],
      ),
    ]);
    final bridge = FakeBridge(early);
    await tester.pumpWidget(
      testApp(
        const Scaffold(body: NativePluginPanels(package: _pkg)),
        overrides: nativeOverrides(bridge),
      ),
    );
    final container = ProviderScope.containerOf(tester.element(find.byType(NativePluginPanels)));
    await pumpFrames(tester);
    expect(container.read(nativeContributionsProvider).plugin(_pkg)!.panels, isEmpty);
    final before = bridge.contributionReads;
    bridge.raw = contributions([usagePlugin()], rev: 'ready');
    await tester.pump(const Duration(seconds: 2));
    await pumpFrames(tester);
    expect(container.read(nativeContributionsProvider).plugin(_pkg)!.panels.single.id, 'usage');
    expect(bridge.contributionReads, before + 1);

    // A later unload is another race, but a permanently broken registration
    // must not poll the Host.
    bridge.raw = early;
    bridge.socket.push({'t': 'changed'});
    await pumpFrames(tester);
    final after = bridge.contributionReads;
    await tester.pump(const Duration(seconds: 2));
    await pumpFrames(tester);
    await tester.pump(const Duration(seconds: 4));
    await pumpFrames(tester);
    expect(bridge.contributionReads, after + 1);
  });

  test('opening details on an already live stream refreshes once and preserves other holds', () async {
    final bridge = FakeBridge();
    final stream = bridge.openStream();
    var reads = 0;
    final changes = stream.changes.listen((_) => reads++);
    await stream.hold();
    expect(reads, 0);
    final stop = stream.followCatalog();
    final stopAgain = stream.followCatalog();
    await Future<void>.delayed(Duration.zero);
    expect(reads, 1);
    stop();
    stop();
    stopAgain();
    expect(stream.link, DshGoLink.open);
    stream.release();
    expect(stream.link, DshGoLink.idle);
    await changes.cancel();
    await stream.close();
  });

  testWidgets('unchanged catalog retries a missing standalone panel and clears only its transient issue', (
    tester,
  ) async {
    usePhoneView(tester);
    final bridge = FakeBridge(contributions([usagePlugin()]));
    const panel = NativePanelView(
      panel: NativePanel(package: _pkg, id: 'usage', title: 'Usage', placement: {'features'}, live: true),
    );
    await tester.pumpWidget(testApp(const Scaffold(body: panel), overrides: nativeOverrides(bridge)));
    await pumpFrames(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(NativePanelView)));
    final surface = nativeSurfaceProvider(panel.surfaceKey);
    expect(container.read(surface).failure, 'not-found');
    final diagnostics = container.read(nativeDiagnosticsProvider.notifier);
    expect(diagnostics.of(_pkg).issues.single.pointer, '/runtime/usage');
    diagnostics.report(_pkg, '/runtime', const [
      NativeIssue('/cost', 'unavailable', code: 'not-found'),
      NativeIssue('/usage', 'failed', code: 'plugin-error'),
    ]);
    bridge.views['$_pkg/usage'] = const DshGoView(
      pkg: _pkg,
      id: 'usage',
      view: {'type': 'text', 'text': 'Ready'},
      rev: 'v1',
      bytes: 32,
    );
    bridge.socket.push({'t': 'changed'});
    await pumpFrames(tester);
    expect(container.read(surface).failure, isNull);
    expect(container.read(surface).hasView, isTrue);
    expect(diagnostics.of(_pkg).issues.map((i) => i.message), ['unavailable', 'failed']);
    final generation = container.read(surface.notifier).generation;
    bridge.socket.push({'t': 'changed'});
    await pumpFrames(tester);
    expect(container.read(surface.notifier).generation, generation, reason: 'healthy views stay put');
  });

  testWidgets('an open static panel starts following data registered after the first view', (tester) async {
    usePhoneView(tester);
    final bridge = FakeBridge(
      contributions([
        plugin(
          _pkg,
          panels: [
            {'id': 'usage', 'title': 'Usage'},
          ],
        ),
      ]),
    );
    const panel = NativePanelView(
      panel: NativePanel(package: _pkg, id: 'usage', title: 'Usage'),
    );
    const view = {'type': 'text', 'text': 'Progress'};
    bridge.views['$_pkg/usage'] = const DshGoView(pkg: _pkg, id: 'usage', view: view);
    await tester.pumpWidget(testApp(const Scaffold(body: panel), overrides: nativeOverrides(bridge)));
    await pumpFrames(tester);
    expect(find.text('Progress'), findsOneWidget);
    expect(bridge.socket.subOf('usage'), isNull);

    bridge.raw = contributions([usagePlugin()], rev: 'r2');
    bridge.views['$_pkg/usage'] = const DshGoView(
      pkg: _pkg,
      id: 'usage',
      view: view,
      live: true,
      data: {'percent': 12},
      rev: 'd1',
    );
    bridge.socket.push({'t': 'changed'});
    await pumpFrames(tester);
    final sub = bridge.socket.subOf('usage');
    expect(sub?['rev'], 'd1');
    bridge.socket.push({
      't': 'patch',
      'sub': sub!['sub'],
      'rev': 'd2',
      'base': 'd1',
      'merge': {'percent': 99},
    });
    await pumpFrames(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(NativePanelView)));
    expect(container.read(nativeSurfaceProvider(panel.surfaceKey)).data, {'percent': 99});
  });

  for (final failure in ['no-handler', 'not-found', 'plugin-error']) {
    testWidgets('a silent registration race retries a missing panel once, failure=$failure', (tester) async {
      final bridge = _RecoveringBridge()
        ..raw = contributions([usagePlugin()])
        ..error = DshRemoteException('dsh-go/$failure', 'cannot load panel');
      addTearDown(() => unawaited(bridge.client.events.close()));
      await tester.pumpWidget(
        testApp(
          const Scaffold(),
          overrides: [...nativeOverrides(bridge), nativeStreamProvider.overrideWithValue(null)],
        ),
      );
      final container = ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
      await pumpFrames(tester);
      container.listen(nativeRawContributionsProvider, (_, _) {});
      await pumpFrames(tester);
      final surface = nativeSurfaceProvider(
        const NativeSurfaceKey(package: _pkg, id: 'usage', surface: NativeSurface.panel, live: false),
      );
      container.listen(surface, (_, _) {});
      await pumpFrames(tester);
      expect(container.read(surface).failure, failure);
      expect(bridge.reads, 1);
      if (failure == 'no-handler') {
        // A first catalog refresh can beat the actual handler registration.
        container.invalidate(nativeRawContributionsProvider);
        await pumpFrames(tester);
        expect(bridge.reads, 2);
        bridge.error = null;
        bridge.views['$_pkg/usage'] = const DshGoView(
          pkg: _pkg,
          id: 'usage',
          view: {'type': 'text', 'text': 'Ready'},
          rev: 'v1',
          bytes: 32,
        );
      }
      await tester.pump(const Duration(seconds: 2));
      await pumpFrames(tester);
      await tester.pump(const Duration(seconds: 10));
      expect(bridge.reads, switch (failure) {
        'no-handler' => 3,
        'plugin-error' => 1,
        _ => 2,
      });
      expect(container.read(surface).hasView, failure == 'no-handler');
      expect(container.read(nativePluginDiagnosticsProvider(_pkg)).issues.isEmpty, failure == 'no-handler');
    });
  }

  testWidgets('HostReady restores an offline view even when the bundle list stays the same', (tester) async {
    final bridge = _RecoveringBridge()
      ..raw = contributions([usagePlugin()])
      ..error = const DshTransportException('offline');
    addTearDown(() => unawaited(bridge.client.events.close()));
    await tester.pumpWidget(
      testApp(const Scaffold(), overrides: [...nativeOverrides(bridge), nativeStreamProvider.overrideWithValue(null)]),
    );
    final container = ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
    container.listen(nativeRawContributionsProvider, (_, _) {});
    await pumpFrames(tester);
    final surface = nativeSurfaceProvider(
      const NativeSurfaceKey(package: _pkg, id: 'usage', surface: NativeSurface.panel, live: false),
    );
    container.listen(surface, (_, _) {});
    await pumpFrames(tester);
    expect(container.read(surface).offline, isTrue);
    bridge.error = null;
    bridge.views['$_pkg/usage'] = const DshGoView(
      pkg: _pkg,
      id: 'usage',
      view: {'type': 'text', 'text': 'Ready'},
      rev: 'v1',
      bytes: 32,
    );
    bridge.client.events.add(const HostReadyEvent('again', '/home'));
    await pumpFrames(tester);
    expect(container.read(surface).hasView, isTrue);
    expect(container.read(surface).offline, isFalse);
    expect(bridge.reads, 2);
  });

  testWidgets('an ended strip retries without the stale revision and recovers only on data', (tester) async {
    final bridge = FakeBridge(contributions([usagePlugin()]));
    await tester.pumpWidget(testApp(const Scaffold(), overrides: nativeOverrides(bridge)));
    final container = ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
    container.listen(nativeCatalogObservationProvider, (_, _) {});
    const key = NativeSurfaceKey(package: _pkg, id: 'cost', surface: NativeSurface.composerStrip);
    final strip = nativeSurfaceProvider(key);
    container.listen(strip, (_, _) {});
    await pumpFrames(tester);
    final socket = bridge.socket;
    final sub = socket.subOf('cost')!['sub'];
    socket.push({'t': 'data', 'sub': sub, 'rev': 'x', 'data': 7});
    socket.push({'t': 'end', 'sub': sub, 'reason': 'no-handler'});
    await pumpFrames(tester);
    expect(container.read(strip).failure, 'no-handler');
    socket.push({'t': 'changed'});
    await pumpFrames(tester);
    final retry = socket.subOf('cost')!;
    expect(retry['sub'], isNot(sub));
    expect(retry['rev'], isNull);
    expect(container.read(nativePluginDiagnosticsProvider(_pkg)).issues.single.code, 'no-handler');
    socket.push({'t': 'data', 'sub': retry['sub'], 'rev': 'x', 'data': 8});
    await pumpFrames(tester);
    expect(container.read(strip).data, 8);
    expect(container.read(nativePluginDiagnosticsProvider(_pkg)).issues, isEmpty);
  });

  testWidgets('a lone strip can recover after missing its registration without a catalog observer', (tester) async {
    final bridge = FakeBridge(contributions([usagePlugin()]));
    await tester.pumpWidget(testApp(const Scaffold(), overrides: nativeOverrides(bridge)));
    final container = ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
    final strip = nativeSurfaceProvider(
      const NativeSurfaceKey(package: _pkg, id: 'cost', surface: NativeSurface.composerStrip),
    );
    container.listen(strip, (_, _) {});
    await pumpFrames(tester);
    void missing() {
      final socket = bridge.socket;
      socket.push({'t': 'end', 'sub': socket.subOf('cost')!['sub'], 'reason': 'no-handler'});
    }

    missing();
    await pumpFrames(tester);
    expect(container.read(strip).failure, 'no-handler');
    final before = bridge.sockets.length;
    await tester.pump(const Duration(seconds: 2));
    await pumpFrames(tester);
    expect(bridge.sockets.length, before + 1);
    missing();
    await pumpFrames(tester);
    await tester.pump(const Duration(seconds: 3));
    await pumpFrames(tester);
    expect(bridge.sockets.length, before + 1, reason: 'No repeated polling while a handler stays absent.');
    expect(container.read(strip).failure, 'no-handler');
    container.read(strip.notifier).refresh();
    await pumpFrames(tester);
    final socket = bridge.socket;
    socket.push({'t': 'data', 'sub': socket.subOf('cost')!['sub'], 'rev': 'new', 'data': 9});
    await pumpFrames(tester);
    expect(container.read(strip).data, 9);
    expect(container.read(nativePluginDiagnosticsProvider(_pkg)).issues, isEmpty);
  });

  testWidgets('a superseded catalog read cannot poison the next conditional request', (tester) async {
    final bridge = _DelayedBridge();
    await tester.pumpWidget(testApp(const Scaffold(), overrides: nativeOverrides(bridge)));
    final container = ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
    container.listen(nativeRawContributionsProvider, (_, _) {});
    await pumpFrames(tester);
    final stale = Completer<DshGoContributions>();
    bridge.pending = stale;
    container.invalidate(nativeRawContributionsProvider);
    await tester.pump();
    bridge.pending = null;
    final latest = contributions([usagePlugin()], rev: 'r2');
    bridge.raw = latest;
    container.invalidate(nativeRawContributionsProvider);
    await pumpFrames(tester);
    stale.complete(contributions([]));
    await tester.pump();
    container.invalidate(nativeRawContributionsProvider);
    await pumpFrames(tester);
    expect(bridge.lastPrevious, same(latest));
  });
}

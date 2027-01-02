import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/safe_mode/engine_failure_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import 'support.dart';

RuntimeStatus _launchError({
  bool maintenance = false,
  String? installed = 'r17',
  String? error,
  RuntimePhase phase = RuntimePhase.error,
}) => RuntimeStatus(
  phase: phase,
  installedVersion: installed,
  bundledVersion: 'r17',
  rootMaintenanceEnabled: maintenance,
  error: error,
  mode: EngineMode.safe,
  failure: RuntimeFailure(
    at: failedAt,
    kind: FailureKind.launchFailed,
    exitCode: 126,
    safeMode: true,
    summary: '/bin/sh: 1: exec: /usr/local/bin/dsh: Permission denied',
  ),
);

class _RepairBridge extends FakeBridge {
  final updates = StreamController<RuntimeEvent>.broadcast();
  final installDone = Completer<void>();
  RuntimeStatus current = _launchError();

  @override
  Stream<RuntimeEvent> get events => updates.stream;
  @override
  Future<RuntimeStatus> status() async => current;
  @override
  Future<RuntimeLogSnapshot> logSnapshot({int lines = 300}) async => const RuntimeLogSnapshot([], 0);

  void emit(RuntimeStatus next) {
    current = next;
    updates.add(RuntimeStatusEvent(next));
  }

  @override
  Future<void> install({bool dropKept = false}) {
    calls.add('install:$dropKept');
    emit(const RuntimeStatus(phase: RuntimePhase.installing));
    return installDone.future;
  }

  @override
  Future<void> start({
    Map<String, String> env = const {},
    bool phoneStorage = false,
    EngineMode? mode,
    bool visualReplies = true,
  }) async => calls.add('start:$mode');
}

Future<_RepairBridge> _mount(WidgetTester tester, {String os = 'android'}) async {
  usePhoneSurface(tester);
  final bridge = _RepairBridge();
  addTearDown(bridge.updates.close);
  await tester.pumpWidget(
    goldenApp(
      brightness: Brightness.light,
      overrides: [
        operatingSystemProvider.overrideWithValue(os),
        runtimeBridgeProvider.overrideWithValue(bridge),
        settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
      ],
      home: const Scaffold(body: SingleChildScrollView(child: EngineFailureCard())),
    ),
  );
  await tester.pump();
  await tester.pump();
  return bridge;
}

Finder get _repair => find.widgetWithText(OutlinedButton, appL10n.phoneFailureReinstallEngine);

Future<void> _choose(WidgetTester tester, {bool confirm = true}) async {
  await tester.tap(_repair);
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump(const Duration(milliseconds: 300));
  expect(find.text(appL10n.phoneFailureReinstallEngineBody), findsOneWidget);
  await tester.tap(
    confirm ? find.widgetWithText(FilledButton, appL10n.phoneFailureReinstallEngineStart) : find.text(appL10n.commonCancel),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  setUp(() {
    AppLocale.use(AppLocale.zhCN);
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('same-version repair is optional and waits for a successful install before starting', (tester) async {
    final bridge = await _mount(tester);
    await _choose(tester, confirm: false);
    expect(bridge.calls, isEmpty);
    await _choose(tester);
    expect(bridge.calls, ['install:false']);
    expect(_repair, findsNothing);
    // Native completion can precede the event channel's installed snapshot.
    bridge.current = const RuntimeStatus(phase: RuntimePhase.installed, mode: EngineMode.safe);
    bridge.installDone.complete();
    await tester.pump();
    expect(bridge.calls, ['install:false', 'start:null']);
    bridge.emit(bridge.current);
    await tester.pump();
    expect(bridge.calls, hasLength(2));
  });

  for (final (reason, message) in [
    ('running', () => appL10n.phoneRuntimeUpgradeRunning),
    ('observation_failed', () => appL10n.phoneRuntimeUpgradeObservationFailed),
  ]) {
    testWidgets('failed repair ($reason) keeps the error and retry without starting or resetting', (tester) async {
      final bridge = await _mount(tester);
      await _choose(tester);
      final code = 'runtime_upgrade_blocked:$reason';
      bridge.emit(_launchError(error: 'install failed: $code'));
      bridge.installDone.completeError(PlatformException(code: 'install_failed', message: code));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(message()), findsWidgets);
      expect(_repair, findsOneWidget);
      expect(bridge.calls, ['install:false']);
    });
  }

  testWidgets('repair is limited to a current Android install after a launch failure', (tester) async {
    final bridge = await _mount(tester);
    expect(_repair, findsOneWidget);
    for (final status in [
      _launchError(installed: null),
      _launchError(installed: 'old'),
      _launchError(maintenance: true),
      _launchError(phase: RuntimePhase.installed),
      failedStatus(),
    ]) {
      bridge.emit(status);
      await tester.pump();
      await tester.pump();
      expect(_repair, findsNothing);
    }
    expect(bridge.calls, isNot(contains('install:false')));
  });

  testWidgets('maintenance acquired while confirming the repair prevents installation', (tester) async {
    final bridge = await _mount(tester);
    await tester.tap(_repair);
    await tester.pump();
    bridge.emit(_launchError(maintenance: true));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.widgetWithText(FilledButton, appL10n.phoneFailureReinstallEngineStart));
    await tester.pump();
    expect(bridge.calls, isEmpty);
  });

  testWidgets('HarmonyOS does not expose the Android engine repair', (tester) async {
    await _mount(tester, os: 'ohos');
    expect(_repair, findsNothing);
  });
}

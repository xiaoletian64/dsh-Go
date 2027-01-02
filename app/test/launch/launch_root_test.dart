// 启动画面 at the app root: RootGate says "ready" the frame its first page is up (no waiting
// for the engine), and the layer over the app comes and goes without the page under it losing
// its state.

import 'dart:async';

import 'package:dsh_app/app.dart';
import 'package:dsh_app/launch/custom_launch.dart';
import 'package:dsh_app/launch/launch_state.dart';
import 'package:dsh_app/launch/launch_video.dart';
import 'package:dsh_app/launch/whale_motion.dart';
import 'package:dsh_app/launch/startup_trace.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/onboarding_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/launch/launch_overlay.dart';
import 'package:dsh_app/ui/shell/root_gate.dart';
import 'package:dsh_app/ui/theme/theme_reveal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../safe_mode/support.dart';
import '../shell/golden_harness.dart';
import 'support.dart';

class _DelayedStatus extends FakeBridge {
  _DelayedStatus() : super(log: const []);

  final first = Completer<RuntimeStatus>();
  int queries = 0;

  @override
  Future<RuntimeStatus> status() async {
    if (++queries == 1) return first.future;
    return const RuntimeStatus(phase: RuntimePhase.installed, bundledVersion: 'r1', installedVersion: 'r1');
  }
}

class _PendingSettings extends FakeSettings {
  _PendingSettings() : super(const AppSettings());

  void finish() => state = const AppSettings(loaded: true, apiKey: 'key', autoStartLocal: false);
}

class _Counter extends StatefulWidget {
  const _Counter();

  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  int taps = 0;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: TextButton(onPressed: () => setState(() => taps++), child: Text('taps $taps')),
    ),
  );
}

/// Builds the app root again a moment later, as a provider changing does.
Future<void> _rebuildRoot(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 100));
  tester.element(find.byType(DshApp)).markNeedsBuild();
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() => LaunchController.active.value = null);

  testWidgets('RootGate: ready as soon as home is up, with the engine still starting', (tester) async {
    final channel = FakeLaunchChannel();
    final c = LaunchController(snapshot: snapshotFor(), channel: channel);
    LaunchController.active.value = c;
    final runtime = RecordingRuntime(
      const LocalRuntimeState(
        loaded: true,
        status: RuntimeStatus(phase: RuntimePhase.installed, bundledVersion: 'r1', installedVersion: 'r1'),
      ),
    );
    usePhoneSurface(tester);
    await tester.pumpWidget(
      goldenApp(
        home: const RootGate(home: Scaffold(body: Text('home'))),
        brightness: Brightness.light,
        overrides: [
          localRuntimeProvider.overrideWith(() => runtime),
          settingsProvider.overrideWith(
            () => FakeSettings(const AppSettings(loaded: true, apiKey: 'key', autoStartLocal: true)),
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(channel.marks, contains('ready'));
    // The engine was asked to start, and nobody waited for it.
    expect(runtime.starts, ['start']);
    await tester.pump(const Duration(seconds: 1));
  });

  for (final system in ['android', 'ohos']) {
    testWidgets('an unanswered $system status can be read again from the launch screen', (tester) async {
      usePhone(tester);
      final bridge = _DelayedStatus();
      final launch = LaunchController(
        snapshot: snapshotFor(sdk: 30, systemSplash: false, coldEngine: true, motionAfterReady: system == 'ohos'),
        channel: FakeLaunchChannel(),
      );
      LaunchController.active.value = launch;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            operatingSystemProvider.overrideWithValue(system),
            localConnectionProvider.overrideWith(FakeConnection.new),
            onboardingPrefsProvider.overrideWith(FakeOnboardingPrefs.new),
            runtimeBridgeProvider.overrideWithValue(bridge),
            settingsProvider.overrideWith(
              () => FakeSettings(const AppSettings(loaded: true, apiKey: 'key', autoStartLocal: false)),
            ),
          ],
          child: const DshApp(
            home: RootGate(home: Scaffold(body: Text('home'))),
          ),
        ),
      );
      final retry = find.byKey(const ValueKey('launch-refresh-status'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(retry, findsNothing);
      if (system == 'ohos') await tester.pump(LaunchController.readyCap);
      launch.motionDone();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(LaunchController.active.value, isNull);
      expect(bridge.queries, 1);
      expect(retry.hitTestable(), findsOneWidget);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(bridge.queries, 2);
      expect(find.text('home'), findsOneWidget);
      final container = ProviderScope.containerOf(tester.element(find.byType(RootGate)), listen: false);
      bridge.first.completeError(MissingPluginException());
      await tester.pump();
      final runtime = container.read(localRuntimeProvider);
      expect(runtime.available, isTrue);
      expect(runtime.status.phase, RuntimePhase.installed);
    });
  }

  for (final statusAvailable in [false, true]) {
    testWidgets('#2305 Android reveals a slow settings read after the animation (initial status: $statusAvailable)', (
      tester,
    ) async {
      usePhone(tester);
      final settings = _PendingSettings();
      const installed = LocalRuntimeState(
        loaded: true,
        status: RuntimeStatus(phase: RuntimePhase.installed, bundledVersion: 'r1', installedVersion: 'r1'),
      );
      final runtime = RecordingRuntime(statusAvailable ? installed : const LocalRuntimeState());
      final launch = LaunchController(
        snapshot: snapshotFor(sdk: 30, systemSplash: false, coldEngine: true),
        channel: FakeLaunchChannel(),
      );
      LaunchController.active.value = launch;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            operatingSystemProvider.overrideWithValue('android'),
            localConnectionProvider.overrideWith(FakeConnection.new),
            onboardingPrefsProvider.overrideWith(FakeOnboardingPrefs.new),
            localRuntimeProvider.overrideWith(() => runtime),
            settingsProvider.overrideWith(() => settings),
          ],
          child: const DshApp(
            home: RootGate(home: Scaffold(body: Text('home'))),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      if (!statusAvailable) runtime.emit(installed);
      await tester.pump();
      expect(find.textContaining('正在读取设置'), findsNothing);
      launch.motionDone();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(LaunchController.active.value, isNull);
      expect(find.textContaining('正在读取设置'), findsOneWidget);
      expect(find.byKey(const ValueKey('launch-refresh-status')), findsNothing);
      expect(find.text('home'), findsNothing);
      settings.finish();
      await tester.pumpAndSettle();
      expect(find.text('home'), findsOneWidget);
      expect(find.textContaining('正在读取设置'), findsNothing);
      expect(runtime.starts, isEmpty);
    });
  }

  testWidgets('HarmonyOS finishing a reset keeps the progress message without offering a reread', (tester) async {
    usePhone(tester);
    final runtime = RecordingRuntime(
      const LocalRuntimeState(progress: RuntimeProgressEvent(step: 'install', done: 1, total: 3)),
    );
    await tester.pumpWidget(
      goldenApp(
        home: const RootGate(home: Scaffold(body: Text('home'))),
        brightness: Brightness.light,
        overrides: [
          operatingSystemProvider.overrideWithValue('ohos'),
          localRuntimeProvider.overrideWith(() => runtime),
          settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true, apiKey: 'key'))),
        ],
      ),
    );
    await tester.pump(const Duration(seconds: 5));
    expect(find.byKey(const ValueKey('launch-refresh-status')), findsNothing);
    expect(find.text('正在完成重置'), findsOneWidget);
    expect(find.textContaining('正在读取设置'), findsNothing);
    expect(find.text('home'), findsNothing);
    expect(runtime.starts, isEmpty);
  });

  testWidgets('HarmonyOS explains a stalled settings read and still waits for the actual preferences', (tester) async {
    usePhone(tester);
    final settings = _PendingSettings();
    final runtime = RecordingRuntime(
      const LocalRuntimeState(
        loaded: true,
        status: RuntimeStatus(phase: RuntimePhase.installed, bundledVersion: 'r1', installedVersion: 'r1'),
      ),
    );
    await tester.pumpWidget(
      goldenApp(
        home: const RootGate(home: Scaffold(body: Text('home'))),
        brightness: Brightness.light,
        overrides: [
          operatingSystemProvider.overrideWithValue('ohos'),
          localRuntimeProvider.overrideWith(() => runtime),
          settingsProvider.overrideWith(() => settings),
        ],
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(find.textContaining('正在读取设置'), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    expect(find.textContaining('正在读取设置'), findsOneWidget);
    expect(find.byKey(const ValueKey('launch-refresh-status')), findsNothing);
    expect(find.text('home'), findsNothing);
    settings.finish();
    await tester.pumpAndSettle();
    expect(find.text('home'), findsOneWidget);
    expect(find.textContaining('正在读取设置'), findsNothing);
    expect(runtime.starts, isEmpty);
  });

  // Riverpod stops a consumer under a TickerMode that is off from hearing its providers: the app
  // under the launch screen was under one (#2286), so RootGate never saw the engine's state arrive,
  // never said it was ready, and the launch screen waited for a tap after the whale.
  testWidgets('RootGate under the launch screen: the state it waits for comes mid-motion, the layer goes', (
    tester,
  ) async {
    usePhone(tester);
    final channel = FakeLaunchChannel();
    final c = LaunchController(snapshot: snapshotFor(sdk: 30, systemSplash: false, coldEngine: true), channel: channel);
    LaunchController.active.value = c;
    final runtime = RecordingRuntime(const LocalRuntimeState());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          localConnectionProvider.overrideWith(FakeConnection.new),
          onboardingPrefsProvider.overrideWith(FakeOnboardingPrefs.new),
          localRuntimeProvider.overrideWith(() => runtime),
          settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true, apiKey: 'key'))),
        ],
        child: const DshApp(
          home: RootGate(home: Scaffold(body: Text('home'))),
        ),
      ),
    );
    await tester.pump();
    expect(c.phase, LaunchPhase.playing);
    await tester.pump(const Duration(milliseconds: 600));
    expect(channel.marks, isNot(contains('ready')));
    runtime.emit(
      const LocalRuntimeState(
        loaded: true,
        status: RuntimeStatus(phase: RuntimePhase.installed, bundledVersion: 'r1', installedVersion: 'r1'),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(channel.marks, contains('ready'));
    for (var t = 600; t < WhaleMotion.total.inMilliseconds + 700; t += 20) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(LaunchController.active.value, isNull);
    expect(find.text('home'), findsOneWidget);
  });

  group('the startup watch on iOS', () {
    late List<String> said;
    final ios = TargetPlatformVariant.only(TargetPlatform.iOS);

    Widget gate(AppSettings settings) => goldenApp(
      home: const RootGate(home: Scaffold(body: Text('home'))),
      brightness: Brightness.light,
      overrides: [
        localRuntimeProvider.overrideWith(
          () => RecordingRuntime(
            const LocalRuntimeState(
              loaded: true,
              status: RuntimeStatus(phase: RuntimePhase.installed, bundledVersion: 'r1', installedVersion: 'r1'),
            ),
          ),
        ),
        settingsProvider.overrideWith(() => FakeSettings(settings)),
      ],
    );

    setUp(() {
      said = [];
      StartupTrace.reset();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dsh/startup'),
        (call) async {
          said.add('${call.method}:${call.arguments}');
          return null;
        },
      );
    });

    testWidgets('no launch screen: stands down when the first page is up', (tester) async {
      usePhoneSurface(tester);
      await tester.pumpWidget(gate(const AppSettings(loaded: true, apiKey: 'key')));
      await tester.pump();
      await tester.pump();
      expect(said, containsAllInOrder(['mark:first page', 'finished:null']));
      await tester.pump(const Duration(seconds: 1));
    }, variant: ios);

    testWidgets('says what the first page is waiting for, and stays', (tester) async {
      usePhoneSurface(tester);
      await tester.pumpWidget(gate(const AppSettings(apiKey: 'key')));
      await tester.pump();
      await tester.pump();
      expect(said.any((s) => s.contains('waiting: settings false')), isTrue);
      expect(said, isNot(contains('finished:null')));
      await tester.pump(const Duration(seconds: 1));
    }, variant: ios);

    testWidgets('a launch screen over it: stays until that has gone', (tester) async {
      usePhoneSurface(tester);
      final c = LaunchController(snapshot: snapshotFor(), channel: FakeLaunchChannel());
      LaunchController.active.value = c;
      await tester.pumpWidget(gate(const AppSettings(loaded: true, apiKey: 'key')));
      await tester.pump();
      await tester.pump();
      expect(said, contains('mark:first page'));
      expect(said, isNot(contains('finished:null')));
      c.gone();
      await tester.pump();
      expect(said, contains('finished:null'));
      await tester.pump(const Duration(seconds: 1));
    }, variant: ios);

    for (final pageFirst in [true, false]) {
      testWidgets('a long launch clip needs a real frame and a ready page (page first: $pageFirst)', (tester) async {
        usePhoneSurface(tester);
        const video = MethodChannel('dsh/launch_clip');
        final messenger = tester.binding.defaultBinaryMessenger;
        final calls = <String>[];
        messenger.setMockMethodCallHandler(video, (call) async {
          calls.add(call.method);
          return call.method == 'open' ? {'texture': 42} : null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(video, null));
        final c = LaunchController(
          snapshot: snapshotFor(systemSplash: false),
          channel: FakeLaunchChannel(),
          custom: const CustomLaunch(
            kind: LaunchMediaKind.video,
            path: '/clip.mp4',
            poster: 'android/app/src/main/res/mipmap-mdpi/ic_launcher.png',
            width: 90,
            height: 160,
            durationMs: 30000,
          ),
        );
        await tester.runAsync(() async {
          await c.openMedia(const Size(390, 844));
          await Future<void>.delayed(Duration.zero);
        });
        final clip = c.media! as LaunchClip;
        await tester.pumpWidget(launchApp(c));
        await tester.pump();
        expect(calls, contains('play'));
        expect(find.byType(Texture), findsNothing);
        if (pageFirst) {
          c.ready();
        } else {
          clip.clipShowing();
        }
        await tester.pump();
        expect(said, isNot(contains('finished:null')));
        if (pageFirst) {
          clip.clipShowing();
        } else {
          c.ready();
        }
        await tester.pump();
        expect(said, ['finished:null']);
        await tester.pump(const Duration(seconds: 16));
        expect(c.phase, LaunchPhase.playing);
        expect(find.byType(Texture), findsOneWidget);
        clip.clipDone();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(c.phase, LaunchPhase.gone);
        expect(said, ['finished:null']);
      }, variant: ios);
    }

    testWidgets('tapped away before the first page: still watching until that comes', (tester) async {
      usePhoneSurface(tester);
      final c = LaunchController(snapshot: snapshotFor(), channel: FakeLaunchChannel());
      LaunchController.active.value = c;
      c.gone();
      await tester.pump();
      expect(said, isNot(contains('finished:null')));
      await tester.pumpWidget(gate(const AppSettings(loaded: true, apiKey: 'key')));
      await tester.pump();
      await tester.pump();
      expect(said, contains('finished:null'));
      await tester.pump(const Duration(seconds: 1));
    }, variant: ios);
  });

  testWidgets('the app root notes when this phone\'s engine is running; the whale plays on', (tester) async {
    usePhone(tester);
    final channel = FakeLaunchChannel();
    final c = LaunchController(snapshot: snapshotFor(sdk: 30, systemSplash: false, coldEngine: true), channel: channel);
    LaunchController.active.value = c;
    final runtime = RecordingRuntime(
      const LocalRuntimeState(
        loaded: true,
        status: RuntimeStatus(phase: RuntimePhase.starting, bundledVersion: 'r1', installedVersion: 'r1'),
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
          localRuntimeProvider.overrideWith(() => runtime),
        ],
        child: const DshApp(home: _Counter()),
      ),
    );
    await tester.pump();
    c.ready();
    await tester.pump(const Duration(milliseconds: 300));
    expect(c.phase, LaunchPhase.playing);
    runtime.emit(
      const LocalRuntimeState(
        loaded: true,
        status: RuntimeStatus(phase: RuntimePhase.running, bundledVersion: 'r1', installedVersion: 'r1'),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(channel.marks, contains('engine'));
    expect(c.phase, LaunchPhase.playing);
    for (var t = 0; t < WhaleMotion.total.inMilliseconds + 400; t += 20) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pump();
    expect(LaunchController.active.value, isNull);
  });

  // iOS: `coldEngine` is true whenever the engine is bundled, and on a first run nothing starts it.
  testWidgets('a cold start with no engine coming: the layer still goes', (tester) async {
    usePhone(tester);
    final c = LaunchController(
      snapshot: snapshotFor(sdk: 26, systemSplash: false, coldEngine: true, systemIcon: false),
      channel: FakeLaunchChannel(),
    );
    LaunchController.active.value = c;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true)))],
        child: const DshApp(home: _Counter()),
      ),
    );
    await tester.pump();
    c.ready();
    // Providers settling at launch build the root again, mid-motion.
    await _rebuildRoot(tester);
    await _rebuildRoot(tester);
    for (var t = 0; t < WhaleMotion.total.inMilliseconds + 700; t += 20) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(LaunchController.active.value, isNull);
  });

  // MaterialApp builds Theme for AnimationStyle.noAnimation and AnimatedTheme for anything else:
  // what the app's builder holds has to survive that swap, as the navigator does.
  testWidgets('the theme cross-fade coming on or off keeps the layers over the navigator', (tester) async {
    usePhone(tester);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true)))],
        child: const DshApp(home: _Counter()),
      ),
    );
    final first = tester.state(find.byType(ThemeRevealHost));
    // Long enough for the stored appearance to arrive and the cross-fade to come on.
    for (var i = 0; i < 10; i++) {
      await _rebuildRoot(tester);
    }
    final settled = tester.state(find.byType(ThemeRevealHost));
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.state(find.byType(ThemeRevealHost)), same(settled));
    expect(settled, same(first));
  });

  testWidgets('the app root: the layer over everything, then gone; the page keeps its state', (tester) async {
    usePhone(tester);
    final c = LaunchController(snapshot: snapshotFor(sdk: 30, systemSplash: false), channel: FakeLaunchChannel());
    LaunchController.active.value = c;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true)))],
        child: const DshApp(home: _Counter()),
      ),
    );
    await tester.pump();
    expect(find.byType(LaunchOverlay), findsOneWidget);
    expect(c.phase, LaunchPhase.playing);
    // The page is there but not painted under it. A tap skips the launch screen, and doesn't
    // reach the page.
    expect(find.text('taps 0'), findsNothing);
    expect(find.text('taps 0', skipOffstage: false), findsOneWidget);
    await tester.tap(find.byKey(LaunchOverlay.skipKey));
    await tester.pump();
    expect(find.text('taps 0'), findsOneWidget);
    expect(c.phase, LaunchPhase.leaving);
    c.ready();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(c.phase, LaunchPhase.gone);
    expect(find.byType(LaunchOverlay), findsNothing);
    expect(LaunchController.active.value, isNull);
    await tester.tap(find.text('taps 0'));
    await tester.pump();
    expect(find.text('taps 1'), findsOneWidget);
  });
}

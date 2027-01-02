import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/performance/performance_state.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/settings/performance_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import '../safe_mode/support.dart' show RecordingRuntime;

void main() {
  Widget androidSettings({bool remoteOnly = false}) => testApp(
    const PerformancePage(),
    overrides: [
      operatingSystemProvider.overrideWithValue('android'),
      localRuntimeProvider.overrideWithBuild(
        (ref, notifier) => LocalRuntimeState(
          loaded: true,
          status: RuntimeStatus(phase: RuntimePhase.notInstalled, remoteOnly: remoteOnly),
        ),
      ),
    ],
  );

  const channel = MethodChannel('dsh/app');
  const idle = ChatState(loading: false);
  const busy = ChatState(loading: false, running: true);

  Future<({ChatHarness chat, List<bool> requests})> mount(
    WidgetTester tester, {
    bool enabled = false,
    String platform = 'android',
  }) async {
    SharedPreferences.setMockInitialValues({if (enabled) 'performance.keep_screen_on': true});
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    usePhoneView(tester);
    mockClipboard(tester);
    final chat = ChatHarness(session: 'task', extra: [operatingSystemProvider.overrideWithValue(platform)]);
    final requests = <bool>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setTaskScreenOn') requests.add(call.arguments['on'] as bool);
      return null;
    });
    addTearDown(() async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpFrames(tester);
      messenger.setMockMethodCallHandler(channel, null);
    });
    await tester.pumpWidget(testApp(const ChatScreen(), overrides: chat.overrides));
    await pumpFrames(tester);
    final scope = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
    expect(scope.read(performancePrefsProvider).keepScreenOn, enabled);
    return (chat: chat, requests: requests);
  }

  testWidgets('#1123 only a visible, running Android chat opts into keeping the screen on', (tester) async {
    final rig = await mount(tester, enabled: true);
    expect(rig.requests, isEmpty);
    final chat = rig.chat.controllers['task']!;
    chat.emit(busy);
    await pumpFrames(tester);
    expect(rig.requests, [true]);

    final navigator = Navigator.of(tester.element(find.byType(ChatScreen)));
    unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold())));
    await pumpFrames(tester);
    expect(rig.requests, [true, false]);
    navigator.pop();
    await pumpFrames(tester);
    expect(rig.requests, [true, false, true]);

    for (final phase in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      tester.binding.handleAppLifecycleStateChanged(phase);
    }
    await tester.pump();
    expect(rig.requests, [true, false, true, false]);
    for (final phase in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(phase);
    }
    await pumpFrames(tester);
    expect(rig.requests.last, isTrue);

    chat.emit(idle);
    await pumpFrames(tester);
    expect(rig.requests.last, isFalse);
    chat.emit(busy);
    await pumpFrames(tester);
    expect(rig.requests.last, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpFrames(tester);
    expect(rig.requests.last, isFalse);
  });

  testWidgets('#1123 stacked chat pages share a request until the option is switched off', (tester) async {
    final rig = await mount(tester, enabled: true);
    final context = tester.element(find.byType(ChatScreen));
    final prefs = ProviderScope.containerOf(context).read(performancePrefsProvider.notifier);
    rig.chat.controllers['task']!.emit(busy);
    await pumpFrames(tester);
    final navigator = Navigator.of(context);
    unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => const ChatScreen())));
    await pumpFrames(tester);
    expect(rig.requests.last, isTrue);
    navigator.pop();
    await pumpFrames(tester);
    expect(rig.requests.last, isTrue);
    await prefs.setKeepScreenOn(false);
    await pumpFrames(tester);
    expect(rig.requests.last, isFalse);
  });

  for (final platform in ['android', 'ios', 'ohos', 'linux']) {
    testWidgets('#1123 $platform never forces the display on without an Android opt-in', (tester) async {
      final rig = await mount(tester, enabled: platform != 'android', platform: platform);
      rig.chat.controllers['task']!.emit(busy);
      await pumpFrames(tester);
      expect(rig.requests, isEmpty);
    });
  }

  testWidgets('slow connections are opt-in and persist across a preference reload', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(androidSettings());
    await pumpFrames(tester);
    final scope = ProviderScope.containerOf(tester.element(find.byType(PerformancePage)));
    expect(scope.read(performancePrefsProvider).slowConnect, isFalse);
    final tile = find.byKey(const ValueKey('performance-slow-connect'));
    await tester.scrollUntilVisible(tile, 200, scrollable: find.byType(Scrollable).first);
    await Scrollable.ensureVisible(tester.element(tile), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(tile);
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('performance.slow_connect'), isTrue);
    scope.invalidate(performancePrefsProvider);
    await scope.read(performancePrefsProvider.notifier).ready;
    expect(scope.read(performancePrefsProvider).slowConnect, isTrue);
    await scope.read(performancePrefsProvider.notifier).setSlowConnect(false);
    expect(prefs.getBool('performance.slow_connect'), isFalse);
  });

  testWidgets('#4462 a remote-only build has no local heap to tune', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(androidSettings(remoteOnly: true));
    await pumpFrames(tester);
    final tile = find.byKey(const ValueKey('performance-keep-screen-on'));
    await tester.scrollUntilVisible(tile, 200, scrollable: find.byType(Scrollable).first);
    expect(tile, findsOneWidget);
    expect(find.byKey(const ValueKey('performance-engine-heap-cap')), findsNothing);
  });

  testWidgets('#4462 Android heap limit survives a reload and an effects reset', (tester) async {
    SharedPreferences.setMockInitialValues({'performance.engine_heap_cap': 'legacy'});
    await tester.pumpWidget(androidSettings());
    await pumpFrames(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(PerformancePage)));
    expect(container.read(performancePrefsProvider).engineHeapCap, EngineHeapCap.auto);
    final tile = find.byKey(const ValueKey('performance-engine-heap-cap'));
    await tester.scrollUntilVisible(tile, 200, scrollable: find.byType(Scrollable).first);
    await Scrollable.ensureVisible(tester.element(tile), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: tile, matching: find.text('1024')));
    await tester.pumpAndSettle();
    await container.read(performancePrefsProvider.notifier).resetEffects();
    expect((await SharedPreferences.getInstance()).getString('performance.engine_heap_cap'), 'mib1024');
    container.invalidate(performancePrefsProvider);
    await container.read(performancePrefsProvider.notifier).ready;
    expect(container.read(performancePrefsProvider).engineHeapCap, EngineHeapCap.mib1024);
  });

  testWidgets('#4462 release reuses the local stop confirmation and leaves the engine off', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final runtime = RecordingRuntime(
      const LocalRuntimeState(loaded: true, status: RuntimeStatus(phase: RuntimePhase.running)),
    );
    await tester.pumpWidget(
      testApp(
        const PerformancePage(),
        overrides: [
          operatingSystemProvider.overrideWithValue('android'),
          localRuntimeProvider.overrideWith(() => runtime),
        ],
      ),
    );
    await pumpFrames(tester);
    final release = find.text(appL10n.diagnosticsReleaseEngine);
    await tester.scrollUntilVisible(release, 200, scrollable: find.byType(Scrollable).first);
    await Scrollable.ensureVisible(tester.element(release), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(release);
    await tester.pumpAndSettle();
    await tester.tap(find.text(appL10n.commonCancel));
    await tester.pumpAndSettle();
    expect(runtime.stops, 0);
    await tester.tap(release);
    await tester.pumpAndSettle();
    await tester.tap(find.text(appL10n.commonStop));
    await tester.pumpAndSettle();
    expect(runtime.stops, 1);
    expect(runtime.starts, isEmpty);
    expect(release, findsNothing);
  });

  testWidgets('#1123 Android can enable the setting and keep it when resetting effects', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(androidSettings());
    await pumpFrames(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(PerformancePage)));
    final tile = find.byKey(const ValueKey('performance-keep-screen-on'));
    await tester.scrollUntilVisible(tile, 200, scrollable: find.byType(Scrollable).first);
    await Scrollable.ensureVisible(tester.element(tile), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(tile);
    await tester.pumpAndSettle();
    await container.read(performancePrefsProvider.notifier).resetEffects();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('performance.keep_screen_on'), isTrue);
  });
}

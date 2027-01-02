// Real runtime controller, event parsing and outgoing calls. Only the platform channels are fake.
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/ui/common/confirm_dialog.dart';
import 'package:dsh_app/ui/engine/engine_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart';

void main() {
  const methods = MethodChannel('test/runtime-control');
  const events = EventChannel('test/runtime-events');
  late MockStreamHandlerEventSink sink;
  late List<String> commands;

  void phase(String value) => sink.success({
    'type': 'status',
    'status': {'phase': value},
  });

  Future<void> tick(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> mount(WidgetTester tester, {String os = 'android'}) async {
    commands = [];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(methods, (call) async {
      switch (call.method) {
        case 'getStatus':
          return {'phase': 'starting'};
        case 'getLogSnapshot':
          return {'entries': [], 'throughSeq': 0};
        default:
          commands.add(call.method);
          return null;
      }
    });
    messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(
        onListen: (_, listener) {
          sink = listener;
        },
      ),
    );
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        overrides: [
          operatingSystemProvider.overrideWithValue(os),
          runtimeBridgeProvider.overrideWithValue(RuntimeBridge(methods: methods, events: events)),
        ],
        home: Consumer(
          builder: (_, ref, _) => Scaffold(body: EngineActions(phase: ref.watch(localRuntimeProvider).status.phase)),
        ),
      ),
    );
    await tick(tester);
  }

  Finder stopAction() => find.descendant(of: find.byType(EngineActions), matching: find.text(appL10n.commonStop));
  Finder confirmStop() => find.widgetWithText(FilledButton, appL10n.commonStop);

  testWidgets('a stalled Android launch can be stopped explicitly without another start', (tester) async {
    await mount(tester);
    await tester.tap(stopAction());
    await tick(tester);
    expect(confirmStop(), findsOneWidget);
    await tester.tap(find.text(appL10n.commonCancel));
    await tick(tester);
    expect(commands, isEmpty);
    await tester.tap(stopAction());
    await tick(tester);
    await tester.tap(confirmStop());
    await tick(tester);
    expect(commands, ['stop']);
    phase('stopping');
    await tick(tester);
    phase('installed');
    await tick(tester);
    expect(commands, ['stop']);
  });

  testWidgets('a pending launch confirmation cannot stop an unrelated phase', (tester) async {
    await mount(tester);
    await tester.tap(stopAction());
    await tick(tester);
    expect(confirmStop(), findsOneWidget);
    phase('stopping');
    await tick(tester);
    await tester.tap(confirmStop());
    await tick(tester);
    expect(commands, isEmpty);
  });

  for (final (os, value) in [
    ('android', 'installing'),
    ('android', 'stopping'),
    ('ios', 'starting'),
    ('ohos', 'starting'),
  ]) {
    testWidgets('launch cancellation stays unavailable while $os is $value', (tester) async {
      await mount(tester, os: os);
      phase(value);
      await tick(tester);
      await tester.tap(stopAction());
      await tick(tester);
      expect(find.byType(ConfirmDialog), findsNothing);
      expect(commands, isEmpty);
    });
  }
}

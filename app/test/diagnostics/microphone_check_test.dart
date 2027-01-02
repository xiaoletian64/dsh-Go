import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/notify_state.dart';
import 'package:dsh_app/state/voice_state.dart';
import 'package:dsh_app/ui/settings/microphone_check.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart';

void main() {
  const channel = MethodChannel('dsh/voice');
  late List<String> calls;
  late Completer<String> permission;
  late Completer<Map<String, Object?>> report;

  Future<void> open(WidgetTester tester) async {
    calls = [];
    permission = Completer<String>();
    report = Completer<Map<String, Object?>>();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'requestPermission' => await permission.future,
        'checkMicrophone' => await report.future,
        'cancelMicrophoneCheck' || 'openSettings' => null,
        _ => fail('unexpected platform call ${call.method}'),
      };
    });
    await tester.pumpWidget(
      goldenApp(
        home: const Scaffold(body: SingleChildScrollView(child: MicrophoneCheckSection())),
        brightness: Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
  }

  Future<void> tap(WidgetTester tester) async {
    await tester.tap(find.text(appL10n.voiceMicCheck));
    await tester.pumpAndSettle();
  }

  for (final (received, nonzero) in [(false, false), (true, false), (true, true)]) {
    testWidgets('reports input rate, received=$received, nonzero=$nonzero, no dictation', (tester) async {
      await open(tester);
      permission.complete('granted');
      await tap(tester);
      expect(find.text(appL10n.voiceMicCheckSpeak), findsOneWidget);
      report.complete({'rate': 44100, 'received': received, 'nonzero': nonzero});
      await tester.pumpAndSettle();
      expect(find.text('44100 Hz'), findsOneWidget);
      final expected = nonzero
          ? appL10n.voiceMicCheckSignal
          : received
          ? appL10n.voiceMicCheckSilent
          : appL10n.voiceMicCheckEmpty;
      expect(find.text(expected), findsOneWidget);
      expect(calls, ['requestPermission', 'checkMicrophone']);
    });
  }

  testWidgets('blocked permission offers Settings without recording', (tester) async {
    await open(tester);
    permission.complete('blocked');
    await tap(tester);
    expect(find.text(appL10n.voiceErrorPermission), findsOneWidget);
    await tester.tap(find.text(appL10n.accessOpenSettings));
    await tester.pumpAndSettle();
    expect(calls, ['requestPermission', 'openSettings']);
  });

  testWidgets('a call and a dictation that begins during consent retain their microphone', (tester) async {
    await open(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(MicrophoneCheckSection)));
    container.read(voiceCallOpenProvider.notifier).set(true);
    await tap(tester);
    expect(find.text(appL10n.voiceMicCheckBusy), findsOneWidget);
    expect(calls, isEmpty);
    container.read(voiceCallOpenProvider.notifier).set(false);
    await tap(tester);
    container.read(voiceInputActiveProvider.notifier).set(true);
    permission.complete('granted');
    await tester.pumpAndSettle();
    expect(find.text(appL10n.voiceMicCheckBusy), findsOneWidget);
    expect(calls, ['requestPermission']);
  });

  testWidgets('backgrounding before permission arrives never starts recording', (tester) async {
    await open(tester);
    await tap(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    permission.complete('granted');
    await tester.pumpAndSettle();
    expect(calls, ['requestPermission']);
  });

  for (final reason in ['tap', 'page', 'background', 'dispose']) {
    testWidgets('cancel microphone check on $reason, ignore its late result', (tester) async {
      await open(tester);
      permission.complete('granted');
      await tap(tester);
      switch (reason) {
        case 'tap':
          await tap(tester);
        case 'page':
          Navigator.of(tester.element(find.byType(MicrophoneCheckSection)))
              .push(MaterialPageRoute<void>(builder: (_) => const Scaffold()));
        case 'background':
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        case 'dispose':
          await tester.pumpWidget(const SizedBox());
      }
      await tester.pumpAndSettle();
      expect(calls, ['requestPermission', 'checkMicrophone', 'cancelMicrophoneCheck']);
      report.complete({'rate': 48000, 'received': true, 'nonzero': true});
      await tester.pumpAndSettle();
      expect(find.text('48000 Hz', skipOffstage: false), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('an unavailable audio source does not expose raw platform errors', (tester) async {
    await open(tester);
    permission.complete('granted');
    await tap(tester);
    report.completeError(PlatformException(code: 'audio', message: 'private details'));
    await tester.pumpAndSettle();
    expect(find.text(appL10n.voiceErrorAudio), findsOneWidget);
    expect(find.textContaining('private details'), findsNothing);
  });
}

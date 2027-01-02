import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/ui/phone/phone_control_screen.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import 'harness.dart';
import 'support.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('tablet accepts taps after rapid alternating flings during a running task', (tester) async {
    final native = FakePhoneNative(status: phoneStatus(a11y: true, taskActive: true));
    await pumpPhone(tester, const PhoneControlScreen(), size: const Size(1280, 800), native: native);
    final scrollable = find.byType(Scrollable).first;
    for (var i = 0; i < 8; i++) {
      await tester.fling(scrollable, Offset(0, i.isEven ? -400 : 400), 6000);
      native.push(phoneStatus(a11y: true, taskActive: true));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle(
      const Duration(milliseconds: 16),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
    await openPhoneFold(tester, 'phone-more-options');
    expect(find.byKey(const ValueKey('android-shell-entry')), findsOneWidget);
    expect(phoneOf(tester).status.task.active, isTrue);
  });

  for (final fluid in [false, true]) {
    testWidgets('phone page settles at the bottom while status refreshes, fluid=$fluid', (tester) async {
      tester.view.devicePixelRatio = 3;
      tester.view.physicalSize = const Size(1200, 2464);
      addTearDown(tester.view.reset);
      final native = FakePhoneNative(status: phoneStatus(a11y: true))..install();
      final runtime = PhoneTestRuntime(LocalRuntimeState(loaded: true, status: runningRuntime));
      await tester.pumpWidget(
        goldenApp(
          home: AppMotionScope(fluid: fluid, child: const PhoneControlScreen()),
          brightness: Brightness.light,
          animations: true,
          overrides: [...phoneOverrides(runtime), operatingSystemProvider.overrideWithValue('android')],
        ),
      );
      await settlePhone(tester);
      final scrollable = find.byType(Scrollable).first;
      // The service can reconnect twice while its previous status is still fading out.
      for (var i = 0; i < 6; i++) {
        native.push(phoneStatus(a11y: true, serviceConnected: i.isOdd));
        await tester.pump(const Duration(milliseconds: 40));
      }
      await settlePhone(tester);
      expect(tester.takeException(), isNull);
      expect(find.text(appL10n.phoneControlReady), findsOneWidget);
      for (final expanded in [false, true]) {
        if (expanded) await openPhoneFold(tester, 'phone-more-options');
        await tester.fling(scrollable, const Offset(0, -560), 6400);
        await tester.pumpAndSettle(
          const Duration(milliseconds: 16),
          EnginePhase.sendSemanticsUpdate,
          const Duration(seconds: 5),
        );
        final position = tester.state<ScrollableState>(scrollable).position;
        expect(position.extentAfter, lessThan(1));
        expect(position.outOfRange, isFalse);
        expect(find.text(appL10n.phoneSensitiveActionsNote), findsOneWidget);
        final bottom = position.pixels;
        for (var i = 0; i < 3; i++) {
          native.push(phoneStatus(a11y: true));
          await settlePhone(tester);
          expect(position.pixels, closeTo(bottom, 1));
          expect(position.isScrollingNotifier.value, isFalse);
        }
        await tester.drag(scrollable, const Offset(0, 280));
        await tester.pumpAndSettle();
        expect(position.pixels, lessThan(bottom));
      }
    });
  }
}

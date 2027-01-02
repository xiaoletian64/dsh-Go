import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/phone_state.dart';
import 'package:dsh_app/ui/phone/phone_control_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'harness.dart';
import 'support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  const flag = 'screenshotLabelsEnabled';

  test('native label choice survives unrelated policy edits without being resent', () {
    for (final enabled in [true, false]) {
      final current = PhonePolicies.fromMap({flag: enabled});
      final changed = current
          .withRule('example.app', AppRule.deny)
          .withUnlock(PhoneUnlock.ownApp, true)
          .withLocalOcrEnabled(true)
          .withAutoDismissEnabled(false)
          .withConfirmMode(PhoneConfirmMode.task)
          .withAlwaysAllow(enabled: true, packages: ['other.app']);
      expect(changed.screenshotLabelsEnabled, enabled);
      expect(changed.toWire().containsKey(flag), isFalse);
    }
  });

  testWidgets('screenshot labels toggle updates only the native presentation field', (tester) async {
    final native = FakePhoneNative(policies: {...defaultPolicies(), flag: true, 'localOcrEnabled': false});
    await pumpPhone(
      tester,
      ProviderScope(
        overrides: [operatingSystemProvider.overrideWithValue('android')],
        child: const PhoneControlScreen(),
      ),
      native: native,
    );
    await openPhoneFold(tester, 'phone-more-options');
    final toggle = find.byKey(const ValueKey('phone-screenshot-labels'));
    await tester.ensureVisible(toggle);
    expect(find.text(appL10n.phoneScreenshotLabelsTitle), findsOneWidget);
    expect(tester.widget<Switch>(toggle).value, isTrue);
    await tester.tap(toggle);
    await settlePhone(tester);
    expect(native.callsOf('setPolicies').single.arguments, {flag: false});
    expect(tester.widget<Switch>(toggle).value, isFalse);
    expect(native.policies['localOcrEnabled'], isFalse);
    native.accept = false;
    await tester.tap(toggle);
    await settlePhone(tester);
    expect(tester.widget<Switch>(toggle).value, isFalse);
  });

  testWidgets('a host without the labels preference shows no unsupported switch', (tester) async {
    await pumpPhone(tester, const PhoneControlScreen(), native: FakePhoneNative());
    await openPhoneFold(tester, 'phone-more-options');
    expect(find.byKey(const ValueKey('phone-screenshot-labels')), findsNothing);
  });
}

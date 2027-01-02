import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/phone_state.dart';
import 'package:dsh_app/ui/chat/widgets/phone_accessibility_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'harness.dart';
import 'support.dart';

void main() {
  const home = Scaffold(body: PhoneAccessibilityBanner(sessionId: 'mine'));
  const request = {'type': 'accessibilityRequired', 'sessionId': 'mine'};

  setUp(() => SharedPreferences.setMockInitialValues({PhoneController.disclosureKey: true}));

  testWidgets('only a matching native request offers settings, then resume checks the actual service', (tester) async {
    final fake = FakePhoneNative(status: phoneStatus(notifications: false));
    await pumpPhone(tester, home, native: fake);
    fake.pushSkill({...request, 'sessionId': 'other'});
    fake.pushSkill({...request, 'type': 'other'});
    await settlePhone(tester);
    expect(find.text(appL10n.accessOpenA11y), findsNothing);

    fake.pushSkill(request);
    await settlePhone(tester);
    expect(find.text(appL10n.phoneChatAccessibilityNeeded), findsOneWidget);
    expect(fake.callsOf('openAccessibilitySettings'), isEmpty);
    await tester.tap(find.text(appL10n.accessOpenA11y));
    await settlePhone(tester);
    expect(fake.callsOf('openAccessibilitySettings'), hasLength(1));

    fake.status = phoneStatus(a11y: true, serviceConnected: false);
    await leaveAndResume(tester);
    expect(find.text(appL10n.phoneControlAccessibilityReconnect), findsOneWidget);
    fake.push(phoneStatus(a11y: true));
    await settlePhone(tester);
    expect(find.text(appL10n.accessOpenA11y), findsNothing);
    fake.push(phoneStatus());
    await settlePhone(tester);
    expect(find.text(appL10n.accessOpenA11y), findsNothing);
  });

  testWidgets('a connected phone needs no action and dismissal suppresses later requests in this chat', (tester) async {
    final fake = FakePhoneNative(status: phoneStatus(a11y: true));
    await pumpPhone(tester, home, native: fake);
    fake.pushSkill(request);
    await settlePhone(tester);
    expect(find.text(appL10n.accessOpenA11y), findsNothing);
    fake.push(phoneStatus());
    await settlePhone(tester);
    expect(find.text(appL10n.accessOpenA11y), findsNothing);
    fake.pushSkill(request);
    await settlePhone(tester);
    await tester.tap(find.byTooltip(appL10n.commonClose));
    await settlePhone(tester);
    fake.pushSkill(request);
    await settlePhone(tester);
    expect(find.text(appL10n.accessOpenA11y), findsNothing);
    expect(fake.callsOf('openAccessibilitySettings'), isEmpty);
  });

  testWidgets('first use still requires the disclosure before opening settings', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final fake = FakePhoneNative();
    await pumpPhone(tester, home, native: fake);
    fake.pushSkill(request);
    await settlePhone(tester);
    await tester.tap(find.text(appL10n.accessOpenA11y));
    await tester.pumpAndSettle();
    expect(find.text(appL10n.phoneDisclosureTitle), findsOneWidget);
    expect(fake.callsOf('openAccessibilitySettings'), isEmpty);
  });
}

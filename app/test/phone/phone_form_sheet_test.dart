// The short forms of phone control (pairing, port, package name): leaving one is a cancel, and
// leaving one with something typed asks first. Back stands for every way out: the barrier, Esc and
// the handle all go through maybePop.

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/ui/phone/app_rules_page.dart';
import 'package:dsh_app/ui/phone/phone_form_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'harness.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<PhoneHarness> open(WidgetTester tester) async {
    final h = await pumpPhone(tester, const PhoneAppRulesPage());
    await tester.tap(find.text(appL10n.phoneAppRulesAdd));
    await tester.pumpAndSettle();
    expect(find.byType(PhoneFormSheet), findsOneWidget);
    return h;
  }

  testWidgets('a tap beside an untouched form closes it and saves nothing', (tester) async {
    final h = await open(tester);
    await tester.tapAt(const Offset(20, 20));
    await tester.pumpAndSettle();
    expect(find.byType(PhoneFormSheet), findsNothing);
    expect(h.native!.callsOf('setPolicies'), isEmpty);
  });

  testWidgets('typed text is kept until the person discards it', (tester) async {
    final h = await open(tester);
    await tester.enterText(find.byType(TextField), 'com.example.app');
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text(appL10n.botsKeepEditing));
    await tester.pumpAndSettle();
    expect(find.text('com.example.app'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text(appL10n.botsDiscard));
    await tester.pumpAndSettle();
    expect(find.byType(PhoneFormSheet), findsNothing);
    expect(h.native!.callsOf('setPolicies'), isEmpty);
  });
}

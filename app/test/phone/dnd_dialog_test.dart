import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/ui/phone/dnd_mode_page.dart';
import 'package:dsh_app/ui/phone/phone_form_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'harness.dart';
import 'support.dart';

Finder _submit(bool pair) => find.descendant(
  of: find.byType(PhoneFormSheet),
  matching: find.widgetWithText(FilledButton, pair ? appL10n.phoneDndPair : appL10n.phoneDndConnect),
);

Future<void> _open(WidgetTester tester, {required bool pair, bool paired = false}) async {
  await tester.tap(find.text(appL10n.phoneDndDirectAdb));
  await tester.pumpAndSettle();
  await openPhoneFold(tester, paired ? 'phone-adb-connect-help' : 'phone-adb-pairing-help');
  await tester.tap(find.text(pair ? appL10n.phoneDndManualEntry : appL10n.phoneDndManualConnect));
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(TextField).first, pair ? '482913' : '37123');
  await tester.pump();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('#2165 missing system pairing codes are explained before any pairing request', (tester) async {
    final h = await pumpPhone(tester, const PhoneDndPage());
    await tester.tap(find.text(appL10n.phoneDndDirectAdb));
    await tester.pumpAndSettle();
    await openPhoneFold(tester, 'phone-adb-pairing-help');
    expect(find.text(appL10n.phoneAdbMissingCodeHint), findsOneWidget);
    expect(find.byType(PhoneFormSheet), findsNothing);
    expect(h.native!.callsOf('adbStartPairing'), isEmpty);
    expect(h.native!.callsOf('adbPair'), isEmpty);
  });

  testWidgets('closing the settings page retires its open pairing dialog', (tester) async {
    final visible = ValueNotifier(true);
    addTearDown(visible.dispose);
    final h = await pumpPhone(
      tester,
      ValueListenableBuilder(
        valueListenable: visible,
        builder: (_, open, _) => open ? const PhoneDndPage() : const Scaffold(),
      ),
    );
    await _open(tester, pair: true);
    visible.value = false;
    await tester.pumpAndSettle();
    expect(find.byType(PhoneDndPage), findsNothing);
    await tester.tap(_submit(true));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(h.native!.callsOf('adbPair'), isEmpty);
  });

  for (final pair in [true, false]) {
    final method = pair ? 'adbPair' : 'adbConnect';

    testWidgets('a pasted address supplies only the local $method port', (tester) async {
      final native = FakePhoneNative(status: phoneStatus(paired: !pair));
      await pumpPhone(tester, const PhoneDndPage(), native: native);
      await _open(tester, pair: pair, paired: !pair);
      final field = find.byType(TextField).last;
      for (final invalid in ['123456', '192.0.2.1:', '[2001:db8::1]:65536']) {
        await tester.enterText(field, invalid);
        await tester.pump();
        expect(tester.widget<FilledButton>(_submit(pair)).onPressed, isNull, reason: invalid);
      }
      await tester.enterText(field, pair ? '192.0.2.1:37245' : '[2001:db8::1]:42175');
      await tester.pump();
      await tester.tap(_submit(pair));
      await tester.pumpAndSettle();
      expect(native.callsOf(method).single.arguments, {if (pair) 'code': '482913', 'port': pair ? 37245 : 42175});
    });

    testWidgets('a queued $method submit reads the current port', (tester) async {
      final native = FakePhoneNative(status: phoneStatus(paired: !pair));
      await pumpPhone(tester, const PhoneDndPage(), native: native);
      await _open(tester, pair: pair, paired: !pair);
      final submit = tester.widget<FilledButton>(_submit(pair)).onPressed!;
      await tester.enterText(find.byType(TextField).last, '65536');
      submit();
      await tester.pumpAndSettle();
      expect(native.callsOf(method), isEmpty);
      expect(find.byType(PhoneFormSheet), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, '47123');
      await tester.pump();
      await tester.tap(_submit(pair));
      await tester.pumpAndSettle();
      expect(native.callsOf(method).single.arguments, {if (pair) 'code': '482913', 'port': 47123});
    });

    testWidgets('an active ADB connection supersedes a pending $method dialog', (tester) async {
      final native = FakePhoneNative(status: phoneStatus(paired: !pair));
      await pumpPhone(tester, const PhoneDndPage(), native: native);
      await _open(tester, pair: pair, paired: !pair);
      native.push(phoneStatus(paired: true, adbConnected: true));
      await settlePhone(tester);
      await tester.tap(_submit(pair));
      await tester.pumpAndSettle();
      expect(native.callsOf(method), isEmpty);
      expect(native.callsOf('setBackgroundMode'), isEmpty);
    });
  }

  testWidgets('manual pairing remains available for a paired but disconnected device', (tester) async {
    final native = FakePhoneNative(status: phoneStatus(paired: true));
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    await _open(tester, pair: true, paired: true);
    await tester.tap(_submit(true));
    await tester.pumpAndSettle();
    expect(native.callsOf('adbPair').single.arguments, {'code': '482913', 'port': null});
    expect(native.callsOf('adbConnect'), isEmpty);
  });
}

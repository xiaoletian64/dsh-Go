import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/ui/phone/phone_control_screen.dart';
import 'package:dsh_app/ui/phone/screen_text_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'harness.dart';
import 'support.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final leave in ['another page', 'switch off', 'leaving the app']) {
    testWidgets('a delayed screen read stays private after $leave', (tester) async {
      final native = FakePhoneNative(status: phoneStatus(a11y: true));
      await pumpPhone(tester, const PhoneControlScreen(), native: native);
      final reply = Completer<Map<String, Object?>>();
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(phoneMethods, (call) async {
        calls.add(call.method);
        if (call.method == 'testScreen') return reply.future;
        if (call.method == 'status') return native.status;
        return null;
      });
      await tester.tap(find.text(appL10n.phoneControlReadScreen));
      await settlePhone(tester);
      expect(calls, ['testScreen']);
      if (leave == 'another page') {
        final navigator = Navigator.of(tester.element(find.byType(PhoneControlScreen)));
        unawaited(navigator.push<void>(MaterialPageRoute(builder: (_) => const Scaffold(body: Text('Next page')))));
      } else if (leave == 'leaving the app') {
        await leaveAndResume(tester);
      } else {
        native.push(phoneStatus(enabled: false));
      }
      await settlePhone(tester);
      reply.complete({'ok': true, 'text': 'previous screen'});
      await tester.pumpAndSettle();
      expect(find.byType(ScreenTextSheet), findsNothing);
      expect(find.text('previous screen'), findsNothing);
      expect(calls.where((name) => name == 'testScreen'), hasLength(1));
      expect(calls, everyElement(isIn(['testScreen', 'status', 'systemIsland'])));
    });
  }

  for (final text in ['', '   ', 'Words']) {
    testWidgets('a local screen read offers copy only for usable content (${text.length})', (tester) async {
      final native = FakePhoneNative(status: phoneStatus(a11y: true))
        ..screen = {'ok': true, 'text': text, 'noNativeControls': true};
      await pumpPhone(tester, const PhoneControlScreen(), native: native);
      await tester.tap(find.text(appL10n.phoneControlReadScreen));
      await tester.pumpAndSettle();
      final sheet = find.byType(ScreenTextSheet);
      final copy = find.descendant(of: sheet, matching: find.byTooltip(appL10n.commonCopy));
      final empty = text.trim().isEmpty;
      expect(copy, empty ? findsNothing : findsOneWidget);
      expect(find.text(appL10n.phoneScreenNoControlsHint), findsOneWidget);
      expect(tester.widget<SelectableText>(find.byType(SelectableText)).data, empty ? appL10n.phoneScreenEmpty : text);
      expect(native.callsOf('testScreen'), hasLength(1));
    });
  }
}

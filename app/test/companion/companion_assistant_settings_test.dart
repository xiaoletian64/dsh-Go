import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/ui/companion/companion_assistant_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart';

void main() {
  const app = MethodChannel('dsh/app');
  late List<String> calls;
  late bool allowed;
  late bool settingsOpen;
  late Completer<bool?> request;

  Future<BuildContext> mount(WidgetTester tester) async {
    allowed = false;
    settingsOpen = true;
    calls = [];
    request = Completer<bool?>();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(app, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'companionAssistantStatus' => {'selected': false, 'sharePage': false, 'calendarAllowed': allowed},
        'requestCompanionCalendar' => request.future,
        'openCompanionAssistantSettings' || 'openCompanionPermissions' => settingsOpen,
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(app, null));
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () => showCompanionAssistantSettings(context),
              child: const Text('assistant'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('assistant'));
    await tester.pumpAndSettle();
    return tester.element(find.text('assistant'));
  }

  testWidgets('#1506 reread the calendar grant even without another resume event', (tester) async {
    final l10n = (await mount(tester)).l10n;
    final calendar = find.text(l10n.companionAssistantCalendarAccess);
    expect(calls, ['companionAssistantStatus']);
    await tester.tap(calendar);
    await tester.pump();
    await tester.tap(calendar);
    await tester.pump();
    expect(calls.where((m) => m == 'requestCompanionCalendar').length, 1);
    allowed = true;
    request.complete(true);
    await tester.pumpAndSettle();
    expect(find.text(l10n.companionAssistantCalendarAllowed), findsOneWidget);
    expect(find.text(l10n.companionAssistantAppPermissions), findsNothing);
    await tester.tap(calendar);
    await tester.pumpAndSettle();
    expect(calls.last, 'openCompanionPermissions');
  });

  for (final outcome in <bool?>[false, null]) {
    testWidgets('#1506 calendar result $outcome never opens settings or retries automatically', (tester) async {
      final l10n = (await mount(tester)).l10n;
      await tester.tap(find.text(l10n.companionAssistantCalendarAccess));
      request.complete(outcome);
      await tester.pumpAndSettle();
      expect(calls, ['companionAssistantStatus', 'requestCompanionCalendar', 'companionAssistantStatus']);
      expect(find.text(l10n.companionAssistantCalendarDenied), outcome == false ? findsOneWidget : findsNothing);
      expect(find.text(l10n.companionAssistantCalendarHint), findsOneWidget);
      expect(find.text(l10n.companionAssistantAppPermissions), findsOneWidget);
      settingsOpen = false;
      await tester.tap(find.text(l10n.companionAssistantAppPermissions));
      await tester.pumpAndSettle();
      expect(find.text(l10n.companionAssistantPermissionsMissing), findsOneWidget);
    });
  }

  testWidgets('#1878 unavailable role picker explains the manual option inside the sheet', (tester) async {
    final l10n = (await mount(tester)).l10n;
    settingsOpen = false;
    await tester.tap(find.text(l10n.companionAssistantChoose));
    await tester.pumpAndSettle();
    expect(find.text(l10n.companionAssistantSettingsMissing), findsOneWidget);
    expect(find.text(l10n.companionAssistantChooseHint), findsNothing);
    expect(calls.where((m) => m == 'openCompanionAssistantSettings').length, 1);
  });
}

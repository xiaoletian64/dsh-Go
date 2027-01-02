// Closing a sheet without its main key is a no: nothing is installed, filled in or imported. What
// was typed is asked about first; a sheet nobody touched just closes.

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/plugins_state.dart';
import 'package:dsh_app/ui/engine_settings/bitset_field.dart';
import 'package:dsh_app/ui/plugins/market_disclaimer.dart';
import 'package:dsh_app/ui/plugins/mcp/mcp_json_import.dart';
import 'package:dsh_app/ui/plugins/mcp/mcp_playwright.dart';
import 'package:dsh_app/ui/plugins/native/native_prompt_sheet.dart';
import 'package:dsh_app/ui/plugins/plugin_actions.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import 'support/fake_plugin_host.dart';

const _unset = Object();

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  late Object? result;

  Future<void> open(WidgetTester tester, Future<Object?> Function(BuildContext, WidgetRef) show) async {
    usePhoneView(tester);
    result = _unset;
    final client = DshClient.withCarrier(FakePluginCarrier());
    addTearDown(client.close);
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: Consumer(
            builder: (context, ref, _) =>
                TextButton(onPressed: () async => result = await show(context, ref), child: const Text('open')),
          ),
        ),
        overrides: pluginOverrides(fakeHost(client), bypassMarketDisclaimer: false),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Future<void> back(WidgetTester tester) async {
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
  }

  testWidgets('tapping beside the market notice is a no, and it asks again', (tester) async {
    await open(tester, (context, ref) => ref.read(marketDisclaimerProvider.notifier).confirm(context));
    await tester.tapAt(const Offset(195, 60));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey(marketDisclaimerAcceptedKey), isFalse);
  });

  testWidgets('a risky install: beside and back are a no, only the key is a yes', (tester) async {
    final entry = officialFixtureMarket().entries.firstWhere((e) => e.listing?.risk == MarketRisk.high);
    await open(tester, (context, _) => confirmMarketRisk(context, entry));
    await tester.tapAt(const Offset(195, 60));
    await tester.pumpAndSettle();
    expect(result, isFalse);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await back(tester);
    expect(result, isFalse);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(appL10n.marketRiskConfirmAction));
    await tester.pumpAndSettle();
    expect(result, isTrue);
  });

  final inputs = <String, (Future<Object?> Function(BuildContext, WidgetRef), Future<void> Function(WidgetTester))>{
    'JSON import': (
      (context, _) => showMcpJsonImport(context),
      (tester) => tester.enterText(find.byKey(const ValueKey('mcp-json')), '{'),
    ),
    'plugin prompt': (
      (context, _) => showNativePromptSheet(
        context,
        pluginTitle: '天气',
        prompt: const DshGoPromptEffect(
          action: 'weather',
          title: '查询天气',
          fields: [DshGoPromptField(name: 'city', kind: 'text', label: '城市')],
        ),
      ),
      (tester) => tester.enterText(find.byType(TextField), '杭州'),
    ),
    'flags': (
      (context, _) => showBitsetFieldSheet(
        context,
        title: '权限',
        bits: const {'Read': 1, 'Write': 2},
        current: 1,
        modified: false,
        onSubmit: (_) async => fail('closing never saves'),
        onReset: () async => fail('closing never resets'),
      ),
      (tester) => tester.tap(find.byKey(const ValueKey('bit-Write'))),
    ),
  };
  for (final MapEntry(key: name, value: (show, edit)) in inputs.entries) {
    testWidgets('$name: untouched closes, edited asks first', (tester) async {
      await open(tester, show);
      await back(tester);
      expect(result, isNull);

      result = _unset;
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await edit(tester);
      await tester.pump();
      await back(tester);
      expect(find.text(appL10n.botsDiscardTitle), findsOneWidget);
      await tester.tap(find.text(appL10n.botsKeepEditing));
      await tester.pumpAndSettle();
      expect(result, same(_unset), reason: 'still editing');
      await back(tester);
      await tester.tap(find.text(appL10n.botsDiscard));
      await tester.pumpAndSettle();
      expect(result, isNull);
    });
  }

  testWidgets('Playwright options fill nothing until 完成', (tester) async {
    usePhoneView(tester);
    List<String>? filled;
    await tester.pumpWidget(testApp(Scaffold(body: PlaywrightTemplate(onFill: (args) => filled = args))));
    await tester.tap(find.byKey(const ValueKey('mcp-playwright-options')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Firefox'));
    await tester.pumpAndSettle();
    await back(tester);
    await tester.tap(find.text(appL10n.botsDiscard));
    await tester.pumpAndSettle();
    expect(filled, isNull);

    await tester.tap(find.byKey(const ValueKey('mcp-playwright-options')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Firefox'));
    await tester.pump();
    await tester.tap(find.text(appL10n.commonDone));
    await tester.pumpAndSettle();
    expect(filled, ['--headless', '--browser', 'firefox', '--isolated']);
  });
}

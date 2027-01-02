import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/phone/phone_operator_model_picker.dart';
import 'package:dsh_app/ui/providers/providers_page.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart' show DshClient;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../plugins/support/fake_plugin_host.dart' show FakePluginCarrier, fakeHost;
import '../../providers/support.dart';
import '../../shell/golden_harness.dart' show goldenApp;

class _Host extends ActiveHostController {
  @override
  HostRef build() => const HostRef.ssh('remote');

  @override
  void select(HostRef host) => state = host;
}

void main() {
  testWidgets('a different provider with the same model ID cannot hide custom route recovery', (tester) async {
    const stored = '{"provider":"custom","model":"demo"}';
    SharedPreferences.setMockInitialValues({'phone_operator_model': stored});
    final carrier = FakePluginCarrier();
    carrier.handlers['models/catalog'] = (_) => {
      'groups': [
        {
          'id': 'deepseek-official',
          'models': [
            {'id': 'demo', 'name': 'Available model'},
          ],
        },
      ],
    };
    carrier.handlers['settings/describe'] = (_) => {
      'namespaces': [
        {
          'ns': 'llm-deepseek',
          'value': {'baseURL': 'https://api.deepseek.com/anthropic'},
        },
      ],
    };
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    final backend = sampleBackend();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...providerOverrides(backend),
          localConnectionProvider.overrideWithBuild((_, _) => fakeHost(client)),
        ],
        child: MaterialApp(
          theme: buildLightTheme(),
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [Locale('zh', 'CN')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: const Scaffold(body: PhoneOperatorModelPicker()),
        ),
      ),
    );
    await settle(tester);
    await tester.tap(find.text(appL10n.phoneOperatorModelTitle));
    await settle(tester);
    expect(find.text('Available model'), findsOneWidget);
    expect(find.text(appL10n.viewModelNone), findsNothing);
    expect(find.text(appL10n.phoneOperatorReviewProvider), findsOneWidget);
    await tester.tap(find.text(appL10n.viewModelManageProviders));
    await settle(tester);
    expect(find.byType(ProvidersPage), findsOneWidget);
    expect(backend.callNames, isNot(contains('storeKey')));
    expect((await SharedPreferences.getInstance()).getString('phone_operator_model'), stored);
  });

  testWidgets('an empty phone picker only opens custom provider settings after selecting this phone', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final backend = sampleBackend();
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        home: const Scaffold(body: PhoneOperatorModelPicker()),
        overrides: [...providerOverrides(backend), activeHostProvider.overrideWith(_Host.new)],
      ),
    );
    await settle(tester);
    await tester.tap(find.text(appL10n.phoneOperatorModelTitle));
    await settle(tester);
    expect(find.text(appL10n.viewModelEnterKey), findsOneWidget);
    expect(find.byType(ProvidersPage), findsNothing);
    await tester.tap(find.text(appL10n.remoteSwitchToPhone));
    await settle(tester);
    expect(find.byType(ProvidersPage), findsNothing);
    await tester.tap(find.text(appL10n.viewModelManageProviders));
    await settle(tester);
    expect(find.byType(ProvidersPage), findsOneWidget);
    expect(find.text('My Gateway'), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await settle(tester);
    expect(find.text(appL10n.viewModelManageProviders), findsOneWidget);
    expect(backend.callNames, isNot(contains('storeKey')));
  });
}

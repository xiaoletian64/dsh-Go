import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/settings/privacy_page.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../engine_settings/support.dart' as engine;
import '../remote/support/fake_relay.dart';

void main() {
  final zh = lookupL10n(AppLocale.zhCN);
  const channel = MethodChannel('dsh/app');
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  bool? hidden;
  late List<bool> updates;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    updates = [];
    hidden = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'recentsPreviewHidden') throw MissingPluginException();
      if (call.arguments case final bool next) {
        updates.add(next);
        hidden = next;
      }
      return hidden;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> pumpPrivacy(WidgetTester tester, String os) => engine.pumpPage(
    tester,
    const PrivacyPage(),
    overrides: [
      ...engine.engineOverrides(DshClient.withCarrier(engine.FakeSettingsHost())),
      relayBackendProvider.overrideWith((ref) => FakeRelayBackend()),
      operatingSystemProvider.overrideWithValue(os),
    ],
  );

  testWidgets('Android changes only the Recents preview and displays the saved choice', (tester) async {
    hidden = true;
    await pumpPrivacy(tester, 'android');
    final tile = find.widgetWithText(SettingsSwitchTile, zh.hubRecentsPreview);
    expect(tester.widget<SettingsSwitchTile>(tile).value, isTrue);
    expect(updates, isEmpty);
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    await engine.settle(tester);
    expect(updates, [false]);
    expect(tester.widget<SettingsSwitchTile>(tile).value, isFalse);
  });

  testWidgets('a refused change keeps the last confirmed choice', (tester) async {
    await pumpPrivacy(tester, 'android');
    final tile = find.widgetWithText(SettingsSwitchTile, zh.hubRecentsPreview);
    messenger.setMockMethodCallHandler(channel, (call) async => throw PlatformException(code: 'unavailable'));
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    await engine.settle(tester);
    expect(tester.widget<SettingsSwitchTile>(tile).value, isFalse);
    expect(find.text(zh.commonSaveFailedRetry), findsOneWidget);
  });

  for (final os in ['android', 'ohos', 'ios']) {
    testWidgets('no inactive Recents toggle for unsupported $os', (tester) async {
      if (os == 'android') hidden = null;
      await pumpPrivacy(tester, os);
      expect(find.text(zh.hubRecentsPreview), findsNothing);
      expect(updates, isEmpty);
    });
  }
}

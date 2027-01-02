import 'package:dsh_app/feel/feel.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/ui/settings/interface_page.dart';
import 'package:dsh_app/ui/settings/search/settings_search.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/widgets.dart' show Scrollable;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../engine_settings/support.dart';

void main() {
  test('launch vibration is searchable on phones only', () {
    for (final desktop in [false, true]) {
      final results = searchSettings(
        '启动振动',
        spots: SettingsIndex.spots,
        features: const [],
        zh: lookupL10n(AppLocale.zhCN),
        en: lookupL10n(AppLocale.en),
        desktop: desktop,
      );
      expect(results.where((hit) => hit.spot == Spots.feelLaunchHaptics), hasLength(desktop ? 0 : 1));
    }
  });

  testWidgets('tap strength can be tried on a coarse motor and respects the haptics switch', (tester) async {
    SharedPreferences.setMockInitialValues({});
    Feel.debugReset(fineMotor: false);
    addTearDown(Feel.debugReset);
    final client = DshClient.withCarrier(FakeSettingsHost());
    addTearDown(client.close);
    await pumpPage(tester, const InterfacePage(), overrides: engineOverrides(client));
    final strength = find.byType(SettingsSegmentTile<TouchStrength>);
    SettingsSegmentTile<TouchStrength> row() => tester.widget<SettingsSegmentTile<TouchStrength>>(strength);
    await tester.scrollUntilVisible(strength, 200, scrollable: find.byType(Scrollable).first);
    await Scrollable.ensureVisible(tester.element(strength), alignment: 0.5);
    await tester.pump();
    expect(row().selected, TouchStrength.standard);
    await tester.tap(find.descendant(of: strength, matching: find.text('强')));
    await flush(tester);
    expect(row().selected, TouchStrength.strong);
    final master = find.text('触感反馈');
    await tester.ensureVisible(master);
    await tester.tap(master);
    await flush(tester);
    expect(row().onChanged, isNull);
    expect(row().selected, TouchStrength.strong);
  });

  testWidgets('a coarse motor can opt in to reply feedback without changing launches or slider steps', (tester) async {
    SharedPreferences.setMockInitialValues({'feel.stream_haptics': true});
    Feel.debugReset(fineMotor: false);
    addTearDown(Feel.debugReset);
    final client = DshClient.withCarrier(FakeSettingsHost());
    addTearDown(client.close);
    await pumpPage(tester, const InterfacePage(), overrides: engineOverrides(client));
    final stream = find.byWidgetPredicate((w) => w is SettingsSwitchTile && w.spot == Spots.feelStreamHaptics);
    SettingsSwitchTile row() => tester.widget<SettingsSwitchTile>(stream);
    await tester.scrollUntilVisible(stream, 200, scrollable: find.byType(Scrollable).first);
    await Scrollable.ensureVisible(tester.element(stream), alignment: 0.5);
    await tester.pump();
    expect(row().value, isFalse);
    expect(row().onChanged, isNotNull);
    await tester.tap(stream);
    await flush(tester);
    expect(row().value, isTrue);
    expect(Feel.prefs.value.launchHaptics, isTrue);
    final master = find.text('触感反馈');
    await tester.ensureVisible(master);
    await tester.pump();
    await tester.tap(master);
    await flush(tester);
    expect(row().onChanged, isNull);
    expect(row().value, isFalse);
    await tester.tap(master);
    await flush(tester);
    expect(row().value, isTrue);
  });

  testWidgets('launch vibration works on coarse motors and keeps its choice under the master switch', (tester) async {
    SharedPreferences.setMockInitialValues({});
    Feel.debugReset(fineMotor: false);
    addTearDown(Feel.debugReset);
    final client = DshClient.withCarrier(FakeSettingsHost());
    addTearDown(client.close);
    await pumpPage(tester, const InterfacePage(), overrides: engineOverrides(client));
    final launch = find.byWidgetPredicate((w) => w is SettingsSwitchTile && w.spot == Spots.feelLaunchHaptics);
    SettingsSwitchTile row() => tester.widget<SettingsSwitchTile>(launch);
    await tester.scrollUntilVisible(launch, 200, scrollable: find.byType(Scrollable).first);
    expect(row().value, isTrue);
    await Scrollable.ensureVisible(tester.element(launch), alignment: 0.5);
    await tester.pump();
    await tester.tap(launch);
    await flush(tester);
    expect(row().value, isFalse);
    expect(Feel.prefs.value.haptics, isTrue);
    expect(Feel.prefs.value.launchSound, isTrue);

    final master = find.text('触感反馈');
    await tester.ensureVisible(master);
    await tester.pump();
    await tester.tap(master);
    await flush(tester);
    expect(row().onChanged, isNull);
    await tester.tap(master);
    await flush(tester);
    expect(row().onChanged, isNotNull);
    expect(row().value, isFalse);
  });
}

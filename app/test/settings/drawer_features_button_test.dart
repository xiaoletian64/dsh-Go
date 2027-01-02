import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/quick_panel_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/features/all_features_page.dart';
import 'package:dsh_app/ui/settings/index/spots.dart';
import 'package:dsh_app/ui/settings/interface_page.dart';
import 'package:dsh_app/ui/settings/search/settings_search.dart';
import 'package:dsh_app/ui/settings/settings_screen.dart';
import 'package:dsh_app/ui/shell/home_shell.dart';
import 'package:dsh_app/ui/shell/sessions_drawer.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../desktop/support.dart' as desktop;
import '../drawer/support.dart';
import '../shell/golden_harness.dart';
import '../workspace/support.dart';

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _phone(WidgetTester tester) async {
  await tester.pumpWidget(
    goldenApp(
      brightness: Brightness.light,
      home: HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
      overrides: workspaceOverrides(DrawerHost(), prefs: const WorkspacePrefs(loaded: true)),
    ),
  );
  await _settle(tester);
  final container = ProviderScope.containerOf(tester.element(find.byType(HomeShell)));
  addTearDown(container.read(activeConnectionProvider).value!.client.close);
}

Future<void> _tapRow(WidgetTester tester, Finder page, Finder row) async {
  final scroll = find.descendant(
    of: page,
    matching: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down),
  );
  await tester.scrollUntilVisible(row, 200, scrollable: scroll.first);
  await tester.ensureVisible(row);
  await tester.pump();
  await tester.tap(row);
  await _settle(tester);
}

void main() {
  test('search opens All features first and only offers the button setting on phones', () {
    for (final query in ['全部功能', 'All features']) {
      for (final desktop in [false, true]) {
        final results = searchSettings(
          query,
          spots: SettingsIndex.spots,
          features: const [],
          zh: lookupL10n(AppLocale.zhCN),
          en: lookupL10n(AppLocale.en),
          desktop: desktop,
        );
        expect(results.first.spot?.opens, SettingsPageId.allFeatures);
        expect(results.where((hit) => hit.spot == Spots.drawerFeaturesButton), hasLength(desktop ? 0 : 1));
      }
    }
  });

  testWidgets('small group icons are a mobile drawer option and persist independently of shortcuts', (tester) async {
    for (final desktop in [false, true]) {
      final hits = searchSettings(
        '小号分组图标',
        spots: SettingsIndex.spots,
        features: const [],
        zh: lookupL10n(AppLocale.zhCN),
        en: lookupL10n(AppLocale.en),
        desktop: desktop,
      );
      expect(hits.where((hit) => hit.spot?.id == 'drawer-small-group-icons'), hasLength(desktop ? 0 : 1));
    }
    SharedPreferences.setMockInitialValues({QuickPanelController.featuresButtonKey: false});
    usePhoneSurface(tester);
    tester.view.physicalSize = const Size(640, 1440);
    await _phone(tester);
    await tester.tap(find.descendant(of: find.byType(IdentityBar), matching: find.byIcon(AppIcons.settings)));
    await _settle(tester);
    await _tapRow(tester, find.byType(SettingsScreen), find.text('界面'));
    await _tapRow(tester, find.byType(InterfacePage), find.text('小号分组图标'));
    await tester.pumpWidget(const SizedBox());
    await _phone(tester);
    final prefs = ProviderScope.containerOf(tester.element(find.byType(HomeShell))).read(quickPanelProvider);
    expect(prefs.smallGroupIcons, isTrue);
    expect(prefs.showFeaturesButton, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('320dp: hide the round key, restart with no swipe panel, open from Settings and restore', (tester) async {
    SharedPreferences.setMockInitialValues({
      QuickPanelController.swipeKey: false,
      QuickPanelController.itemsKey: <String>[],
    });
    usePhoneSurface(tester);
    tester.view.physicalSize = const Size(640, 1440);
    final bar = find.byType(IdentityBar);
    final features = find.descendant(of: bar, matching: find.byIcon(AppIcons.allFeatures));
    final gear = find.descendant(of: bar, matching: find.byIcon(AppIcons.settings));
    final pill = find.byKey(const ValueKey('identity-host-controls'));
    final settings = find.byType(SettingsScreen);
    final entry = find.byKey(const ValueKey('settings-all-features'));
    final toggle = find.byKey(const ValueKey('drawer-features-button'));

    Future<void> openSettings() async {
      await tester.tap(gear);
      await _settle(tester);
      expect(settings, findsOneWidget);
    }

    Future<void> toggleButton() async {
      await _tapRow(tester, settings, find.text('界面'));
      await _tapRow(tester, find.byType(InterfacePage), toggle);
      await tester.binding.handlePopRoute();
      await _settle(tester);
    }

    await _phone(tester);
    expect(features, findsOneWidget);
    final width = tester.getSize(pill).width;
    await openSettings();
    expect(entry, findsNothing);
    await toggleButton();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(QuickPanelController.featuresButtonKey), isFalse);
    expect(prefs.getBool(QuickPanelController.swipeKey), isFalse);
    expect(prefs.getStringList(QuickPanelController.itemsKey), isEmpty);

    await tester.pumpWidget(const SizedBox());
    await _phone(tester);
    expect(features, findsNothing);
    expect(tester.getSize(pill).width, closeTo(width + IdentityBar.keySize + 8, 0.1));
    await openSettings();
    await _tapRow(tester, settings, entry);
    expect(find.byType(AllFeaturesPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await _settle(tester);
    await toggleButton();
    expect(prefs.getBool(QuickPanelController.featuresButtonKey), isTrue);
    expect(entry, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a hidden phone shortcut leaves the desktop sidebar button working', (tester) async {
    SharedPreferences.setMockInitialValues({QuickPanelController.featuresButtonKey: false});
    desktop.useDesktop(tester, const Size(1280, 800));
    await tester.pumpWidget(desktop.desktopApp(overrides: desktop.desktopOverrides()));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('desktop-sidebar-features')));
    await _settle(tester);
    expect(find.byType(AllFeaturesPage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

// The regrouped hub, measured: every card 16 from both screen edges, every
// group's icon discs in one column 16 inside the cards, titles in one column,
// group headings on the 24 line, rows 52 tall, the search capsule over the
// overview card on the same edges; a group's discs share its hue.

import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/plugins_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/common/search_capsule.dart';
import 'package:dsh_app/ui/settings/settings_screen.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_app/ui_config/ui_config.dart';
import 'package:dsh_client/dsh_client.dart' show PluginBundle;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../phone/support.dart' show FixedActiveHost, FixedHosts;
import '../plugins/seats/support.dart' show FixedInstalled;
import '../plugins/support/fake_plugin_host.dart' show bundleJson;
import '../shell/golden_harness.dart';

const _tol = 0.6;
const _width = 390.0;

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> showHub(WidgetTester tester, {List<PluginBundle>? bundles, bool hiddenByHost = false}) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(_width * 2, 2600 * 2);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      goldenApp(
        home: const SettingsScreen(),
        brightness: Brightness.light,
        overrides: [
          activeHostProvider.overrideWith(() => FixedActiveHost(HostRef.local)),
          hostsProvider.overrideWith(FixedHosts.new),
          if (bundles != null) installedPluginsProvider.overrideWith(() => FixedInstalled(bundles)),
          if (hiddenByHost) uiHiddenProvider(UiHideItem.reasoningDetails).overrideWithValue(true),
          localRuntimeProvider.overrideWith(
            () => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus)),
          ),
          settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
        ],
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('plugin count includes disabled installs but excludes catalog-only bundles', (tester) async {
    await showHub(
      tester,
      bundles: [
        PluginBundle.fromJson(bundleJson('custom')),
        PluginBundle.fromJson(bundleJson('official', official: true, enabled: false)),
        PluginBundle.fromJson(bundleJson('available', official: true, installed: false, enabled: false)),
      ],
    );
    final tile = find.widgetWithText(SettingsTile, '插件');
    expect(find.descendant(of: tile, matching: find.text('2 个')), findsOneWidget);
  });

  testWidgets('chat width is an opt-in desktop appearance setting', (tester) async {
    final old = debugDesktop;
    debugDesktop = true;
    addTearDown(() => debugDesktop = old);
    await showHub(tester);
    final text = find.text('对话宽度跟随窗口');
    final tile = find.ancestor(of: text, matching: find.byType(SettingsSwitchTile));
    expect(tester.widget<SettingsSwitchTile>(tile).value, isFalse);
    await tester.ensureVisible(text);
    await tester.tap(text);
    await tester.pumpAndSettle();
    expect(tester.widget<SettingsSwitchTile>(tile).value, isTrue);
  });

  testWidgets('#789 reasoning visibility has its own toggle independent of folding', (tester) async {
    await showHub(tester, hiddenByHost: true);
    expect(find.textContaining('主机已隐藏思考气泡'), findsOneWidget);
    final title = find.text('隐藏行内思考');
    final tile = find.ancestor(of: title, matching: find.byType(SettingsSwitchTile));
    expect(tester.widget<SettingsSwitchTile>(tile).value, isFalse);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(tester.widget<SettingsSwitchTile>(tile).value, isTrue);
    expect(find.text('生成中保留条数'), findsOneWidget);
  });

  testWidgets('active process count accepts zero and disappears with automatic folding off', (tester) async {
    await showHub(tester);
    final title = find.text('生成中保留条数');
    final tile = find.ancestor(of: title, matching: find.byType(SettingsTile));
    expect(find.descendant(of: tile, matching: find.text('7')), findsOneWidget);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(find.textContaining('0 为只看进行中'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('number-input')), '0');
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.descendant(of: tile, matching: find.text('0')), findsOneWidget);
    await tester.tap(find.text('完成后收起过程'));
    await tester.pumpAndSettle();
    expect(title, findsNothing);
  });

  testWidgets('auto expansion is optional and only offered when completed turns stay unfolded', (tester) async {
    await showHub(tester);
    final details = find.text('自动展开思考和工具详情');
    final fold = find.text('完成后收起过程');
    expect(details, findsNothing);
    final keep = find.text('收起后保留全部回复');
    final keepTile = find.ancestor(of: keep, matching: find.byType(SettingsSwitchTile));
    expect(tester.widget<SettingsSwitchTile>(keepTile).value, isFalse);
    await tester.tap(keep);
    await tester.pumpAndSettle();
    expect(tester.widget<SettingsSwitchTile>(keepTile).value, isTrue);
    await tester.tap(fold);
    await tester.pumpAndSettle();
    expect(keep, findsNothing);
    final tile = find.ancestor(of: details, matching: find.byType(SettingsSwitchTile));
    expect(tester.widget<SettingsSwitchTile>(tile).value, isFalse);
    await tester.tap(details);
    await tester.pumpAndSettle();
    expect(tester.widget<SettingsSwitchTile>(tile).value, isTrue);
    await tester.tap(fold);
    await tester.pumpAndSettle();
    expect(details, findsNothing);
    expect(tester.widget<SettingsSwitchTile>(keepTile).value, isTrue);
    await tester.tap(fold);
    await tester.pumpAndSettle();
    expect(tester.widget<SettingsSwitchTile>(tile).value, isTrue);
  });

  testWidgets('six groups on one grid', (tester) async {
    await showHub(tester);
    final sections = tester.widgetList<SettingsSection>(find.byType(SettingsSection)).toList();
    expect([for (final s in sections) s.title], ['AI', '能力', '外观', '通用', '主机', '帮助与关于']);

    final capsule = tester.getRect(find.byType(SearchCapsuleButton));
    for (final section in find.byType(SettingsSection).evaluate()) {
      final card = tester.getRect(
        find.descendant(of: find.byWidget(section.widget), matching: find.byType(GlassSurface)).first,
      );
      expect(card.left, moreOrLessEquals(16, epsilon: _tol));
      expect(_width - card.right, moreOrLessEquals(16, epsilon: _tol));
      expect(card.left, moreOrLessEquals(capsule.left, epsilon: _tol));
      expect(card.right, moreOrLessEquals(capsule.right, epsilon: _tol));
      final heading = (section.widget as SettingsSection).title!;
      expect(tester.getRect(find.text(heading)).left, moreOrLessEquals(24, epsilon: _tol), reason: heading);

      // One hue per group.
      final discs = tester.widgetList<SettingsIcon>(
        find.descendant(of: find.byWidget(section.widget), matching: find.byType(SettingsIcon)),
      );
      expect({for (final d in discs) d.tint}.length, 1, reason: heading);
    }

    // Every disc in one column, 16 in; every title in one column.
    for (final disc in find.byType(SettingsIcon).evaluate()) {
      expect(tester.getRect(find.byWidget(disc.widget)).left, moreOrLessEquals(32, epsilon: _tol));
    }
    for (final tile in tester.widgetList<SettingsTile>(find.byType(SettingsTile))) {
      final title = tile.title ?? tile.spot!.title(appL10n);
      final row = find.ancestor(of: find.text(title), matching: find.byType(ConstrainedBox)).first;
      expect(tester.getSize(row).height, SettingsMetrics.rowHeight, reason: title);
      expect(
        tester.getRect(find.text(title)).left,
        moreOrLessEquals(16 + SettingsMetrics.textStart, epsilon: _tol),
        reason: title,
      );
    }
  });
}

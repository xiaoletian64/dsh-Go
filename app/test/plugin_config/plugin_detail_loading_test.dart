import 'dart:async';

import 'package:dsh_app/plugins/seams/seams.dart';
import 'package:dsh_app/state/plugin_config/plugin_config_state.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_app/ui/common/search_capsule.dart';
import 'package:dsh_app/ui/plugins/config/plugin_config_page.dart';
import 'package:dsh_app/ui/plugins/config/plugin_settings_page.dart';
import 'package:dsh_app/ui/plugins/plugin_detail_sheet.dart';
import 'package:dsh_app/ui/plugins/seats/seat_links.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_app/ui/web/web_target.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../engine_settings/support.dart';
import 'plugin_config_memory.dart';
import 'support.dart';

const _package = '@acme/dsh-weather';

class _DelayedConfig extends MemoryPluginConfigApi {
  _DelayedConfig(super.entries);

  Completer<void> pending = Completer<void>();
  bool fail = false;

  void release() => pending.complete();

  @override
  Future<PluginConfigCatalog> describe() async {
    await pending.future;
    if (fail) throw StateError('fixture configuration read failed');
    return super.describe();
  }
}

Finder _settingsRow() => find.descendant(
  of: find.byType(BundleSheet),
  matching: find.byWidgetPredicate((w) => w is ListPageRow && w.icon == AppIcons.configure),
);

Future<ProviderContainer> _open(
  WidgetTester tester,
  PluginConfigApi? api,
  List<DshWebTarget> opened, {
  bool shortcut = false,
  bool web = true,
}) async {
  final host = FakeSettingsHost()..bundles = [configBundles()[2]];
  final client = DshClient.withCarrier(host);
  addTearDown(client.close);
  final bundle = PluginBundle.fromJson(host.bundles.single);
  await pumpPage(
    tester,
    shortcut
        ? const PluginSettingsPage()
        : Builder(
            builder: (context) => Center(
              child: TextButton(onPressed: () => showBundleSheet(context, bundle), child: const Text('open')),
            ),
          ),
    overrides: [
      ...engineOverrides(client),
      pluginConfigApiProvider.overrideWithValue(api),
      seatInventoryProvider.overrideWithValue(
        SeatInventory(
          tier: ClientInventoryTier.bridge,
          routeGuard: true,
          webReachable: web,
          packages: const {
            _package: PluginClientInfo(
              package: _package,
              hasClient: true,
              installed: true,
              enabled: true,
              rowIds: ['weather'],
            ),
          },
          occupancy: const {
            Slots.bundleConfig: [SlotOccupant(slot: Slots.bundleConfig, package: _package, cell: _package)],
          },
        ),
      ),
      islandBudgetProvider.overrideWithValue(const NoIslandBudget()),
      seatWebOpenerProvider.overrideWithValue((context, ref, target) => opened.add(target)),
    ],
  );
  if (!shortcut) await tester.tap(find.text('open'));
  await flush(tester);
  return ProviderScope.containerOf(tester.element(find.byType(shortcut ? PluginSettingsPage : BundleSheet)));
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('plugin settings shortcut waits for the form, filters locally, then opens it once', (tester) async {
    final api = _DelayedConfig([weatherEntry()]);
    final opened = <DshWebTarget>[];
    await _open(tester, api, opened, shortcut: true);
    expect(find.text('网页版'), findsNothing);
    api.release();
    await flush(tester);
    final search = find.byType(SearchCapsule);
    await tester.enterText(search, 'missing');
    await tester.pump();
    expect(find.text('没有匹配的设置'), findsOneWidget);
    await tester.enterText(search, '  Acme  ');
    await tester.pump();
    expect(find.text('网页版'), findsNothing);
    await tester.tap(find.widgetWithText(ListPageRow, '天气'));
    await flush(tester);
    expect(find.byType(PluginConfigPage), findsOneWidget);
    expect(opened, isEmpty);
  });

  for (final reachable in [true, false]) {
    testWidgets('settings shortcut only exposes reachable web destinations (web: $reachable)', (tester) async {
      final api = _DelayedConfig([])..release();
      final opened = <DshWebTarget>[];
      await _open(tester, api, opened, shortcut: true, web: reachable);
      if (reachable) {
        await tester.tap(find.text('网页版'));
        expect(opened.single.pluginPackage, _package);
        expect(opened.single.pluginItem, ['天气', 'Weather', _package]);
      } else {
        expect(find.text('网页版'), findsNothing);
        expect(find.text('没有可设置的项'), findsOneWidget);
        expect(opened, isEmpty);
      }
    });
  }

  testWidgets('a pending configuration cannot send an early settings tap to DSH Web', (tester) async {
    final api = _DelayedConfig([weatherEntry()]);
    final opened = <DshWebTarget>[];
    final container = await _open(tester, api, opened);
    expect(container.read(pluginConfigProvider).isLoading, isTrue);
    expect(container.read(pluginConfigProvider).hasValue, isFalse);
    final pending = tester.widget<ListPageRow>(_settingsRow());
    await tester.tap(_settingsRow());
    final earlyOpens = opened.length;

    api.release();
    await flush(tester);
    expect(container.read(pluginConfigProvider).value!.isPlugin('weather'), isTrue);
    await tester.tap(_settingsRow());
    await flush(tester);
    expect(find.byType(PluginConfigPage), findsOneWidget);
    expect(earlyOpens, 0);
    expect(pending.onTap, isNull);
    expect(pending.meta, '正在加载');
  });

  testWidgets('a confirmed catalog without fields retains the web settings entry', (tester) async {
    final api = _DelayedConfig([]);
    final opened = <DshWebTarget>[];
    await _open(tester, api, opened);
    api.release();
    await flush(tester);
    expect(tester.widget<ListPageRow>(_settingsRow()).meta, '网页版');
    await tester.tap(_settingsRow());
    expect(opened.single.pluginItem, ['天气', 'Weather', _package]);
  });

  testWidgets('a failed first read retains the web settings fallback', (tester) async {
    final api = _DelayedConfig([])..fail = true;
    final opened = <DshWebTarget>[];
    final container = await _open(tester, api, opened);
    api.release();
    await flush(tester);
    expect(container.read(pluginConfigProvider).hasError, isTrue);
    expect(tester.widget<ListPageRow>(_settingsRow()).meta, '网页版');
    await tester.tap(_settingsRow());
    expect(opened.single.pluginItem, ['天气', 'Weather', _package]);
  });

  testWidgets('an unavailable configuration source retains the web settings fallback', (tester) async {
    final opened = <DshWebTarget>[];
    final container = await _open(tester, null, opened);
    expect(container.read(pluginConfigProvider).isLoading, isFalse);
    expect(container.read(pluginConfigProvider).hasValue, isTrue);
    expect(container.read(pluginConfigProvider).value, isNull);
    expect(tester.widget<ListPageRow>(_settingsRow()).meta, '网页版');
    await tester.tap(_settingsRow());
    expect(opened.single.pluginItem, ['天气', 'Weather', _package]);
  });

  for (final hasFields in [true, false]) {
    testWidgets('a refresh keeps a known ${hasFields ? 'native' : 'web'} settings entry usable', (tester) async {
      final api = _DelayedConfig(hasFields ? [weatherEntry()] : [])..release();
      final opened = <DshWebTarget>[];
      final container = await _open(tester, api, opened);
      api.pending = Completer<void>();
      container.invalidate(pluginConfigProvider);
      await flush(tester);
      expect(container.read(pluginConfigProvider).isLoading, isTrue);
      expect(container.read(pluginConfigProvider).hasValue, isTrue);
      final refreshing = tester.widget<ListPageRow>(_settingsRow());
      await tester.tap(_settingsRow());
      await flush(tester);
      expect(refreshing.onTap, isNotNull);
      if (hasFields) {
        expect(find.byType(PluginConfigPage), findsOneWidget);
        expect(refreshing.meta, isNull);
        expect(opened, isEmpty);
      } else {
        expect(refreshing.meta, '网页版');
        expect(opened.single.pluginItem, ['天气', 'Weather', _package]);
      }
      api.release();
      await flush(tester);
    });
  }
}

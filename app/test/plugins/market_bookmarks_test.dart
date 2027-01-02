import 'package:dsh_app/state/plugins/market_bookmarks.dart';
import 'package:dsh_app/ui/plugins/market_tab.dart';
import 'package:dsh_app/ui/plugins/plugin_detail_sheet.dart';
import 'package:dsh_app/ui/plugins/plugins_screen.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import 'support/fake_plugin_host.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('bookmarks follow exact package names in the active index and survive a restart', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(await container.read(marketBookmarksProvider.future), isEmpty);
    final save = container.read(marketBookmarksProvider.notifier);
    await save.put('@someone/dsh-weather', '生活');
    await save.put('@dsh-go/media', '');
    await save.put('@another/dsh-weather', '工具');
    final after = ProviderContainer();
    addTearDown(after.dispose);
    final saved = await after.read(marketBookmarksProvider.future);
    expect(saved, {'@someone/dsh-weather': '生活', '@dsh-go/media': '', '@another/dsh-weather': '工具'});
    final original = officialFixtureMarket();
    final entries = original.onlyPackages(saved.keys.toSet()).entries;
    expect(entries.map((e) => e.name), ['@dsh-go/media', '@someone/dsh-weather']);
    expect(entries.last, same(original.byName['@someone/dsh-weather']));
    await after.read(marketBookmarksProvider.notifier).put('@someone/dsh-weather', '工具');
    await after.read(marketBookmarksProvider.notifier).put('@another/dsh-weather', null);
    after.invalidate(marketBookmarksProvider);
    expect(await after.read(marketBookmarksProvider.future), {'@someone/dsh-weather': '工具', '@dsh-go/media': ''});
  });

  testWidgets('save, cancel and remove from a custom folder without installing on a narrow phone', (tester) async {
    usePhoneView(tester);
    tester.view.physicalSize = const Size(640, 1688);
    final carrier = FakePluginCarrier();
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    carrier.handlers['pluginManager/listBundles'] = (_) => sampleBundles;
    await tester.pumpWidget(
      testApp(
        const PluginsScreen(initialTab: PluginsTab.market),
        overrides: pluginOverrides(fakeHost(client), official: () async => officialFixtureMarket()),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> tap(Finder target) async {
      await tester.tap(target.hitTestable().first);
      await tester.pumpAndSettle();
    }

    final weather = find.widgetWithText(MarketCard, '天气');
    final bookmarks = find.byTooltip('我的收藏');
    expect(find.text('我的收藏'), findsNothing);
    await tap(weather);
    await tap(bookmarks);
    await tap(find.text('新建收藏夹'));
    await tester.enterText(find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField)), '生活');
    await tap(find.text('保存'));
    expect(find.byIcon(AppIcons.bookmarkActive), findsOneWidget);
    await tap(bookmarks);
    await tap(find.text('新建收藏夹'));
    await tap(find.text('取消'));
    expect(find.text('生活').hitTestable(), findsOneWidget);
    await tap(find.text('生活'));
    await tap(find.descendant(of: find.byType(MarketPluginSheet), matching: find.byTooltip('关闭')));
    expect(find.byType(MarketPluginSheet), findsNothing);
    expect(find.text('生活'), findsOneWidget);
    await tester.tap(find.widgetWithText(ChoiceChip, '生活'));
    await tester.pumpAndSettle();
    expect(weather, findsOneWidget);
    expect(find.byType(MarketCard), findsOneWidget);
    await tap(weather);
    await tap(bookmarks);
    await tap(find.text('取消收藏'));
    await tap(find.descendant(of: find.byType(MarketPluginSheet), matching: find.byTooltip('关闭')));
    expect(find.text('生活'), findsNothing);
    expect(find.byType(MarketCard), findsAtLeastNWidgets(2));
    expect(carrier.calls.where((call) => call.$1.contains('install')), isEmpty);
  });
}

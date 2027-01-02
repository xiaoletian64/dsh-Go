import 'dart:async';

import 'package:dsh_app/state/app_mode_state.dart';
import 'package:dsh_app/state/bots_state.dart';
import 'package:dsh_app/tavern/tavern_preview.dart';
import 'package:dsh_app/tavern/tavern_provider.dart';
import 'package:dsh_app/ui/bots/bots_page.dart';
import 'package:dsh_app/ui/fx/waves/wave_stage.dart';
import 'package:dsh_app/ui/modes/mode_switch.dart';
import 'package:dsh_app/ui/tavern/tavern_home_page.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/test_fonts.dart';

class _OfflineBots extends DsBotController {
  @override
  DsBotStatus build() => const DsBotStatus(availability: DsBotAvailability.offline);
}

Widget _app(Widget home) => ProviderScope(
  overrides: [
    tavernProvider.overrideWith((ref) => PreviewTavern(tick: const Duration(milliseconds: 1))),
    dsBotProvider.overrideWith(_OfflineBots.new),
  ],
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: withTestFonts(buildLightTheme()),
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: home,
  ),
);

void main() {
  testWidgets('a launch opens straight into the startup mode, and back lands in 工作', (tester) async {
    SharedPreferences.setMockInitialValues({AppModeController.key: 'tavern'});
    await tester.pumpWidget(_app(const ModeLaunch(child: Text('工作首页'))));
    await tester.pumpAndSettle();

    expect(find.byType(TavernHomePage), findsOneWidget);
    expect(find.text('林晚'), findsOneWidget);

    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    expect(find.byType(TavernHomePage), findsNothing);
    expect(find.text('工作首页'), findsOneWidget);
  });

  testWidgets('DS Bot opens from the launch preference even before a host connects, then switches to work', (tester) async {
    SharedPreferences.setMockInitialValues({AppModeController.key: 'bots'});
    await tester.pumpWidget(_app(const ModeLaunch(child: Text('工作首页'))));
    await tester.pumpAndSettle();
    expect(find.byType(BotsPage), findsOneWidget);
    await tester.tap(find.byTooltip('切换模式'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('mode-row-bots')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('mode-row-work')));
    await tester.pumpAndSettle();
    expect(find.byType(BotsPage), findsNothing);
    expect(find.text('工作首页'), findsOneWidget);
  });

  testWidgets('a rapid tavern switch opens one animated page and can return and reopen', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(WavePrograms.load);
    await tester.pumpWidget(_app(const Scaffold(body: Text('工作首页'))));
    await tester.pumpAndSettle();
    final home = tester.element(find.text('工作首页'));
    final navigator = Navigator.of(home);
    for (var i = 0; i < 2; i++) {
      openAppMode(home, AppMode.tavern);
      openAppMode(home, AppMode.tavern);
      await tester.pumpAndSettle();
      expect(find.byType(TavernHomePage, skipOffstage: false), findsOneWidget);
      expect(find.text('林晚'), findsOneWidget);
      navigator.pop();
      await tester.pumpAndSettle();
      expect(find.byType(TavernHomePage, skipOffstage: false), findsNothing);
      expect(find.text('工作首页'), findsOneWidget);
    }
  });

  testWidgets('returning to work cancels the tavern opening while the mode sheet leaves', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(_app(const Scaffold(body: Text('工作首页'))));
    await tester.pumpAndSettle();
    final home = tester.element(find.text('工作首页'));
    unawaited(showModeSheet(home, current: AppMode.work));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('mode-row-tavern')));
    openAppMode(home, AppMode.work);
    await tester.pumpAndSettle();
    expect(find.byType(TavernHomePage, skipOffstage: false), findsNothing);
    expect(find.text('工作首页'), findsOneWidget);
  });

  testWidgets('工作 as the startup mode shows the home and opens nothing', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(_app(const ModeLaunch(child: Text('工作首页'))));
    await tester.pumpAndSettle();

    expect(find.text('工作首页'), findsOneWidget);
    expect(find.byType(TavernHomePage), findsNothing);
  });

  testWidgets('the 模式 sheet opens a mode and keeps the startup choice', (tester) async {
    SharedPreferences.setMockInitialValues({});
    AppMode? opened;
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: ModeSheet(current: AppMode.work, onOpen: (mode) => opened = mode),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('工作'), findsWidgets);
    expect(find.text('伙伴小屋'), findsOneWidget);
    expect(find.text('酒馆'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('mode-row-tavern')));
    expect(opened, AppMode.tavern);

    // 启动时进入 › 酒馆.
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('mode-startup')), matching: find.text('酒馆')));
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(AppModeController.key), 'tavern');
  });
}

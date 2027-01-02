import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/update_state.dart';
import 'package:dsh_app/ui/update/update_tiles.dart';
import 'package:dsh_app/update/release.dart';
import 'package:dsh_app/update/update_config.dart';
import 'package:dsh_app/update/version.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart';

class _Updates extends AppUpdateController {
  bool savingWorks = true;
  Future<void>? saveDelay;
  final saved = <UpdateSourcePreference>[];

  @override
  AppUpdateState build() => const AppUpdateState(loaded: true, current: AppVersion(1, 2, 3), flavor: ApkFlavor.arm64);

  @override
  Future<bool> setDownloadSource(UpdateSourcePreference preference) async {
    await saveDelay;
    if (!savingWorks) return false;
    saved.add(preference);
    state = state.copyWith(sourcePreference: preference);
    return true;
  }
}

void main() {
  Future<_Updates> mount(
    WidgetTester tester, {
    Brightness brightness = Brightness.light,
    bool animations = false,
  }) async {
    usePhoneSurface(tester);
    final controller = _Updates();
    await tester.pumpWidget(
      goldenApp(
        home: const Scaffold(body: SingleChildScrollView(child: AppUpdateTiles())),
        brightness: brightness,
        animations: animations,
        overrides: [
          appUpdateProvider.overrideWith(() => controller),
          updateSourcesProvider.overrideWithValue(buildUpdateSources()),
        ],
      ),
    );
    return controller;
  }

  Future<void> press(WidgetTester tester, String label) async {
    final target = find.text(label).last;
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  testWidgets('cancel leaves the saved setting unchanged, invalid input and failed saves stay editable', (
    tester,
  ) async {
    final updates = await mount(tester);
    await press(tester, '更新下载源');
    await press(tester, '自定义 GitHub 代理');
    await tester.enterText(find.byType(TextField), 'http://proxy.example');
    await press(tester, '完成');
    expect(find.textContaining('请输入 HTTPS'), findsOneWidget);
    expect(updates.saved, isEmpty);
    await tester.enterText(find.byType(TextField), 'https://proxy.example/github');
    updates.savingWorks = false;
    await press(tester, '完成');
    expect(find.text('没能保存，请重试'), findsOneWidget);
    Navigator.of(tester.element(find.byType(TextField))).pop();
    await tester.pumpAndSettle();
    expect(updates.saved, isEmpty);
    expect(find.text('自动'), findsOneWidget);
  });

  testWidgets('finishing a save after dismissal leaves the settings page open', (tester) async {
    final updates = await mount(tester, animations: true);
    final done = Completer<void>();
    updates.saveDelay = done.future;
    final navigator = Navigator.of(tester.element(find.byType(AppUpdateTiles)));
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => const Scaffold(body: SingleChildScrollView(child: AppUpdateTiles())),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await press(tester, '更新下载源');
    await press(tester, '官方源');
    await press(tester, '完成');
    expect(updates.saved, isEmpty);
    navigator.pop();
    done.complete();
    await tester.idle();
    await tester.pumpAndSettle();
    expect(updates.saved.single.id, 'official');
    expect(navigator.canPop(), isTrue);
    expect(find.text('更新下载源'), findsOneWidget);
  });

  testWidgets('English presets stay reachable in a narrow window with large text', (tester) async {
    AppLocale.use(AppLocale.en);
    addTearDown(() => AppLocale.use(AppLocale.zhCN));
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final updates = await mount(tester);
    tester.view.physicalSize = const Size(640, 1280);
    await tester.pumpAndSettle();
    await press(tester, 'Update download source');
    await press(tester, 'ghfast.top');
    await press(tester, 'Done');
    expect(updates.saved.single.id, 'ghfast');
    await press(tester, 'Update download source');
    await press(tester, 'Automatic');
    await press(tester, 'Done');
    expect(updates.saved.last.id, 'auto');
  });

  testWidgets('keeps the previous proxy after selecting official sources, even with the keyboard up', (tester) async {
    final updates = await mount(tester, brightness: Brightness.dark);
    await press(tester, '更新下载源');
    await press(tester, '自定义 GitHub 代理');
    await tester.enterText(find.byType(TextField), ' https://proxy.example/github// ');
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    await press(tester, '完成');
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(updates.saved.single.customPrefix, 'https://proxy.example/github/');
    expect(find.text('proxy.example'), findsOneWidget);
    await press(tester, '更新下载源');
    await press(tester, '官方源');
    await press(tester, '完成');
    expect(updates.saved.last.stored, ['official', 'https://proxy.example/github/']);
    await press(tester, '更新下载源');
    await press(tester, '自定义 GitHub 代理');
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'https://proxy.example/github/');
  });
}

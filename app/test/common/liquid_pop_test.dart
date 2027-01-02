// How dialogs, notices and a computer's sheets come and go: out of a smaller size with a little
// give, and away by drawing in while fading, never at once.

import 'dart:async';

import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/ui/common/app_messenger.dart';
import 'package:dsh_app/ui/common/app_sheet.dart';
import 'package:dsh_app/ui/common/confirm_dialog.dart';
import 'package:dsh_app/ui/common/liquid_pop.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';

const _frame = Duration(milliseconds: 16);

({double x, double y, double opacity}) _look(WidgetTester tester) {
  final pop = find.byType(LiquidPop);
  final scale = tester.widget<Transform>(find.descendant(of: pop, matching: find.byType(Transform)).first).transform;
  final opacity = tester.widget<Opacity>(find.descendant(of: pop, matching: find.byType(Opacity)).first).opacity;
  return (x: scale.storage[0], y: scale.storage[5], opacity: opacity);
}

Future<BuildContext> _page(WidgetTester tester, {bool fluid = true, bool still = false}) async {
  usePhoneView(tester);
  if (still) {
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
  }
  late BuildContext page;
  await tester.pumpWidget(
    // Over the navigator, as in the app.
    AppMotionScope(
      fluid: fluid,
      child: testApp(
        AppMessenger(
          child: Scaffold(
            body: Builder(
              builder: (context) {
                page = context;
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      ),
    ),
  );
  return page;
}

Future<List<({double x, double y, double opacity})>> _run(WidgetTester tester) async {
  final looks = <({double x, double y, double opacity})>[];
  for (var i = 0; i < 60 && find.byType(LiquidPop).evaluate().isNotEmpty; i++) {
    looks.add(_look(tester));
    await tester.pump(_frame);
  }
  return looks;
}

void _confirm(BuildContext page) => unawaited(showConfirm(page, title: '删除这个对话？', action: '删除', danger: true));
void _notice(BuildContext page) =>
    ScaffoldMessenger.of(page).showSnackBar(const SnackBar(content: Text('已归档'), duration: Duration(seconds: 2)));

void main() {
  for (final (name, show) in [('dialog', _confirm), ('notice', _notice)]) {
    testWidgets('a $name swells past its size a little and settles', (tester) async {
      show(await _page(tester));
      await tester.pump();
      await tester.pump(_frame);
      final looks = await _run(tester);
      expect(looks.first.x, lessThan(0.95));
      expect(looks.first.opacity, lessThan(0.5));
      expect(looks.map((l) => l.y).reduce((a, b) => a > b ? a : b), inInclusiveRange(1.005, 1.05));
      expect(looks.map((l) => l.opacity), everyElement(inInclusiveRange(0, 1)));
      // A drop: for a moment taller and wider are not the same.
      expect(looks.any((l) => (l.x - l.y).abs() > 0.008), isTrue);
      expect(looks.last.x, moreOrLessEquals(1, epsilon: 0.005));
      expect(looks.last.y, moreOrLessEquals(1, epsilon: 0.005));
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });

    testWidgets('without the fluid tier a $name only grows', (tester) async {
      show(await _page(tester, fluid: false));
      await tester.pump();
      await tester.pump(_frame);
      final looks = await _run(tester);
      expect(looks.first.x, lessThan(1));
      expect(looks.every((l) => l.x <= 1.0001 && l.y <= 1.0001), isTrue);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });

    testWidgets('with animations off a $name is simply there', (tester) async {
      show(await _page(tester, still: true));
      await tester.pump();
      await tester.pump(_frame);
      expect(_look(tester), (x: 1.0, y: 1.0, opacity: 1.0));
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });
  }

  testWidgets('closed halfway in, a dialog goes on from the size it has', (tester) async {
    final page = await _page(tester);
    _confirm(page);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    final before = _look(tester);
    Navigator.of(page, rootNavigator: true).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    final after = _look(tester);
    expect(after.x, moreOrLessEquals(before.x, epsilon: 0.01));
    expect(after.opacity, moreOrLessEquals(before.opacity, epsilon: 0.05));
    await tester.pumpAndSettle();
    expect(find.byType(LiquidPop), findsNothing);
  });

  testWidgets('a dialog is gone within its exit time, and the page can be touched', (tester) async {
    final page = await _page(tester);
    _confirm(page);
    await tester.pumpAndSettle();
    Navigator.of(page, rootNavigator: true).pop();
    await tester.pump();
    await tester.pump(LiquidPop.exit + _frame);
    await tester.pump();
    expect(find.byType(LiquidPop), findsNothing);
  });

  testWidgets('a notice tapped away fades instead of vanishing', (tester) async {
    _notice(await _page(tester));
    await tester.pumpAndSettle();
    await tester.tap(find.text('已归档'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(_look(tester).opacity, inExclusiveRange(0, 1));
    expect(_look(tester).x, lessThan(1));
    await tester.pumpAndSettle();
    expect(find.text('已归档'), findsNothing);
  });

  testWidgets('a sheet on a computer comes the same way', (tester) async {
    debugDesktop = true;
    addTearDown(() => debugDesktop = false);
    final page = await _page(tester);
    unawaited(showAppSheet<void>(page, builder: (_) => const SizedBox(height: 200, child: Text('弹层'))));
    await tester.pump();
    await tester.pump(_frame);
    final looks = await _run(tester);
    expect(looks.first.x, lessThan(1));
    expect(looks.any((l) => l.y > 1.002), isTrue);
    expect(looks.last.y, moreOrLessEquals(1, epsilon: 0.005));
  });
}

// The one confirm dialog: what each way out answers, and where its two keys stand.

import 'package:dsh_app/ui/common/confirm_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';

void main() {
  Future<List<bool>> open(
    WidgetTester tester, {
    String action = '删除',
    bool danger = true,
    Brightness brightness = Brightness.light,
  }) async {
    usePhoneView(tester);
    final answers = <bool>[];
    await tester.pumpWidget(
      testApp(
        brightness: brightness,
        Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () async => answers.add(
                  await showConfirm(
                    context,
                    title: '删除这个对话？',
                    body: '删除后无法恢复，工作区文件会保留。',
                    action: action,
                    danger: danger,
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return answers;
  }

  testWidgets('only the action answers yes', (tester) async {
    final answers = await open(tester);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(10, 100));
    await tester.pumpAndSettle();
    expect(answers, [true, false, false]);
  });

  testWidgets('the keys are equal and as far from both sides', (tester) async {
    await open(tester);
    final card = tester.getRect(find.descendant(of: find.byType(Dialog), matching: find.byType(Material)).first);
    final no = tester.getRect(find.widgetWithText(FilledButton, '取消'));
    final yes = tester.getRect(find.widgetWithText(FilledButton, '删除'));
    expect(no.size, yes.size);
    expect(no.top, yes.top);
    expect(no.left - card.left, moreOrLessEquals(card.right - yes.right, epsilon: 0.01));
  });

  testWidgets('a long action gets a line of its own, over 取消', (tester) async {
    await open(tester, action: 'Stop the engine and restart it', danger: false);
    expect(tester.takeException(), isNull);
    final no = tester.getRect(find.widgetWithText(FilledButton, '取消'));
    final yes = tester.getRect(find.widgetWithText(FilledButton, 'Stop the engine and restart it'));
    expect(yes.bottom, lessThan(no.top));
    expect(yes.width, no.width);
  });

  for (final brightness in Brightness.values) {
    testWidgets('golden: ${brightness.name}', (tester) async {
      await open(tester, brightness: brightness);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/confirm_dialog_${brightness.name}.png'));
    });
  }
}

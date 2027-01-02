import 'dart:async';

import 'package:dsh_app/l10n/gen/app_localizations.dart';
import 'package:dsh_app/ui/companion/companion_form_sheet.dart';
import 'package:dsh_app/ui/companion/companion_task_sheets.dart';
import 'package:dsh_app/ui/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late BuildContext page;
  Future<void> host(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(
      theme: buildLightTheme(),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh'),
      home: Builder(
        builder: (context) {
          page = context;
          return const Scaffold();
        },
      ),
    ),
  );
  Future<void> beside(WidgetTester tester) async {
    await tester.tapAt(const Offset(200, 10));
    await tester.pumpAndSettle();
  }

  testWidgets('a task edit closes beside it untouched, asks once something changed, and saves what was set', (
    tester,
  ) async {
    await host(tester);
    final saved = <CompanionTaskEdits>[];
    var ok = false;
    Future<void> open() async {
      unawaited(
        showCompanionTaskEdit(
          page,
          name: ('文件名', '旧.xlsx'),
          deadlineAtMs: DateTime(2026, 11, 21, 8).millisecondsSinceEpoch,
          afterExit: 'continue',
          allowQueue: false,
          inputs: '重新选',
          save: (_, edits, failed) async {
            saved.add(edits);
            if (!ok) failed('没办成');
            return ok;
          },
        ),
      );
      await tester.pumpAndSettle();
    }

    await open();
    await beside(tester);
    expect(find.byType(CompanionFormSheet), findsNothing);

    await open();
    await tester.tap(find.text('离开也接着做'));
    await tester.pumpAndSettle();
    await beside(tester);
    expect(find.text('放弃修改？'), findsOneWidget);
    await tester.tap(find.text('继续编辑'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('不设截止时间'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('companion-task-deadline')), findsNothing);

    // A failure is said in the sheet, which stays with what was set.
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('没办成'), findsOneWidget);
    ok = true;
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(CompanionFormSheet), findsNothing);
    expect(saved, hasLength(2));
    expect((saved.last.afterExit, saved.last.clearDeadline, saved.last.name), ('pause', true, '旧.xlsx'));
    expect(saved.first, saved.last);
  });

  testWidgets('a pick resolves to its row, to nothing beside it, and a row that is off does not answer', (
    tester,
  ) async {
    await host(tester);
    Future<int?> open() => showCompanionPick<int>(
      page,
      title: '选一个',
      options: const [CompanionPick(1, '甲'), CompanionPick(2, '乙', enabled: false)],
    );
    var picked = open();
    await tester.pumpAndSettle();
    await tester.tap(find.text('乙'));
    await tester.pumpAndSettle();
    expect(find.text('选一个'), findsOneWidget);
    await tester.tap(find.text('甲'));
    await tester.pumpAndSettle();
    expect(await picked, 1);
    picked = open();
    await tester.pumpAndSettle();
    await beside(tester);
    expect(await picked, isNull);
  });
}

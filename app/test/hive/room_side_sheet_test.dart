// 蜂巢房间:消息列表还在滚时按停横滑宽表格,归表格,不带出右侧栏。

import 'package:dsh_app/state/hive_state.dart';
import 'package:dsh_app/ui/hive/hive_page.dart' show hiveClockProvider;
import 'package:dsh_app/ui/hive/hive_recipient.dart';
import 'package:dsh_app/ui/hive/room_page.dart';
import 'package:dsh_app/ui/hive/room_side.dart';
import 'package:dsh_app/ui/hive/room_talk.dart';
import 'package:dsh_client/dsh_client.dart' show RoomRecord;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import 'hive_sample.dart';

String _table(int columns) =>
    '| ${List.generate(columns, (i) => 'column $i').join(' | ')} |\n'
    '|${' --- |' * columns}\n'
    '| ${List.generate(columns, (i) => 'value $i').join(' | ')} |';

typedef _Room = ({ScrollPosition list, ScrollPosition table, Finder grid});

/// A room with a table of [columns] in the middle of the talk. Past 320 characters they would come folded.
Future<_Room> _open(WidgetTester tester, int columns) async {
  usePhoneView(tester);
  final sources = hiveSampleTalk(more: 4);
  final words = [_table(columns), for (var i = 0; i < 4; i++) 'closing words $i'];
  for (final (i, text) in words.indexed) {
    sources.last.view.rooms['r4']!.know(
      RoomRecord.fromJson({
        'id': '${100 + i}.pc.${100 + i}',
        'at': [100 + i, 'pc'],
        'time': hiveNow,
        'by': 'claude',
        'say': text,
        'to': ['you'],
      })!,
    );
  }
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        hiveSourcesProvider.overrideWith((ref) => sources),
        hiveClockProvider.overrideWithValue(() => hiveNow),
      ],
      child: MaterialApp(
        theme: testTheme(Brightness.light),
        locale: const Locale('zh', 'CN'),
        supportedLocales: const [Locale('zh', 'CN')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: const RoomPage(room: 'r4'),
      ),
    ),
  );
  await pumpFrames(tester, 40);
  final grid = find.descendant(of: find.byType(RoomTalk), matching: find.byType(Table));
  final around = tester.stateList<ScrollableState>(find.ancestor(of: grid, matching: find.byType(Scrollable)));
  return (
    list: around.firstWhere((s) => s.position.axis == Axis.vertical).position,
    table: around.firstWhere((s) => s.position.axis == Axis.horizontal).position,
    grid: grid,
  );
}

/// On the table's first rows, wherever the list has taken it.
Offset _on(WidgetTester tester, _Room room) {
  final at = tester.getTopLeft(room.grid) + Offset(tester.getSize(room.grid).width.clamp(0, 300) / 2, 60);
  expect(tester.getRect(find.byType(RoomTalk)).contains(at), isTrue);
  return at;
}

Future<void> _coast(WidgetTester tester, _Room room) async {
  await tester.flingFrom(_on(tester, room), const Offset(0, 60), 900);
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pump(const Duration(milliseconds: 50));
  expect(room.list.isScrollingNotifier.value, isTrue);
}

Future<void> _pull(WidgetTester tester, Offset from, double dx) async {
  final finger = await tester.startGesture(from);
  for (var i = 0; i < 30; i++) {
    await finger.moveBy(Offset(dx, 0));
    await tester.pump(const Duration(milliseconds: 16));
  }
  await finger.up();
  await pumpFrames(tester, 20);
}

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('列表还在滚,横滑宽表格只动表格', (tester) async {
    final room = await _open(tester, 8);
    await _coast(tester, room);
    await _pull(tester, _on(tester, room), -6);
    expect(find.byType(RoomSide), findsNothing);
    expect(room.table.pixels, greaterThan(90));
  });

  testWidgets('列表还在滚,没溢出的表格上照旧拉出侧栏', (tester) async {
    final room = await _open(tester, 2);
    expect(room.table.maxScrollExtent, 0);
    await _coast(tester, room);
    await _pull(tester, _on(tester, room), -10);
    expect(find.byType(RoomSide), findsOneWidget);
  });

  testWidgets('列表还在滚,从选人的圆键起手仍不拉出侧栏', (tester) async {
    final room = await _open(tester, 8);
    await _coast(tester, room);
    await _pull(tester, tester.getCenter(find.byType(HiveDial)), -6);
    expect(find.byType(RoomSide), findsNothing);
    expect(room.table.pixels, 0);
  });
}

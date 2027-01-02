import 'package:dsh_app/state/hive_state.dart';
import 'package:dsh_app/ui/hive/hive_map.dart';
import 'package:dsh_app/ui/hive/hive_map_parts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart' show testApp;
import 'hive_sample.dart';

void main() {
  testWidgets('crowded combs share space across agents and a picked session can surface', (tester) async {
    final cells = <String, HiveCell>{
      HiveCell.you: const HiveCell(id: HiveCell.you, device: 0, agent: HiveCell.you, name: 'You'),
    };
    for (final (agent, count) in [('claude', 6), ('codex', 7), ('opencode', 2), ('dsh', 6)]) {
      for (var i = 0; i < count; i++) {
        final id = '$agent-$i';
        cells[id] = HiveCell(id: id, device: 0, agent: agent, name: id, session: id);
      }
    }
    final model = HiveModel(devices: [hiveSample().first], cells: cells, rooms: const [], events: const []);
    int? opened;
    Future<void> show({String? picked}) async {
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: SizedBox(
              width: 280,
              child: HiveMap(model: model, height: 310, picked: picked, onPickDevice: (index) => opened = index),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
    }

    List<String> visible() => [
      for (final mark in tester.widgetList<HiveCellMark>(find.byType(HiveCellMark))) mark.cell.id,
    ];
    await show();
    expect(visible(), [
      'you',
      'claude-0',
      'claude-1',
      'claude-2',
      'codex-0',
      'codex-1',
      'opencode-0',
      'opencode-1',
      'dsh-0',
      'dsh-1',
    ]);
    expect(find.text('+12'), findsOneWidget);
    await tester.tap(find.text('+12'));
    expect(opened, 0);
    await show(picked: 'dsh-5');
    expect(visible(), containsAll(['you', 'claude-0', 'codex-0', 'opencode-0', 'dsh-5']));
    expect(visible(), hasLength(10));
    expect(model.cells, hasLength(22));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

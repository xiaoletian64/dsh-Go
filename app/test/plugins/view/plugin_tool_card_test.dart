// Tool cards: a plugin tool's `presentationMeta` returns
// {"dsh-go/view": View}; DSH stores it as `tool/result.data.meta`; the app
// draws it in the tool row (docs/design/native-plugins-views.md §8).

import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/ui/chat/tool_view.dart';
import 'package:dsh_app/ui/chat/widgets/stream_row.dart';
import 'package:dsh_app/ui/chat/widgets/tool_row.dart';
import 'package:dsh_app/ui/plugins/view/plugin_view.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fixtures.dart';
import 'support.dart';

Future<void> _noRespond(ApprovalRequest _, ApprovalDecision _) async {}

const _args = {'city': '东京', 'days': 3};

ToolChatItem weather(String id, {Object? meta, ToolStatus status = ToolStatus.succeeded}) =>
    tool(id, 'weather_forecast', _args, status: status, result: '{"city":"东京","high":21}', meta: meta);

Future<void> pumpRows(
  WidgetTester tester,
  List<ToolChatItem> items, {
  ToolCardPlacement card = ToolCardPlacement.inline,
}) async {
  usePhoneView(tester);
  await tester.pumpWidget(
    testApp(
      Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final item in items)
                ToolRow(key: ValueKey(item.callId), item: item, card: card, onRespond: _noRespond),
            ],
          ),
        ),
      ),
    ),
  );
  await pumpFrames(tester);
}

Future<void> expand(WidgetTester tester, String id) async {
  final header = find.descendant(of: find.byKey(ValueKey(id)), matching: find.byType(Row)).first;
  await tester.ensureVisible(header);
  await tester.pump();
  await tester.tap(header);
  await pumpFrames(tester, 12);
}

Finder inRow(String id, Finder f) => find.descendant(of: find.byKey(ValueKey(id)), matching: f);

/// The events DSH writes for one plugin tool call.
List<SessionLogEvent> events(Object? meta, {String name = 'weather_forecast', Map<String, Object?> args = _args}) => [
  for (final (seq, type, data) in [
    (1, 'turn/start', {'turn': 1}),
    (2, 'step/start', {'turn': 1, 'step': 1}),
    (3, 'tool/call', {'turn': 1, 'step': 1, 'callId': 'call-1', 'name': name, 'arguments': jsonEncode(args)}),
    (
      4,
      'tool/result',
      {
        'turn': 1,
        'step': 1,
        'message': {
          'id': 'm1',
          'role': 'tool',
          'toolCallId': 'call-1',
          'content': [
            {'type': 'text', 'text': '{"city":"东京","high":21}'},
          ],
        },
        'meta': ?meta,
      },
    ),
    (5, 'step/end', {'turn': 1, 'step': 1}),
    (
      6,
      'turn/end',
      {
        'turn': 1,
        'reason': {'kind': 'completed'},
      },
    ),
  ])
    SessionLogEvent.fromJson({'seq': seq, 'time': 1792700000000 + seq, 'type': type, 'data': data}),
];

ToolChatItem replayed(Object? meta, {String name = 'weather_forecast', Map<String, Object?> args = _args}) {
  final transcript = ChatTranscript();
  // Round-trip through JSON: what a reload of the session log hands the app.
  for (final e in events(meta, name: name, args: args)) {
    transcript.apply(
      SessionLogEvent.fromJson(
        jsonDecode(jsonEncode({'seq': e.seq, 'time': e.time.millisecondsSinceEpoch, 'type': e.type, 'data': e.data})),
      ),
    );
  }
  return transcript.items.whereType<ToolChatItem>().single;
}

void main() {
  setUpAll(loadTestFonts);

  group('Intelligent UI static tool cards', () {
    const card = {
      'title': 'Weather snapshot',
      'root': 'box',
      'components': [
        {
          'id': 'temp',
          'type': 'Stat',
          'props': {'label': 'High', 'value': '22°C'},
        },
        {
          'id': 'box',
          'type': 'Card',
          'children': ['temp', 'note'],
        },
        {
          'id': 'note',
          'type': 'Text',
          'props': {'text': 'Sunny'},
        },
      ],
    };
    const ok = {'ok': true, 'policy': {}};

    testWidgets('replays a successful ui_render call in the native row with its raw detail', (tester) async {
      final item = replayed(ok, name: 'ui_render', args: card);
      expect(ToolView.of(item).pluginTitle, 'Weather snapshot');
      expect(toolCardParse(item), same(toolCardParse(item)));
      await pumpRows(tester, [item]);
      expect(find.byType(PluginToolCard), findsOneWidget);
      expect(find.text('High'), findsOneWidget);
      expect(find.text('22°C'), findsOneWidget);
      await tester.tap(find.text('详情'));
      await pumpFrames(tester, 12);
      expect(find.byType(ToolDetail), findsOneWidget);
    });

    test('prefers native view, then the host-normalized tree, and accepts a saved ui definition', () {
      for (final key in ['normalized', 'ui']) {
        final item = tool('i', 'ui_render', const {}, meta: {...ok, key: card});
        expect(ToolView.of(item).pluginTitle, 'Weather snapshot');
      }
      final item = tool('i', 'ui_render', card, meta: {...ok, 'dsh-go/view': weatherCard});
      expect(ToolView.of(item).pluginTitle, '东京 · 未来 3 天');
      expect(hasToolCard(tool('i', 'ui_render', card, meta: {'ok': false})), isFalse);
      expect(hasToolCard(tool('i', 'ui_render', card, meta: ok, status: ToolStatus.failed)), isFalse);
      expect(hasToolCard(tool('i', 'other', card, meta: {...ok, 'ui': card})), isFalse);
    });

    testWidgets('static compositions preserve prose and catalog cards but never execute widget HTML', (tester) async {
      final blocks = [
        {'id': 'intro', 'type': 'markdown', 'text': 'Forecast'},
        {'id': 'summary', 'type': 'catalog', ...card},
      ];
      await pumpRows(tester, [tool('i', 'ui_compose', {'blocks': blocks}, meta: ok)]);
      for (final label in ['Forecast', 'Weather snapshot', '22°C']) {
        expect(find.textContaining(label, findRichText: true), findsOneWidget);
      }
      blocks.add({'id': 'widget', 'type': 'widget', 'html': '<button>Send</button>'});
      expect(hasToolCard(tool('i', 'ui_compose', {'blocks': blocks}, meta: ok)), isFalse);
      expect(hasToolCard(tool('i', 'ui_render_widget', card, meta: ok)), isFalse);
    });

    testWidgets('shows the saved values in layout, progress, ordered list and table components', (tester) async {
      final item = replayed(ok, name: 'ui_render', args: {
        'root': 'page',
        'components': [
          {'id': 'page', 'type': 'Stack', 'children': ['grid', 'divider', 'tasks', 'counts', 'note']},
          {
            'id': 'grid',
            'type': 'Grid',
            'props': {'columns': 2},
            'children': ['status', 'progress'],
          },
          {
            'id': 'status',
            'type': 'Badge',
            'props': {'text': 'Ready'},
          },
          {
            'id': 'progress',
            'type': 'Progress',
            'props': {'value': 3, 'max': 4},
          },
          {'id': 'divider', 'type': 'Divider'},
          {
            'id': 'tasks',
            'type': 'List',
            'props': {
              'ordered': true,
              'items': ['Check'],
            },
          },
          {
            'id': 'counts',
            'type': 'Table',
            'props': {
              'columns': ['City', 'Value'],
              'rows': [
                ['Berlin', 23],
              ],
            },
          },
          {
            'id': 'note',
            'type': 'Alert',
            'props': {'text': 'Pending review', 'tone': 'warning'},
          },
        ],
      });
      await pumpRows(tester, [item]);
      expect(find.byType(PluginToolCard), findsOneWidget);
      for (final label in ['Ready', '75%', '1. Check', 'Berlin', '23', 'Pending review']) {
        expect(find.textContaining(label, findRichText: true), findsOneWidget, reason: label);
      }
    });

    for (final placement in [ToolCardPlacement.inline, ToolCardPlacement.cardOnly]) {
      testWidgets('static snapshot text can be selected and copied in ${placement.name}', (tester) async {
        final copied = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
          return null;
        });
        final item = replayed(ok, name: 'ui_render', args: card);
        await pumpRows(tester, [item], card: placement);
        final word = find.text('Sunny');
        await tester.longPressAt(tester.getTopLeft(word) + const Offset(10, 10));
        await pumpFrames(tester, 18);
        await tester.tap(find.widgetWithText(TextSelectionToolbarTextButton, '复制'));
        await pumpFrames(tester, 12);
        expect(copied, ['Sunny']);
        if (placement == ToolCardPlacement.inline) {
          await tester.tap(find.text('详情'));
          await pumpFrames(tester, 12);
          expect(find.byType(ToolDetail), findsOneWidget);
        }
      });
    }

    testWidgets('static snapshot measurements and numeric identifiers retain their saved precision', (tester) async {
      final item = replayed(
        ok,
        name: 'ui_render',
        args: {
          'root': 'page',
          'components': [
            {
              'id': 'page',
              'type': 'Card',
              'children': ['amount', 'table'],
            },
            {
              'id': 'amount',
              'type': 'Stat',
              'props': {'label': 'Measurement', 'value': 0.00125},
            },
            {
              'id': 'table',
              'type': 'Table',
              'props': {
                'columns': ['Record', 'Delta'],
                'rows': [
                  [9007199254740993, -0.0007],
                ],
              },
            },
          ],
        },
      );
      await pumpRows(tester, [item]);
      for (final literal in ['0.00125', '9007199254740993', '-0.0007']) {
        expect(find.textContaining(literal, findRichText: true), findsOneWidget, reason: literal);
      }
    });

    test('static snapshot cannot replace the result with a partial table or placeholder', () {
      for (final components in [
        [
          {
            'id': 'box',
            'type': 'Table',
            'props': {
              'columns': ['Task'],
              'rows': [
                ['Backup', 'Failed'],
              ],
            },
          },
        ],
        [
          for (var i = 0; i < 7; i++)
            {
              'id': i == 0 ? 'box' : 'level$i',
              'type': 'Stack',
              'children': ['level${i + 1}'],
            },
          {
            'id': 'level7',
            'type': 'Text',
            'props': {'text': 'Failed'},
          },
        ],
      ]) {
        final item = tool('i', 'ui_render', {...card, 'components': components}, meta: ok);
        expect(hasToolCard(item), isFalse);
      }
    });

    test('invalid references, active content, and oversized trees preserve the ordinary tool row', () {
      for (final components in [
        [
          {
            'id': 'box',
            'type': 'Stack',
            'children': ['box'],
          },
        ],
        [
          {
            'id': 'box',
            'type': 'Stack',
            'children': ['missing'],
          },
        ],
        [
          {
            'id': 'box',
            'type': 'Text',
            'props': {'text': 'a'},
          },
          {
            'id': 'box',
            'type': 'Text',
            'props': {'text': 'b'},
          },
        ],
        [
          {
            'id': 'box',
            'type': 'Text',
            'props': {'text': 'x' * 9000},
          },
        ],
        [
          {
            'id': 'box',
            'type': 'Button',
            'props': {'label': 'Send'},
          },
        ],
        [
          {
            'id': 'box',
            'type': 'Progress',
            'props': {
              'value': {r'$computed': 'expr'},
            },
          },
        ],
        [
          {
            'id': 'box',
            'type': 'Text',
            'props': {'text': 'OK'},
            'children': ['missing'],
          },
        ],
      ]) {
        final item = tool('i', 'ui_render', {...card, 'components': components}, meta: ok);
        expect(toolCardParse(item), isNull);
      }
    });
  });

  group('ToolView', () {
    test('reads meta["dsh-go/view"] on a successful call only', () {
      expect(ToolView.of(weather('a')).pluginView, isNull);
      expect(ToolView.of(weather('a', meta: {'diffs': []})).pluginView, isNull);
      final ok = ToolView.of(weather('a', meta: {'dsh-go/view': weatherCard}));
      expect(ok.pluginView, isA<DshUiParsed>());
      expect(ok.pluginTitle, '东京 · 未来 3 天');
      final failed = ToolView.of(weather('a', meta: {'dsh-go/view': weatherCard}, status: ToolStatus.failed));
      expect(failed.pluginView, isNull);
      expect(ToolView.of(weather('a', meta: {'dsh-go/view': 'garbage'})).pluginView, isA<DshUiInvalid>());
    });

    test('8 KiB: a bigger card is not drawn', () {
      final big = {
        'type': 'stack',
        'title': '大',
        'children': [
          {'type': 'text', 'text': '字' * 3000},
        ],
      };
      expect(ToolView.of(weather('a', meta: {'dsh-go/view': big})).pluginView, isA<DshUiInvalid>());
    });

    test('the session log carries the view through a reload', () {
      final item = replayed({'dsh-go/view': weatherCard});
      expect((item.meta as Map)['dsh-go/view'], weatherCard);
      expect(ToolView.of(item).pluginTitle, '东京 · 未来 3 天');
      expect(replayed(null).meta, isNull);
    });
  });

  group('ToolRow', () {
    testWidgets('no view: nothing changes', (tester) async {
      await pumpRows(tester, [weather('plain')]);
      expect(inRow('plain', find.text('东京')), findsOneWidget);
      await expand(tester, 'plain');
      expect(find.byType(PluginToolCard), findsNothing);
      expect(inRow('plain', find.byType(ToolDetail)), findsOneWidget);
    });

    testWidgets('a view: the card open by default, its title in the row when closed', (tester) async {
      await pumpRows(tester, [
        weather('card', meta: {'dsh-go/view': weatherCard}),
      ]);
      expect(inRow('card', find.byType(PluginToolCard)), findsOneWidget);
      expect(inRow('card', find.text('最高')), findsOneWidget);
      expect(inRow('card', find.text('21°')), findsOneWidget);
      // The title is on the card; the row says what was asked.
      expect(inRow('card', find.text('东京 · 未来 3 天')), findsOneWidget);
      expect(inRow('card', find.text('东京')), findsOneWidget);
      // Parameters and result wait under 「详情」.
      expect(inRow('card', find.byType(ToolDetail)), findsNothing);
      await tester.tap(inRow('card', find.text('详情')));
      await pumpFrames(tester, 12);
      expect(inRow('card', find.byType(ToolDetail)), findsOneWidget);
      // Closing the row folds the whole thing; the row takes the title.
      await expand(tester, 'card');
      expect(inRow('card', find.text('最高')), findsNothing);
      expect(inRow('card', find.text('东京 · 未来 3 天')), findsOneWidget);
      expect(inRow('card', find.text('东京')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the card opens when the result arrives, unless closed by hand', (tester) async {
      final running = weather('late', status: ToolStatus.running);
      final done = weather('late', meta: {'dsh-go/view': weatherCard});
      await pumpRows(tester, [running]);
      expect(inRow('late', find.text('最高')), findsNothing);
      await pumpRows(tester, [done]);
      await pumpFrames(tester, 12);
      expect(inRow('late', find.text('最高')), findsOneWidget);
      // Closed by hand: it stays closed while the row updates.
      await expand(tester, 'late');
      await pumpRows(tester, [
        weather('late', meta: {'dsh-go/view': weatherCard, 'n': 2}),
      ]);
      await pumpFrames(tester, 12);
      expect(inRow('late', find.text('最高')), findsNothing);
    });

    testWidgets('inside a folded turn: a plain row, the card is elsewhere', (tester) async {
      await pumpRows(tester, [
        weather('in', meta: {'dsh-go/view': weatherCard}),
      ], card: ToolCardPlacement.rowOnly);
      expect(inRow('in', find.text('东京 · 未来 3 天')), findsOneWidget);
      expect(inRow('in', find.text('最高')), findsNothing);
      await expand(tester, 'in');
      expect(inRow('in', find.byType(PluginToolCard)), findsNothing);
      expect(inRow('in', find.byType(ToolDetail)), findsOneWidget);
    });

    testWidgets('outside a folded turn: the card alone', (tester) async {
      await pumpRows(tester, [
        weather('out', meta: {'dsh-go/view': weatherCard}),
      ], card: ToolCardPlacement.cardOnly);
      expect(inRow('out', find.text('最高')), findsOneWidget);
      expect(inRow('out', find.text('东京 · 未来 3 天')), findsOneWidget);
      // No tool line, no 「详情」.
      expect(inRow('out', find.byType(StreamRowFrame)), findsNothing);
      expect(inRow('out', find.text('详情')), findsNothing);
      final row = tester.getRect(find.byKey(const ValueKey('out')));
      final card = tester.getRect(inRow('out', find.byType(PluginToolCard)));
      expect(card.top - row.top, 4);
      expect(row.bottom - card.bottom, 4);
    });

    testWidgets('no title: the usual summary stays', (tester) async {
      await pumpRows(tester, [
        weather(
          'untitled',
          meta: {
            'dsh-go/view': {'type': 'metric', 'label': '最高', 'value': '21°'},
          },
        ),
      ]);
      expect(inRow('untitled', find.text('东京')), findsOneWidget);
    });

    testWidgets('a broken view: one line, then the usual detail', (tester) async {
      await pumpRows(tester, [
        weather(
          'broken',
          meta: {
            'dsh-go/view': {'type': 'gauge'},
          },
        ),
      ]);
      expect(inRow('broken', find.text('东京')), findsOneWidget);
      await expand(tester, 'broken');
      expect(inRow('broken', find.text('插件界面有误')), findsOneWidget);
      expect(inRow('broken', find.byType(ToolDetail)), findsOneWidget);
    });

    testWidgets('bad data in one row leaves the others alone', (tester) async {
      final cyclic = <String, Object?>{'type': 'stack'};
      cyclic['children'] = [cyclic];
      await pumpRows(tester, [
        weather('a', meta: {'dsh-go/view': weatherCard}),
        weather('b', meta: {'dsh-go/view': cyclic}),
        weather('c', meta: {'dsh-go/view': double.nan}),
        weather(
          'd',
          meta: {
            'dsh-go/view': {'type': 'image', 'src': 'https://tracker.example/p.png'},
          },
        ),
        weather(
          'e',
          meta: {
            'dsh-go/view': {
              'type': 'stack',
              'children': [
                weatherCard,
                {'type': 'x'},
              ],
            },
          },
        ),
        weather('f'),
      ]);
      // a, d and e draw a card: open already. b, c and f open by hand.
      for (final id in ['b', 'c', 'f']) {
        await expand(tester, id);
      }
      expect(tester.takeException(), isNull);
      expect(inRow('a', find.text('21°')), findsOneWidget);
      expect(inRow('b', find.text('插件界面有误')), findsOneWidget);
      expect(inRow('c', find.text('插件界面有误')), findsOneWidget);
      expect(inRow('d', find.text('图片无法显示')), findsOneWidget);
      expect(inRow('e', find.text('这部分无法显示')), findsOneWidget);
      expect(inRow('f', find.byType(ToolDetail)), findsOneWidget);
    });

    testWidgets('tool cards are read-only in phase 0', (tester) async {
      await pumpRows(tester, [
        weather(
          'ro',
          meta: {
            'dsh-go/view': {
              'type': 'stack',
              'title': '只读',
              'children': [actionsView, choiceView, listView],
            },
          },
        ),
      ]);
      expect(inRow('ro', find.text('续费')), findsNothing);
      expect(inRow('ro', find.text('重置')), findsNothing);
      expect(inRow('ro', find.text('近 7 天')), findsOneWidget);
      final card = find.descendant(
        of: find.descendant(of: find.byType(PluginToolCard), matching: find.byType(GlassSurface)),
        matching: find.byType(InkWell),
      );
      expect(card.evaluate().where((e) => (e.widget as InkWell).onTap != null), isEmpty);
    });

    testWidgets('static snapshot selection leaves links inert and code copy usable', (tester) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
        return null;
      });
      final item = weather('a', meta: {
        'dsh-go/view': {
          'v': 2,
          'type': 'stack',
          'children': [
            {'type': 'text', 'text': '[Status](https://example.test)'},
            {'type': 'codeBlock', 'language': 'text', 'code': 'Saved output'},
          ],
        },
      });
      await pumpRows(tester, [item]);
      await tester.tap(find.text('Status'));
      expect(copied, isEmpty);
      await tester.tap(find.byKey(const ValueKey('plugin-code-copy:view.children[1]')));
      await pumpFrames(tester, 12);
      expect(copied, ['Saved output']);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('a session log written by DSH 0.2.1-rc.2', (tester) async {
      // fixtures/live_tool_card.jsonl: a real `dsh headless` run (fake model,
      // a plugin tool with presentationMeta), system prompts and paths
      // removed. The tool result's data.meta is presentationMeta's value.
      final transcript = ChatTranscript();
      for (final line in File('test/plugins/view/fixtures/live_tool_card.jsonl').readAsLinesSync()) {
        if (line.trim().isEmpty) continue;
        transcript.apply(SessionLogEvent.fromJson(jsonDecode(line)));
      }
      final item = transcript.items.whereType<ToolChatItem>().single;
      expect(item.name, 'weather_card');
      expect((item.meta as Map)['other'], 'kept');
      await pumpRows(tester, [item]);
      expect(inRow(item.callId, find.text('东京 · 今天')), findsOneWidget);
      expect(inRow(item.callId, find.text('14°')), findsOneWidget);
      expect(inRow(item.callId, find.text('降水概率')), findsOneWidget);
    });

    testWidgets('history: the card is back after reloading the session', (tester) async {
      await pumpRows(tester, [
        replayed({'dsh-go/view': weatherCard, 'other': 1}),
      ]);
      expect(inRow('call-1', find.text('东京 · 未来 3 天')), findsOneWidget);
      expect(inRow('call-1', find.text('21°')), findsOneWidget);
    });
  });
}

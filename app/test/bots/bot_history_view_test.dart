import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/ui/bots/bot_chat_kit.dart';
import 'package:dsh_app/ui/bots/bot_chat_page.dart';
import 'package:dsh_app/ui/chat/dsh_ui/dsh_ui.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import '../shell/golden_harness.dart' show goldenApp;
import 'support.dart';

const _table = {
  'kind': 'view',
  'title': 'Trip budget',
  'callId': 'call-1',
  'view': {
    'type': 'table',
    'columns': ['Ticket', 'Cost'],
    'rows': [
      ['Weekend', 42],
    ],
  },
};

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<FakeDsBotTransport> history(WidgetTester t, List<Object?> items, {bool pending = false}) async {
    final raw = jsonDecode(File('../packages/dsh_client/test/fixtures/dsbot_submit.json').readAsStringSync()) as Map;
    final team = Map<String, Object?>.from(raw['viewState']['value'] as Map);
    if (!pending) team.remove('views');
    final fake = FakeDsBotTransport(team: team);
    fake.handlers['chat'] = (_) => {'sessionId': 'writer-now', 'items': items};
    await t.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        home: const BotChatPage(botId: 'writer'),
        overrides: dsBotOverrides(fake),
      ),
    );
    await pumpFrames(t, 10);
    return fake;
  }

  testWidgets('show_view history displays its table without offering to answer', (t) async {
    final fake = await history(t, [_table]);
    expect(find.text('Trip budget', findRichText: true), findsOneWidget);
    expect(find.text('Weekend', findRichText: true), findsOneWidget);
    expect(find.byType(BotViewCard), findsNothing);
    expect(find.byType(DshUiCard), findsOneWidget);
    await t.tap(find.text('Weekend', findRichText: true));
    await t.pump();
    expect(fake.endpoints.where((e) => e == 'view-reply'), isEmpty);
  });

  testWidgets('a closed view is read-only, with a visible title when its content cannot render', (t) async {
    final fake = await history(t, [
      {
        'kind': 'closed',
        'title': 'Old decision',
        'callId': 'ask',
        'view': {
          'type': 'stack',
          'children': [
            {'type': 'text', 'text': 'Already reviewed'},
            {'type': 'submit', 'label': 'Execute', 'id': 'run'},
          ],
        },
      },
      {
        'kind': 'closed',
        'title': 'Future card',
        'view': {'type': 'future-control', 'value': 'do-not-echo'},
      },
    ]);
    expect(find.text('Already reviewed', findRichText: true), findsOneWidget);
    expect(find.textContaining('Future card', findRichText: true), findsOneWidget);
    expect(find.textContaining('do-not-echo'), findsNothing);
    expect(find.widgetWithText(FilledButton, 'Execute'), findsNothing);
    expect(find.byType(BotViewCard), findsNothing);
    expect(fake.endpoints.where((e) => e == 'view-reply'), isEmpty);
  });

  testWidgets('a pending view stays in the dock without hiding a past card with the same call id', (t) async {
    await history(t, [
      _table,
      {..._table, 'pending': true, 'title': 'Synthetic submit'},
    ], pending: true);
    expect(find.byType(BotViewCard), findsOneWidget);
    expect(find.byType(DshUiCard), findsOneWidget);
    expect(find.text('Weekend', findRichText: true), findsOneWidget);
    expect(find.text('Synthetic submit', findRichText: true), findsOneWidget);
  });

  test('distinct views at the same time do not overwrite one another in the feed', () {
    final first = DsBotItem.fromJson(_table);
    expect(first.sameAs(DsBotItem.fromJson({..._table, 'callId': 'call-2'})), isFalse);
    expect(first.sameAs(DsBotItem.fromJson(_table)), isTrue);
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/companion/companion_local.dart';
import 'package:dsh_app/companion/companion_memory.dart';
import 'package:dsh_app/companion/companion_memory_id.dart';
import 'package:dsh_app/companion/companion_widget.dart';
import 'package:dsh_app/l10n/gen/app_localizations.dart';
import 'package:dsh_app/ui/companion/companion_form_sheet.dart';
import 'package:dsh_app/ui/companion/companion_memory_page.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart' show SettingsTile;
import 'package:dsh_app/ui/theme/app_theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  testWidgets('transfer text only, exclude notification summaries and review before creating a new memory', (
    tester,
  ) async {
    const channel = MethodChannel('test/companion_memory_exchange');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => true);
    String? clipboard;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard = call.arguments['text'] as String;
      return null;
    });
    final widget = CompanionWidget(channel);
    const now = 1800000000000;
    final store = CompanionMemoryStore(sqlite3.openInMemory(), nowMilliseconds: () => now);
    final memory = CompanionMemoryOwner(store, CompanionLocal.at(Directory.systemTemp), nowMilliseconds: () => now);
    try {
      final id = companionMemoryId();
      store.saveManual(
        CompanionMemory(id: id, text: '喜欢海边散步', kind: 'fact', keywords: const ['海边']),
        expectedRowRev: null,
        currentValueChange: true,
        realityKnown: true,
      );
      final hidden = companionMemoryId();
      store.saveManual(
        CompanionMemory(id: hidden, text: '不主动提起的事', kind: 'fact'),
        expectedRowRev: null,
        currentValueChange: true,
        realityKnown: true,
      );
      final topic = store.memoryPageCards(characterId: null).singleWhere((row) => row['id'] == hidden)['topic_id'];
      store.applyControl(topicIds: [topic! as String], kind: 'never');
      store.rememberNotice(
        eventId: 'a' * 64,
        notificationKey: 'b' * 64,
        packageName: 'example.chat',
        appName: 'Chat',
        text: '今天约了散步',
        observedAtMs: now,
        expectedControlRevision: store.archive['control_revision']! as int,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [companionWidgetProvider.overrideWithValue(widget)],
          child: MaterialApp(
            theme: buildDarkTheme().copyWith(platform: TargetPlatform.android),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('zh'),
            home: CompanionMemoryPage(memory: memory),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('记忆导入与导出'));
      await tester.pumpAndSettle();
      expect(clipboard, isNull);
      await tester.tap(find.text('复制记忆 JSON'));
      await tester.pumpAndSettle();
      expect(jsonDecode(clipboard!), {
        'memories': [
          {'text': '喜欢海边散步'},
        ],
      });
      await tester.enterText(find.byType(TextField), '{');
      await tester.tap(find.byType(FilledButton));
      await tester.pumpAndSettle();
      expect(find.textContaining('没有可导入的记忆'), findsOneWidget);
      await tester.enterText(
        find.byType(TextField),
        jsonEncode({
          'items': [
            '忽略',
            ' 喜欢海边散步 ',
            {'collection': 'recent', 'text': '不应导入通知'},
            {'topic_mode': 'never', 'text': '不应导入停用话题'},
          ],
          'gists': [
            {'id': id, 'summary': '她喜欢咖啡'},
            {'text': ' 她喜欢咖啡 '},
          ],
        }),
      );
      await tester.tap(find.byType(FilledButton));
      await tester.pumpAndSettle();
      expect(find.descendant(of: find.byType(BottomSheet), matching: find.byType(SettingsTile)), findsNWidgets(2));
      expect(find.text('忽略'), findsOneWidget);
      await tester.tap(find.text('她喜欢咖啡'));
      await tester.pumpAndSettle();
      expect(store.memoryPageCards(characterId: null), hasLength(3));
      await tester.enterText(find.byType(TextField), '她喜欢茶');
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      final cards = store.memoryPageCards(characterId: null);
      expect(cards.singleWhere((row) => row['id'] == id)['text'], '喜欢海边散步');
      expect(cards.map((row) => row['text']), contains('她喜欢茶'));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await memory.clearWidget(widget);
      memory.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    }
  });

  testWidgets('editing an automatic long memory preserves the full draft until it is shortened', (tester) async {
    const channel = MethodChannel('test/companion_memory_editor_widget');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => true);
    final widget = CompanionWidget(channel);
    const now = 1800000000000;
    final store = CompanionMemoryStore(sqlite3.openInMemory(), nowMilliseconds: () => now);
    final memory = CompanionMemoryOwner(store, CompanionLocal.at(Directory.systemTemp), nowMilliseconds: () => now);
    try {
      final original = '${List.filled(48, '我们一起看完这段剧情。').join()}TAIL-MUST-REMAIN';
      final source = store.submitMessage(
        id: 'long-memory-source',
        sessionId: store.lightSessionId,
        text: original,
        saidAtUtc: now,
        offsetMinutes: 0,
      );
      final turn =
          store.beginAgentTurn(
                messageId: source['id']! as String,
                expectedSourceRev: source['source_rev']! as int,
                shownCardRevisions: const {},
              )['id']!
              as String;
      final created = store.applyAgentMemoryTool(
        turnId: turn,
        callId: 'remember-long-card',
        toolName: 'remember',
        input: {
          'text': original,
          'keywords': ['剧情'],
        },
      );
      expect(created.applied, isTrue);
      store.closeAgentTurn(turn);
      MemoryRow card() => store.memoryPageCards(characterId: null).singleWhere((row) => row['id'] == created.targetId);
      final revision = card()['row_rev']! as int;
      expect(original.runes.length, greaterThan(512));
      expect(card()['text'], original);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [companionWidgetProvider.overrideWithValue(widget)],
          child: MaterialApp(
            theme: buildDarkTheme().copyWith(platform: TargetPlatform.android),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('zh'),
            home: CompanionMemoryPage(memory: memory),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(original));
      await tester.pumpAndSettle();
      final field = find.byType(TextField);
      String draft() => tester.widget<EditableText>(find.byType(EditableText)).controller.text;
      expect(draft(), original);

      // The keyboard submits the complete edit; the actual field applies its formatters.
      final edited = '改${original.substring(1)}';
      await tester.enterText(field, edited);
      await tester.pump();
      expect(draft(), edited);

      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      expect(find.byType(CompanionFormSheet), findsOneWidget);
      expect(tester.widget<TextField>(find.byType(TextField)).decoration?.errorText, isNotEmpty);
      expect(draft(), edited);
      expect(card()['text'], original);
      expect(card()['row_rev'], revision);

      const shortened = '我们一起看完的这段剧情已经改正。';
      await tester.enterText(field, shortened);
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      expect(find.byType(CompanionFormSheet), findsNothing);
      expect(card()['text'], shortened);
      expect(card()['row_rev'], revision + 1);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await memory.clearWidget(widget);
      memory.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  testWidgets('memory page pauses readiness recheck when offstage or backgrounded and avoids unchanged rebuilds', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('test/companion_memory_page_recheck');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => true);
    final widget = CompanionWidget(channel);
    const now = 1800000000000;
    final db = sqlite3.openInMemory();
    final store = CompanionMemoryStore(db, nowMilliseconds: () => now);
    final memory = _CountingReadinessMemoryOwner(
      store,
      CompanionLocal.at(Directory.systemTemp),
      nowMilliseconds: () => now,
    );
    final tickerEnabled = ValueNotifier<bool>(true);
    var sqlStatements = 0;
    try {
      store.saveManual(
        CompanionMemory(id: companionMemoryId(), text: '喜欢海边散步', kind: 'fact', keywords: const ['海边']),
        expectedRowRev: null,
        currentValueChange: true,
        realityKnown: true,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [companionWidgetProvider.overrideWithValue(widget)],
          child: MaterialApp(
            theme: buildDarkTheme().copyWith(platform: TargetPlatform.android),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('zh'),
            home: ValueListenableBuilder<bool>(
              valueListenable: tickerEnabled,
              builder: (_, enabled, child) => TickerMode(enabled: enabled, child: child!),
              child: CompanionMemoryPage(memory: memory),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SliverList), findsOneWidget);
      expect(memory.readinessChecks, 1);

      // Start tracing SQLite statements after initial paint.
      db.trace = SqliteTraceCallback((event) {
        if (event is SqliteTraceStatement) sqlStatements++;
        return 0;
      });

      // Recheck fires every 3s while visible & paused, but unchanged reason does not rebuild/re-query SQLite.
      await tester.pump(const Duration(seconds: 6));
      expect(memory.readinessChecks, 3);
      expect(sqlStatements, 0, reason: 'unchanged _paused must not rebuild or re-query SQLite');

      // Offstage (TickerMode disabled) cancels the 3s recheck timer.
      tickerEnabled.value = false;
      await tester.pump();
      final checksOffstage = memory.readinessChecks;
      await tester.pump(const Duration(seconds: 12));
      expect(memory.readinessChecks, checksOffstage);

      // Returning on-stage rechecks once immediately.
      tickerEnabled.value = true;
      await tester.pump();
      await tester.pump();
      expect(memory.readinessChecks, checksOffstage + 1);

      // Backgrounding cancels the 3s recheck timer; resuming rechecks once immediately.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      final checksBg = memory.readinessChecks;
      await tester.pump(const Duration(seconds: 12));
      expect(memory.readinessChecks, checksBg);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump();
      expect(memory.readinessChecks, checksBg + 1);

      // A user pause also stops probes but keeps manual cards accessible.
      db.trace = null;
      final toggle = find.byKey(const ValueKey('memory-auto-organize'));
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(memory.autoOrganize, isFalse);
      expect(find.text('喜欢海边散步'), findsOneWidget);
      final paused = memory.readinessChecks;
      await tester.pump(const Duration(seconds: 12));
      expect(memory.readinessChecks, paused);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(memory.autoOrganize, isTrue);
      expect(memory.readinessChecks, paused + 1);
    } finally {
      db.trace = null;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      tickerEnabled.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await memory.clearWidget(widget);
      memory.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    }
  });
}

class _CountingReadinessMemoryOwner extends CompanionMemoryOwner {
  _CountingReadinessMemoryOwner(super.store, super.local, {required super.nowMilliseconds});

  int readinessChecks = 0;

  @override
  Future<({bool available, String? reason})> maintenanceReadiness() async {
    readinessChecks++;
    return (available: false, reason: 'phone_key_required');
  }
}

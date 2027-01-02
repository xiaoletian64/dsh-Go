import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/chat/chat_header.dart';
import 'package:dsh_app/ui/chat/chat_list.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_app/ui/chat/empty_state.dart';
import 'package:dsh_app/ui/chat/widgets/approval_card.dart';
import 'package:dsh_app/ui/chat/widgets/tool_row.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';
import 'support/sample_chat.dart';

Future<void> pumpScreen(WidgetTester tester, ChatHarness harness) async {
  usePhoneView(tester);
  mockClipboard(tester);
  await tester.pumpWidget(testApp(const ChatScreen(), overrides: harness.overrides));
  await pumpFrames(tester);
}

double scaleIn(WidgetTester tester, Finder finder) => MediaQuery.textScalerOf(tester.element(finder)).scale(10) / 10;

class _NonlinearScaler extends TextScaler {
  const _NonlinearScaler();
  @override
  double scale(double size) => size * (size < 18 ? 2 : 1.3);
  @override
  double get textScaleFactor => 2;
}

void main() {
  setUpAll(() => chatClock = () => DateTime(2026, 10, 23, 9));

  const scales = [8 / 16, 0.9, 1.0, 1.15, 1.3, 17.25 / 16];
  for (final factor in scales) {
    testWidgets('nonlinear system scale stays nonlinear at $factor', (tester) async {
      usePhoneView(tester);
      mockClipboard(tester);
      final harness = ChatHarness(
        session: 's1',
        settings: AppSettings(loaded: true, apiKey: testKey, chatTextScale: factor),
      );
      await tester.pumpWidget(
        testApp(
          Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: const _NonlinearScaler()),
              child: const ChatScreen(),
            ),
          ),
          overrides: harness.overrides,
        ),
      );
      await pumpFrames(tester);
      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ChatList)));
      expect(scaler.scale(10), closeTo(20 * factor, 1e-9));
      expect(scaler.scale(20), closeTo(26 * factor, 1e-9));
      expect(MediaQuery.textScalerOf(tester.element(find.byType(ChatHeader))), isA<_NonlinearScaler>());
      expect(MediaQuery.textScalerOf(tester.element(find.byType(Composer))), isA<_NonlinearScaler>());
    });
  }

  for (final (fold, expand) in [(false, false), (true, true)]) {
    testWidgets('native chat keeps detail defaults with fold=$fold expand=$expand', (tester) async {
      await pumpScreen(
        tester,
        ChatHarness(
          session: 's1',
          states: {
            's1': ChatState(
              loading: false,
              items: [
                tool('tool', 'bash', {'command': 'echo example'}, result: 'detail'),
                assistant(2, 'response', reasoning: 'reasoning one\nreasoning two'),
              ],
            ),
          },
          settings: AppSettings(loaded: true, apiKey: testKey, foldCompletedTurns: fold, expandProcessDetails: expand),
        ),
      );
      expect(find.text('reasoning one'), findsOneWidget);
      expect(find.text('reasoning one\nreasoning two'), findsNothing);
      expect(find.byType(ToolDetail), findsNothing);
    });
  }

  testWidgets('native chat expands text tools and reasoning only when explicitly selected', (tester) async {
    final state = ChatState(
      loading: false,
      items: [
        tool('tool', 'bash', {'command': 'echo example'}, result: 'detail'),
        assistant(2, 'response', reasoning: 'reasoning one\nreasoning two'),
      ],
    );
    final harness = ChatHarness(
      session: 's1',
      states: {'s1': state},
      settings: const AppSettings(loaded: true, apiKey: testKey, foldCompletedTurns: false, expandProcessDetails: true),
    );
    await pumpScreen(tester, harness);
    expect(find.text('reasoning one\nreasoning two'), findsOneWidget);
    expect(find.byType(ToolDetail), findsOneWidget);
    await tester.tap(find.text('echo example').first);
    await pumpFrames(tester, 10);
    expect(find.byType(ToolDetail), findsNothing);
    expect(find.text('reasoning one\nreasoning two'), findsOneWidget);
  });

  testWidgets('auto-expanded tools only build nearby rows and leave pending approvals alone', (tester) async {
    final state = ChatState(
      loading: false,
      running: true,
      approvals: [approval],
      items: [
        for (var i = 0; i < 100; i++) tool('tool$i', 'bash', {'command': 'echo $i'}, result: 'detail $i'),
        conversationState().items.last,
      ],
    );
    await pumpScreen(
      tester,
      ChatHarness(
        session: 's1',
        states: {'s1': state},
        settings: const AppSettings(
          loaded: true,
          apiKey: testKey,
          foldCompletedTurns: false,
          expandProcessDetails: true,
        ),
      ),
    );
    final mounted = find.byType(ToolDetail, skipOffstage: false).evaluate().length;
    expect(mounted, inInclusiveRange(1, 20));
    final pending = find.byWidgetPredicate((widget) => widget is ToolRow && widget.item.pendingApproval != null);
    expect(pending, findsOneWidget);
    expect(find.descendant(of: pending, matching: find.byType(ApprovalCard)), findsOneWidget);
    expect(find.descendant(of: pending, matching: find.byType(ToolDetail)), findsNothing);
  });

  test('copyWith keeps the size (changing it, or anything else)', () {
    const base = AppSettings();
    expect(base.copyWith(chatTextScale: 1.3).chatTextScale, 1.3);
    final big = base.copyWith(chatTextScale: 1.15);
    expect(big.copyWith(themeMode: ThemeMode.dark).chatTextScale, 1.15);
    expect(big.copyWith(foldCompletedTurns: false).chatTextScale, 1.15);
    expect(big.copyWith(chatTextScale: 0.9).foldCompletedTurns, isTrue);
  });

  for (final scale in scales) {
    testWidgets('对话字号 $scale scales the chat only', (tester) async {
      await pumpScreen(
        tester,
        ChatHarness(
          session: 's1',
          states: {'s1': const ChatState(loading: false)},
          settings: AppSettings(loaded: true, apiKey: testKey, chatTextScale: scale),
        ),
      );
      expect(scaleIn(tester, find.byType(ChatList)), closeTo(scale, 1e-9));
      expect(scaleIn(tester, find.byType(ChatHeader)), 1.0);
      expect(scaleIn(tester, find.byType(Composer)), 1.0);
    });
  }
}

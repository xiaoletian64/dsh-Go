// 「跳到这一轮」 and a message's time on a tap, on the real chat screen: a turn
// picked in 对话详情's trajectory lands with its prompt just under the header,
// whether it is on screen (a glide), far up the list (a fade across) or not
// loaded yet (older pages first); the page over the chat steps back for it.
// A tap on a message opens one quiet line with its time, one message at a
// time.

import 'dart:async';

import 'package:dsh_app/state/chat_reveal.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/widgets/message_stamp.dart';
import 'package:dsh_app/ui/chat/widgets/tool_row.dart';
import 'package:dsh_app/ui/features/feature_format.dart' show formatWhen;
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';

final _today = DateTime.now().copyWith(hour: 9, minute: 5, second: 0, millisecond: 0, microsecond: 0);

UserChatItem _prompt(int turn) =>
    UserChatItem(seq: turn * 2 + 1, time: _today, text: 'Prompt $turn', images: const [], files: const []);

AssistantChatItem _reply(int turn) => AssistantChatItem(
  id: 'a${turn * 2 + 2}',
  seq: turn * 2 + 2,
  time: _today.add(const Duration(minutes: 1)),
  text: 'Answer $turn\n\n${'A long paragraph that takes a few lines to read. ' * 6}',
  reasoning: '',
  model: 'deepseek-v4-pro',
);

List<ChatItem> _turns(int from, int to) => [
  for (var turn = from; turn < to; turn++) ...[_prompt(turn), _reply(turn)],
];

ProviderContainer _container(WidgetTester tester) => ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));

Future<ProviderContainer> _pump(
  WidgetTester tester,
  ChatState state, {
  List<Override> overrides = const [],
  bool showMessageTimes = false,
}) async {
  usePhoneView(tester);
  mockClipboard(tester);
  final harness = ChatHarness(
    session: 's1',
    states: {'s1': state},
    settings: AppSettings(loaded: true, apiKey: testKey, showMessageTimes: showMessageTimes),
  );
  await tester.pumpWidget(testApp(const ChatScreen(), overrides: [...harness.overrides, ...overrides]));
  await pumpFrames(tester);
  return _container(tester);
}

/// Where [text] starts, from the top of the screen.
double _top(WidgetTester tester, String text) => tester.getTopLeft(find.text(text)).dy;

/// The header's bottom edge: what the list scrolls under.
double _headerBottom(WidgetTester tester) => tester.view.padding.top / tester.view.devicePixelRatio + 56;

/// History before `Prompt 30` is still on the Host until [loadOlder] fetches it.
class _PagedChat extends FakeChatController {
  _PagedChat() : super('p1', ChatState(items: _turns(30, 40), hasMoreHistory: true, loading: false));

  int _oldest = 61;
  List<TurnTrace> olderTurns = const [];
  Completer<void>? hold;

  @override
  Iterable<SessionLogEvent> get events => [UnknownEvent(_oldest, DateTime.utc(2026), 'fixture', const {})];

  @override
  Future<void> loadOlder() async {
    loadOlderCalls++;
    if (hold != null) await hold!.future;
    _oldest = 1;
    emit(ChatState(items: [..._turns(0, 30), ...state.items], turns: olderTurns, loading: false));
  }
}

class _IndexedChat extends FakeChatController {
  _IndexedChat(ChatTranscript transcript)
    : events = transcript.events,
      super('p1', ChatState(items: transcript.items, turns: transcript.turns, loading: false));

  @override
  final Iterable<SessionLogEvent> events;
}

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a background message keeps history scrollable while switching hosts resets it', (tester) async {
    final items = [for (var i = 0; i < 360; i++) _prompt(i)];
    final container = await _pump(tester, ChatState(items: items, loading: false));
    final chat = container.read(chatProvider('s1').notifier) as FakeChatController;
    final list = find.byType(CustomScrollView);
    final latest = find.text('Prompt 359').hitTestable();
    expect(latest, findsOneWidget);
    await tester.drag(list, const Offset(0, 700));
    await pumpFrames(tester, 10);
    expect(latest, findsNothing);
    final position = tester.widget<CustomScrollView>(list).controller!.position;
    final before = position.pixels;
    final injected = UserChatItem(
      seq: 721,
      time: _today,
      text: 'Background reflection',
      sourceKind: 'plugin',
      images: const [],
      files: const [],
    );
    chat.emit(ChatState(loading: false, items: [...items, injected]));
    await pumpFrames(tester, 10);
    expect(position.pixels, closeTo(before, 1));
    await tester.drag(list, const Offset(0, 350));
    await pumpFrames(tester, 10);
    expect(position.pixels, lessThan(before - 250));

    // A notification can select both the host and an identically named
    // session before the next frame.
    container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    container.read(currentSessionProvider.notifier).select('s1');
    chat.emit(ChatState(items: items, loading: false));
    await pumpFrames(tester, 10);
    expect(latest, findsOneWidget);
  });

  group('跳到这一轮', () {
    testWidgets('host snippets identify the exact folded step and space-separated text blocks', (tester) async {
      final transcript = ChatTranscript()..apply(TurnStartedEvent(0, _today, const {}, turn: 1));
      void reply(int step, List<Part> parts) {
        transcript.apply(
          AssistantMessageEvent(
            step,
            _today,
            const {},
            turn: 1,
            step: step,
            message: Message(
              id: 'reply-$step',
              role: MessageRole.assistant,
              parts: parts,
              source: const MessageSource('model', {}),
            ),
          ),
        );
      }

      for (final step in [1, 2]) {
        reply(step, [
          const ReasoningPart('not indexed'),
          const TextPart('Checking'),
          ToolCallPart(id: 'call-$step', name: 'read', arguments: '{"file":"$step"}'),
        ]);
      }
      reply(3, const [TextPart('All'), TextPart('done')]);
      transcript.apply(TurnEndedEvent(4, _today, const {}, turn: 1, reason: const TurnEndReason('completed')));
      final container = await _pump(
        tester,
        const ChatState(loading: false),
        overrides: [chatProvider('p1').overrideWith(() => _IndexedChat(transcript))],
      );
      container.read(currentSessionProvider.notifier).select('p1');
      await pumpFrames(tester);
      expect(find.text('Checking').hitTestable(), findsNothing);

      for (final step in [1, 2, 3]) {
        final snippet = step == 3 ? 'All done' : 'Checking read {"file":"$step"}';
        container.read(chatRevealProvider.notifier).reveal('p1', searchSnippet: snippet, toTurn: true);
        await pumpFrames(tester, 12);
        final answer = find.text(step == 3 ? 'Alldone' : 'Checking').hitTestable();
        expect(answer, findsOneWidget);
        final glow = tester.widget<LandingGlow>(find.ancestor(of: answer, matching: find.byType(LandingGlow)));
        expect(glow.id, 'm1.$step');
        expect(glow.glow.value, glow.id);
      }

      // The same text occurs twice. The local search selected the second
      // message by its committed id, even though this turn is folded.
      container.read(chatRevealProvider.notifier).reveal('p1', messageId: 'a2', toTurn: true);
      await pumpFrames(tester, 12);
      final match = find.text('Checking').hitTestable();
      expect(match, findsOneWidget);
      final target = tester.widget<LandingGlow>(find.ancestor(of: match, matching: find.byType(LandingGlow)));
      expect(target.id, 'm1.2');
      expect(target.glow.value, target.id);
    });

    testWidgets('a tool-only search hit exposes the matching call in a folded run', (tester) async {
      final transcript = ChatTranscript()..apply(TurnStartedEvent(0, _today, const {}, turn: 1));
      for (var step = 1; step <= 5; step++) {
        final call = ToolCallPart(id: 'call-$step', name: 'read', arguments: '{"path":"report-$step.txt"}');
        transcript
          ..apply(
            AssistantMessageEvent(
              step * 2 - 1,
              _today,
              const {},
              turn: 1,
              step: step,
              message: Message(
                id: 'reply-$step',
                role: MessageRole.assistant,
                parts: [if (step.isOdd) const ReasoningPart('private'), call],
                source: const MessageSource('model', {}),
              ),
            ),
          )
          ..apply(
            ToolCallEvent(
              step * 2,
              _today,
              const {},
              turn: 1,
              step: step,
              callId: call.id,
              name: call.name,
              arguments: call.arguments,
            ),
          );
      }
      transcript.apply(TurnEndedEvent(11, _today, const {}, turn: 1, reason: const TurnEndReason('completed')));
      final container = await _pump(
        tester,
        const ChatState(loading: false),
        overrides: [chatProvider('p1').overrideWith(() => _IndexedChat(transcript))],
      );
      container.read(currentSessionProvider.notifier).select('p1');
      await pumpFrames(tester);
      expect(find.byType(ToolRow).hitTestable(), findsNothing);
      for (final step in [2, 3]) {
        container
            .read(chatRevealProvider.notifier)
            .reveal('p1', searchSnippet: 'read {"path":"report-$step.txt"}', toTurn: true);
        await pumpFrames(tester, 12);
        final target = find.byType(ToolRow).hitTestable();
        expect(target, findsOneWidget);
        expect(tester.widget<ToolRow>(target).item.callId, 'call-$step');
        final glow = tester.widget<LandingGlow>(find.ancestor(of: target, matching: find.byType(LandingGlow)));
        expect(glow.glow.value, glow.id);
      }
    });

    testWidgets('a full search hit does not stop at a longer prefix in the current page', (tester) async {
      final chat = _PagedChat();
      final container = await _pump(
        tester,
        ChatState(items: _turns(0, 2), loading: false),
        overrides: [chatProvider('p1').overrideWith(() => chat)],
      );
      container.read(currentSessionProvider.notifier).select('p1');
      await pumpFrames(tester);
      final reveal = container.read(chatRevealProvider.notifier);
      reveal.reveal('p1', searchSnippet: 'Prompt 3', toTurn: true);
      await pumpFrames(tester, 12);
      expect(find.text('Prompt 3').hitTestable(), findsOneWidget);
      expect(chat.loadOlderCalls, 1);
      reveal.reveal('p1', searchSnippet: 'Answer 15 A long paragraph…', toTurn: true);
      await pumpFrames(tester, 12);
      final answer = find.text('Answer 15').hitTestable();
      expect(answer, findsOneWidget);
      final glow = tester.widget<LandingGlow>(find.ancestor(of: answer, matching: find.byType(LandingGlow)));
      expect(glow.glow.value, _reply(15).key);
    });

    testWidgets('a second landing during an older-page request takes over when the page arrives', (tester) async {
      final chat = _PagedChat()..hold = Completer<void>();
      final container = await _pump(
        tester,
        ChatState(items: _turns(0, 2), loading: false),
        overrides: [chatProvider('p1').overrideWith(() => chat)],
      );
      container.read(currentSessionProvider.notifier).select('p1');
      await pumpFrames(tester);
      final reveal = container.read(chatRevealProvider.notifier);
      reveal.reveal('p1', promptSeq: _prompt(2).seq, toTurn: true);
      await pumpFrames(tester);
      expect(chat.loadOlderCalls, 1);
      reveal.reveal('p1', promptSeq: _prompt(12).seq, toTurn: true);
      await tester.pump();
      chat.hold!.complete();
      await pumpFrames(tester, 12);
      expect(find.text('Prompt 12').hitTestable(), findsOneWidget);
      expect(chat.loadOlderCalls, 1);
    });

    testWidgets('previous prompt steps through long replies and back to the newest line', (tester) async {
      final items = [
        for (var i = 0; i < 4; i++) ...[
          _prompt(i),
          AssistantChatItem(
            id: 'a$i',
            seq: i * 2 + 2,
            time: _today,
            text: '${'A long reply that keeps the prompt off screen. ' * 80}end $i',
            reasoning: '',
          ),
        ],
      ];
      await _pump(tester, ChatState(items: items, loading: false));
      final up = find.bySemanticsLabel('跳到上一条提问');
      final down = find.bySemanticsLabel('回到底部');
      for (var i = 3; i >= 0; i--) {
        await tester.tap(up);
        await pumpFrames(tester, 12);
        expect(find.text('Prompt $i').hitTestable(), findsOneWidget);
        expect(_top(tester, 'Prompt $i'), inInclusiveRange(_headerBottom(tester), _headerBottom(tester) + 60));
      }
      expect(up, findsNothing);
      await tester.tap(down);
      await pumpFrames(tester, 12);
      final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!.position;
      expect(scroll.extentAfter, closeTo(0, 1));
      expect(up, findsOneWidget);
    });

    testWidgets('rapid previous taps use the target, and jumping to the bottom cancels a far landing', (tester) async {
      final items = <ChatItem>[
        ..._turns(0, 9),
        _prompt(9),
        AssistantChatItem(
          id: 'a9',
          seq: 20,
          time: _today,
          text: 'A reply longer than the viewport. ' * 200,
          reasoning: '',
        ),
      ];
      await _pump(tester, ChatState(items: items, loading: false));
      final up = find.bySemanticsLabel('跳到上一条提问');
      await tester.tap(up);
      await tester.pump(const Duration(milliseconds: 28));
      await tester.tap(up);
      await pumpFrames(tester, 12);
      expect(_top(tester, 'Prompt 8'), inInclusiveRange(_headerBottom(tester), _headerBottom(tester) + 60));
      await tester.tap(up);
      await tester.pump(const Duration(milliseconds: 28));
      await tester.tap(find.bySemanticsLabel('回到底部'));
      await pumpFrames(tester, 14);
      final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!.position;
      expect(scroll.extentAfter, closeTo(0, 1));
      expect(up, findsOneWidget);
    });

    testWidgets('no shortcut over a short reply while pinned even with older history', (tester) async {
      await _pump(tester, ChatState(items: _turns(0, 30), loading: false));
      expect(find.text('Prompt 29').hitTestable(), findsOneWidget);
      expect(find.bySemanticsLabel('跳到上一条提问'), findsNothing);
    });

    testWidgets('a short conversation has no previous prompt shortcut', (tester) async {
      await _pump(tester, ChatState(items: _turns(0, 1), loading: false));
      expect(find.bySemanticsLabel('跳到上一条提问'), findsNothing);
    });

    testWidgets('a turn far up the list lands under the header', (tester) async {
      final container = await _pump(tester, ChatState(items: _turns(0, 30), loading: false));
      expect(find.text('Prompt 29').hitTestable(), findsOneWidget, reason: 'opens at the newest line');

      container.read(chatRevealProvider.notifier).reveal('s1', promptSeq: _prompt(3).seq, toTurn: true);
      await pumpFrames(tester, 10);

      expect(find.text('Prompt 3').hitTestable(), findsOneWidget);
      expect(_top(tester, 'Prompt 3'), inInclusiveRange(_headerBottom(tester), _headerBottom(tester) + 60));
      expect(find.text('Answer 3').hitTestable(), findsOneWidget, reason: 'its turn reads down from there');
      expect(find.text('Prompt 29').hitTestable(), findsNothing);
      final fades = find.ancestor(of: find.text('Prompt 3'), matching: find.byType(FadeTransition));
      for (final fade in tester.widgetList<FadeTransition>(fades)) {
        expect(fade.opacity.value, 1, reason: 'faded back in');
      }
      expect(container.read(chatRevealProvider), isNull, reason: 'taken');
    });

    testWidgets('a turn on screen: the list glides it up', (tester) async {
      await _pump(tester, ChatState(items: _turns(0, 30), loading: false));
      final container = _container(tester);
      // Read back a little: the prompt sits low on the screen, room above it.
      await tester.drag(find.text('Prompt 28'), const Offset(0, 300));
      await pumpFrames(tester);
      expect(find.text('Prompt 28').hitTestable(), findsOneWidget);
      final before = _top(tester, 'Prompt 28');
      expect(before, greaterThan(_headerBottom(tester) + 200));

      container.read(chatRevealProvider.notifier).reveal('s1', promptSeq: _prompt(28).seq, toTurn: true);
      await tester.pump(); // Found; the glide starts after this frame.
      await tester.pump(); // Its first tick is its start: nothing has moved yet.
      await tester.pump(const Duration(milliseconds: 120));
      final midway = _top(tester, 'Prompt 28');
      expect(midway, lessThan(before), reason: 'moving, not a cut');
      await pumpFrames(tester, 8);

      expect(_top(tester, 'Prompt 28'), lessThan(midway));
      expect(_top(tester, 'Prompt 28'), lessThan(_headerBottom(tester) + 60));
      expect(find.text('Prompt 28').hitTestable(), findsOneWidget);
    });

    testWidgets('a turn on screen picked while a far landing fades out: the list comes back', (tester) async {
      final container = await _pump(tester, ChatState(items: _turns(0, 30), loading: false));
      final reveal = container.read(chatRevealProvider.notifier);
      reveal.reveal('s1', promptSeq: _prompt(3).seq, toTurn: true);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final fading = find.ancestor(of: find.text('Prompt 28'), matching: find.byType(FadeTransition));
      expect(tester.widgetList<FadeTransition>(fading).map((f) => f.opacity.value), contains(lessThan(1)));

      reveal.reveal('s1', promptSeq: _prompt(28).seq, toTurn: true);
      await pumpFrames(tester, 10);

      expect(find.text('Prompt 28').hitTestable(), findsOneWidget);
      for (final fade in tester.widgetList<FadeTransition>(fading)) {
        expect(fade.opacity.value, 1, reason: 'not left faded out');
      }
    });

    testWidgets('a numbered turn resolves its prompt after paging history', (tester) async {
      final chat = _PagedChat()
        ..olderTurns = [TurnTrace(turn: 96, startSeq: 10, endSeq: 12, start: _today, end: _today, spans: const [])];
      final container = await _pump(
        tester,
        ChatState(items: _turns(0, 2), loading: false),
        overrides: [chatProvider('p1').overrideWith(() => chat)],
      );
      container.read(currentSessionProvider.notifier).select('p1');
      await pumpFrames(tester);
      container.read(chatRevealProvider.notifier).reveal('p1', turnNumber: 96, toTurn: true);
      await pumpFrames(tester, 12);
      expect(chat.loadOlderCalls, 1);
      expect(find.text('Prompt 5').hitTestable(), findsOneWidget);
    });

    testWidgets('a turn not loaded yet: older pages first, then the landing', (tester) async {
      final chat = _PagedChat();
      final container = await _pump(
        tester,
        ChatState(items: _turns(0, 2), loading: false),
        overrides: [chatProvider('p1').overrideWith(() => chat)],
      );
      container.read(currentSessionProvider.notifier).select('p1');
      await pumpFrames(tester);
      expect(find.text('Prompt 39').hitTestable(), findsOneWidget);

      container.read(chatRevealProvider.notifier).reveal('p1', promptSeq: _prompt(5).seq, toTurn: true);
      await pumpFrames(tester, 12);

      expect(chat.loadOlderCalls, 1);
      expect(find.text('Prompt 5').hitTestable(), findsOneWidget);
      expect(_top(tester, 'Prompt 5'), lessThan(_headerBottom(tester) + 60));
    });
  });

  group('点消息看时间', () {
    testWidgets('always visible shows both stamps and keeps them open after a tap', (tester) async {
      await _pump(tester, ChatState(items: _turns(1, 2), loading: false), showMessageTimes: true);
      final sent = formatWhen(_prompt(1).time);
      final answered = '${formatWhen(_reply(1).time!)} · V4 Pro';
      expect(find.text(sent).hitTestable(), findsOneWidget);
      expect(find.text(answered).hitTestable(), findsOneWidget);
      await tester.tap(find.text('Prompt 1'));
      await pumpFrames(tester, 4);
      expect(find.text(answered).hitTestable(), findsOneWidget);
    });

    testWidgets('a tap opens the line, the next tap folds it; one message at a time', (tester) async {
      await _pump(tester, ChatState(items: _turns(0, 2), loading: false));
      final sent = formatWhen(_prompt(1).time);
      final answered = '${formatWhen(_reply(1).time!)} · V4 Pro';
      expect(find.text(sent), findsNothing, reason: 'hidden while reading');

      await tester.tap(find.text('Prompt 1'));
      await pumpFrames(tester, 4);
      expect(find.text(sent).hitTestable(), findsOneWidget);

      final answer = find.textContaining('Answer 1', findRichText: true).first;
      await tester.tap(answer);
      await pumpFrames(tester, 4);
      expect(find.text(answered).hitTestable(), findsOneWidget);
      expect(find.text(sent), findsNothing, reason: 'the other line folds');

      await tester.tap(answer);
      await pumpFrames(tester, 4);
      expect(find.text(answered), findsNothing);
    });
  });
}

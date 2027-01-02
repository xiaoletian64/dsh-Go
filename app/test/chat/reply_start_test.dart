import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/chat/chat_list.dart';
import 'package:dsh_app/ui/chat/widgets/assistant_message.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

final _time = DateTime.utc(2026);
final _long = List.generate(100, (line) => 'Reply paragraph $line').join('\n\n');

ChatState _turn({String? end, bool short = false, bool multiple = false}) => ChatState(
  loading: false,
  running: end == null,
  items: [
    UserChatItem(seq: 1, time: _time, text: 'Earlier', images: const [], files: const []),
    AssistantChatItem(id: 'previous', seq: 2, text: _long, reasoning: '', streaming: false),
    UserChatItem(seq: 4, time: _time, text: 'Now', images: const [], files: const []),
    if (multiple) ...[
      AssistantChatItem(id: 'draft', seq: 5, text: 'Working', reasoning: '', streaming: false),
      AssistantChatItem(
        id: 'first',
        seq: 6,
        text: 'First final answer',
        reasoning: '',
        streaming: false,
        isFinalAnswer: true,
      ),
    ],
    AssistantChatItem(
      id: 'last',
      seq: 7,
      text: short ? 'Short answer' : _long,
      reasoning: '',
      streaming: false,
      isFinalAnswer: multiple,
    ),
  ],
  turns: [
    TurnTrace(
      turn: 2,
      startSeq: 3,
      start: _time,
      spans: const [],
      endSeq: end == null ? null : 8,
      end: end == null ? null : _time.add(const Duration(seconds: 5)),
      endReason: end == null ? null : TurnEndReason(end),
    ),
  ],
);

ScrollPosition _position(WidgetTester tester) =>
    tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!.position;

Future<FakeChatController> _open(
  WidgetTester tester, {
  bool enabled = true,
  bool folded = true,
  bool finished = false,
  bool short = false,
  bool multiple = false,
}) async {
  usePhoneView(tester);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  if (!folded) {
    tester.view.devicePixelRatio = 2.9;
    tester.view.physicalSize = const Size(2800, 1840);
  }
  final harness = ChatHarness(
    session: 's1',
    settings: AppSettings(loaded: true, jumpToReplyStart: enabled, foldCompletedTurns: folded),
    states: {'s1': _turn(end: finished ? 'completed' : null, short: short, multiple: multiple)},
  );
  await tester.pumpWidget(
    testApp(
      const Scaffold(body: ChatList(sessionId: 's1', topInset: 56, bottomInset: 6)),
      overrides: harness.overrides,
    ),
  );
  await pumpFrames(tester, 12);
  expect(_position(tester).extentAfter, closeTo(0, 1));
  return harness.controllers['s1']!;
}

void main() {
  for (final folded in [true, false]) {
    testWidgets('#2215 long replies land at their start when opted in (folded=$folded)', (tester) async {
      final chat = await _open(tester, folded: folded);
      chat.emit(_turn(end: 'completed'));
      await pumpFrames(tester, 20);
      final last = find.byWidgetPredicate((w) => w is AssistantMessage && w.item.id == 'last');
      expect(tester.getRect(last).top, inInclusiveRange(55.0, 100.0));
      expect(_position(tester).extentAfter, greaterThan(500));
    });
  }

  testWidgets('#2215 folded intermediate steps stay hidden while the first of two answers is revealed', (tester) async {
    final chat = await _open(tester, multiple: true);
    chat.emit(_turn(end: 'completed', multiple: true));
    await pumpFrames(tester, 20);
    final first = find.byWidgetPredicate((w) => w is AssistantMessage && w.item.id == 'first');
    expect(tester.getRect(first).top, inInclusiveRange(55.0, 100.0));
    expect(find.byWidgetPredicate((w) => w is AssistantMessage && w.item.id == 'draft'), findsNothing);
  });

  testWidgets('#2215 a short reply already in view stays at the bottom', (tester) async {
    final chat = await _open(tester, short: true);
    chat.emit(_turn(end: 'completed', short: true));
    await pumpFrames(tester, 20);
    expect(_position(tester).extentAfter, closeTo(0, 1));
  });

  for (final scenario in ['off', 'reopened', 'aborted', 'scrolled', 'background', 'reconnected']) {
    testWidgets('#2215 preserves the current reading position when $scenario', (tester) async {
      final chat = await _open(tester, enabled: scenario != 'off', finished: scenario == 'reopened');
      if (scenario == 'scrolled') {
        final p = _position(tester);
        p.jumpTo(p.maxScrollExtent - 480);
        await pumpFrames(tester);
      }
      if (scenario == 'background') {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      } else if (scenario == 'reconnected') {
        chat.emit(_turn().copyWith(streamLost: true));
        await pumpFrames(tester);
      }
      final before = _position(tester).pixels;
      chat.emit(_turn(end: scenario == 'aborted' ? 'aborted' : 'completed'));
      await pumpFrames(tester, 20);
      if (scenario == 'scrolled') {
        expect(_position(tester).pixels, closeTo(before, 1));
      } else {
        expect(_position(tester).extentAfter, closeTo(0, 1));
      }
    });
  }
}

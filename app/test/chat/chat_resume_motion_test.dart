import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/ui/chat/agent_chat_list.dart';
import 'package:dsh_app/ui/chat/chat_list.dart';
import 'package:dsh_app/ui/chat/widgets/stream_motion.dart';
import 'package:dsh_app/ui/theme/motion.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';
import 'support/sample_chat.dart';

void main() {
  setUpAll(loadTestFonts);

  for (final agent in [false, true]) {
    for (final reading in [true, false]) {
      testWidgets('a retained chat resumes without replaying movement (agent: $agent, reading: $reading)', (
        tester,
      ) async {
        usePhoneView(tester);
        final lifecycle = tester.binding.handleAppLifecycleStateChanged;
        lifecycle(AppLifecycleState.resumed);
        addTearDown(() => lifecycle(AppLifecycleState.resumed));
        final rows = ValueNotifier<List<ChatItem>>([for (var i = 1; i <= 48; i++) user(i, 'Message $i\nSecond line')]);
        addTearDown(rows.dispose);
        final harness = ChatHarness(
          session: 's1',
          states: {'s1': ChatState(loading: false, items: rows.value)},
        );
        await tester.pumpWidget(
          testApp(
            AppMotionScope(
              fluid: true,
              child: Scaffold(
                body: agent
                    ? ValueListenableBuilder<List<ChatItem>>(
                        valueListenable: rows,
                        builder: (_, items, _) => AgentChatList(items: items, running: false, turns: const []),
                      )
                    : const ChatList(sessionId: 's1', topInset: 0, bottomInset: 0),
              ),
            ),
            overrides: harness.overrides,
          ),
        );
        await pumpFrames(tester, 12);
        final list = find.byType(CustomScrollView);
        final position = tester.widget<CustomScrollView>(list).controller!.position;
        expect(position.extentAfter, closeTo(0, 1));
        if (reading) {
          await tester.fling(list, const Offset(0, 260), 2200);
          await tester.pump(const Duration(milliseconds: 16));
          expect(position.isScrollingNotifier.value, isTrue);
          expect(position.extentAfter, greaterThan(160));
        }

        void append(int count) {
          final n = rows.value.length;
          rows.value = [...rows.value, for (var i = n + 1; i <= n + count; i++) user(i, 'Message $i')];
          if (!agent) harness.controllers['s1']!.emit(ChatState(loading: false, items: rows.value));
        }

        final before = position.pixels;
        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.paused);
        lifecycle(AppLifecycleState.detached);
        append(4);
        lifecycle(AppLifecycleState.resumed);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));
        if (reading) {
          await pumpFrames(tester, 32);
          expect(position.pixels, closeTo(before, 1));
          await tester.drag(list, const Offset(0, 110));
          await tester.pump();
          expect(position.pixels, lessThan(before - 30));
        } else {
          Iterable<StreamFadeIn> arrivals() =>
              tester.widgetList<StreamFadeIn>(find.byType(StreamFadeIn)).where((row) => row.enabled);
          expect(arrivals(), isEmpty);
          expect(position.extentAfter, closeTo(0, 1));
          append(1);
          await tester.pump();
          expect(arrivals(), isNotEmpty, reason: 'a new foreground message still animates');
        }
      });
    }
  }
}

import 'dart:convert';

import 'package:dsh_app/companion/companion_state.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/session_modes.dart';
import 'package:dsh_app/ui/chat/chat_list.dart';
import 'package:dsh_app/ui/chat/widgets/assistant_message.dart';
import 'package:dsh_app/ui/chat/widgets/user_bubble.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';
import 'support/sample_chat.dart';

void main() {
  setUpAll(loadTestFonts);
  const raw = '[表情:开心]你好。[动作:摇尾巴]';
  const id = 'example';

  for (final bound in [false, true]) {
    testWidgets('#4155 only companion replies hide marks, even after preset refresh (bound=$bound)', (tester) async {
      SharedPreferences.setMockInitialValues({
        if (bound) 'companion_sessions': jsonEncode({'local:local': const CompanionBinding(id).toJson()}),
      });
      String? preset;
      final reply = assistant(2, raw);
      final chat = ChatHarness(
        session: id,
        states: {
          id: ChatState(loading: false, items: [user(1, raw), reply]),
        },
        extra: [sessionModesProvider.overrideWith((ref, id) => SessionModes(agentPreset: preset))],
      );
      usePhoneView(tester);
      await tester.pumpWidget(
        testApp(
          const Scaffold(body: ChatList(sessionId: id, topInset: 0, bottomInset: 0)),
          overrides: chat.overrides,
        ),
      );
      await pumpFrames(tester, 6);
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatList)), listen: false);
      String rendered() => tester.widget<AssistantMessage>(find.byType(AssistantMessage)).item.text;
      expect(rendered(), bound ? '你好。' : raw);
      for (final name in [companionPresetId, 'regular-agent']) {
        preset = name;
        container.invalidate(sessionModesProvider(id));
        await pumpFrames(tester, 4);
        expect(rendered(), name == companionPresetId ? '你好。' : raw);
        expect(tester.widget<UserBubble>(find.byType(UserBubble)).text, raw);
        expect(reply.text, raw);
      }
    });
  }
}

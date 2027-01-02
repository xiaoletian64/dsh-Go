import 'dart:async';

import 'package:dsh_app/companion/companion_state.dart' show companionSessionFilterProvider;
import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/speech/deepseek_speech.dart';
import 'package:dsh_app/speech/read_aloud.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/reply_feel.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../speech/speech_fakes.dart';
import 'support/harness.dart';

class _Prompts extends FakeChatController {
  _Prompts(String session) : super(session, const ChatState(loading: false));
  bool armed = false;
  Completer<void>? syncing;
  String? roomTask;

  @override
  void followRoomTask(String requestId) => roomTask = requestId;

  @override
  Future<bool> send(
    String text, {
    List<DraftAttachment> attachments = const [],
    SendMode mode = SendMode.now,
    bool verbatim = false,
    String? originalRequestId,
    Future<bool> Function(String requestId)? beforeDeliver,
    bool Function()? deliveryAllowed,
  }) async {
    armed = beforeDeliver != null;
    if (syncing != null) await syncing!.future;
    if (beforeDeliver != null) await beforeDeliver('my-prompt');
    emit(const ChatState(loading: false, running: true));
    return true;
  }
}

ChatState _completed({
  String requestId = 'my-prompt',
  String reason = 'completed',
  bool streaming = false,
  String text = '新回复。',
}) {
  final start = DateTime.utc(2026);
  return ChatState(
    loading: false,
    items: [
      UserChatItem(seq: 12, time: start, requestId: requestId, text: 'ask', images: const [], files: const []),
      AssistantChatItem(id: 'a13', seq: 13, text: text, reasoning: '别读推理', streaming: streaming),
    ],
    turns: [
      TurnTrace(
        turn: 4,
        startSeq: 11,
        start: start,
        end: start.add(const Duration(seconds: 3)),
        endSeq: 14,
        endReason: TurnEndReason(reason),
        spans: const [],
      ),
    ],
  );
}

Future<void> _toggle(WidgetTester tester) async {
  await tester.tap(find.byType(AttachButton));
  await pumpFrames(tester, 10);
  final row = find.text('自动朗读回复');
  await tester.ensureVisible(row);
  await tester.tap(row);
  await pumpFrames(tester, 12);
}

Future<void> _send(WidgetTester tester) async {
  await tester.enterText(find.byType(TextField), 'ask');
  await pumpFrames(tester, 4);
  await tester.tap(find.byIcon(AppIcons.send));
  await pumpFrames(tester);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets('#3035 the live region distinguishes a phone query from a phone action', (tester) async {
    usePhoneView(tester);
    mockClipboard(tester);
    final h = ChatHarness(session: 's1');
    await tester.pumpWidget(testApp(const ChatScreen(), overrides: h.overrides));
    await pumpFrames(tester);
    final chat = h.controllers['s1']!;
    final start = DateTime.utc(2026);
    Future<void> check(List<String> calls, String expected, {String reason = 'completed'}) async {
      chat.emit(const ChatState(loading: false, running: true));
      await pumpFrames(tester);
      chat.emit(
        ChatState(
          loading: false,
          turns: [
            TurnTrace(
              turn: 1,
              startSeq: 0,
              start: start,
              endSeq: calls.length + 1,
              end: start.add(const Duration(seconds: 1)),
              endReason: TurnEndReason(reason),
              spans: [
                for (final (i, tool) in calls.indexed)
                  TraceSpan(kind: TraceKind.tool, step: 1, seq: i + 1, start: start, toolName: tool),
              ],
            ),
          ],
        ),
      );
      await pumpFrames(tester);
      expect(
        find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.liveRegion == true && w.properties.label == expected,
        ),
        findsOneWidget,
        reason: expected,
      );
    }

    await check(['mcp__phone__apps', 'mcp__phone__screen'], appL10n.chatPhoneQueries);
    await check(['mcp__phone__screen', 'mcp__phone__tap'], appL10n.chatTurnCompleted);
    await check(['mcp__phone__screen'], appL10n.commonStopped, reason: 'aborted');
    await check([], appL10n.activityTraceOutputLimit, reason: 'max-tokens');
    await check([], appL10n.chatTurnCompleted);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final bound in [false, true]) {
    testWidgets('only a bound room marks the full chat prompt with silent reading off ($bound)', (tester) async {
      final old = debugDesktop;
      debugDesktop = false;
      addTearDown(() => debugDesktop = old);
      usePhoneView(tester);
      mockClipboard(tester);
      final harness = ChatHarness(session: 's1');
      final chat = _Prompts('s1');
      await tester.pumpWidget(
        testApp(
          const ChatScreen(),
          overrides: [
            ...harness.overrides.take(harness.overrides.length - 1),
            chatProvider.overrideWith2((id) => chat),
            companionSessionFilterProvider.overrideWithValue(
              (host, session, {agentPreset}) => bound && session == 's1',
            ),
            speechAudioProvider.overrideWithValue(FakeAudio()),
          ],
        ),
      );
      await pumpFrames(tester);
      await _send(tester);
      expect(chat.roomTask, bound ? 'my-prompt' : null);
    });
  }

  test('read only a committed reply to our prompt in the latest successful turn', () {
    final complete = _completed();
    AssistantChatItem? read(ChatState s) => completedReplyFor(s.items, s.turns.last, 'my-prompt');
    expect(read(complete)?.text, '新回复。');
    expect(read(_completed(reason: 'aborted')), isNull);
    expect(read(_completed(reason: 'max-tokens')), isNull);
    expect(read(_completed(streaming: true)), isNull);
    expect(read(_completed(requestId: 'somebody-else')), isNull);
    expect(completedReplyFor([complete.items.last], complete.turns.last, 'my-prompt'), isNull);
  });

  for (final scenario in ['fresh', 'sync', 'background', 'background during sync', 'switch', 'disabled']) {
    testWidgets('automatic system reading is opt-in for this chat and live turn only: $scenario', (tester) async {
      final old = debugDesktop;
      debugDesktop = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      usePhoneView(tester);
      mockClipboard(tester);
      final messenger = tester.binding.defaultBinaryMessenger;
      const voice = MethodChannel('dsh/companion_voice');
      final spoken = <String>[];
      messenger.setMockMethodCallHandler(voice, (call) async {
        if (call.method == 'speak') spoken.add((call.arguments as Map)['text'] as String);
        return true;
      });
      addTearDown(() {
        debugDesktop = old;
        messenger.setMockMethodCallHandler(voice, null);
      });
      final harness = ChatHarness(session: 's1');
      final chats = <String, _Prompts>{};
      await tester.pumpWidget(
        testApp(
          const ChatScreen(),
          overrides: [
            ...harness.overrides.take(harness.overrides.length - 1),
            chatProvider.overrideWith2((id) => chats[id] = _Prompts(id)),
            speechAudioProvider.overrideWithValue(FakeAudio()),
            deepSeekSpeechProvider.overrideWithValue(() async => fail('must not synthesize on a paid backend')),
          ],
        ),
      );
      await pumpFrames(tester);
      final chat = chats['s1']!;
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      await _toggle(tester);
      chat.emit(_completed());
      await pumpFrames(tester);
      expect(spoken, isEmpty, reason: 'no replay of previous turns');
      if (scenario == 'background during sync') chat.syncing = Completer<void>();
      await _send(tester);
      expect(chat.armed, isTrue);
      switch (scenario) {
        case 'fresh':
          break;
        case 'sync':
          chat.emit(const ChatState(loading: false, running: true, syncing: true));
          await pumpFrames(tester);
        case 'background during sync':
        case 'background':
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          chat.syncing?.complete();
          await pumpFrames(tester);
        case 'disabled':
          await _toggle(tester);
          chat.emit(_completed());
          await pumpFrames(tester);
          await _send(tester);
          expect(chat.armed, isFalse);
        case 'switch':
          final session = container.read(currentSessionProvider.notifier);
          session.select('s2');
          await pumpFrames(tester);
          session.select('s1');
          await pumpFrames(tester);
          await _send(tester);
      }
      const tagged =
          '<thinking>隐藏推理</thinking>\n新回复。\n```dart\nprivateCode();\n```\n'
          'user\nCurrent runtime context. This snapshot supersedes earlier runtime-context snapshots.\n'
          'Current working directory: "/private"';
      chats['s1']!.emit(_completed(text: scenario == 'fresh' ? tagged : '新回复。'));
      await pumpFrames(tester);
      expect(spoken, scenario == 'fresh' ? ['新回复。'] : isEmpty);
      if (scenario == 'background during sync') {
        await _send(tester);
        chat.emit(_completed());
        await pumpFrames(tester);
        expect(spoken, ['新回复。'], reason: 'only the next foreground prompt can arm reading');
      }
      if (scenario == 'fresh') {
        container.read(readAloudProvider.notifier).stop();
        chat.emit(const ChatState(loading: false, running: true));
        chat.emit(_completed());
        await pumpFrames(tester);
        expect(spoken, ['新回复。'], reason: 'manual stop and replay never start the same turn twice');
      }
    });
  }
}

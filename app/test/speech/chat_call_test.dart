import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_app/speech/call/chat_call.dart';
import 'package:dsh_app/speech/call/voice_call.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_out.dart';
import 'package:dsh_app/speech/speech_settings.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';
import 'speech_fakes.dart';

class _NoBargeIn extends CallSettingsController {
  @override
  CallSettings build() => const CallSettings(bargeIn: false);
}

class _QueuedChat extends FakeChatController {
  _QueuedChat(String id) : super(id, const ChatState(loading: false, running: true));

  Completer<void>? holdDelivery;
  bool prepared = false;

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
    if (beforeDeliver != null && !await beforeDeliver('voice-id')) return false;
    prepared = true;
    if (holdDelivery != null) await holdDelivery!.future;
    if (deliveryAllowed != null && !deliveryAllowed()) return false;
    return super.send(text, mode: mode);
  }
}

void main() {
  testWidgets('a call on a borrowed session cannot deliver or interrupt after its target changes', (tester) async {
    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(FakeCallHost.new),
        callSettingsProvider.overrideWith(_NoBargeIn.new),
        chatProvider.overrideWith2(_QueuedChat.new),
      ],
    );
    final chat = container.read(chatProvider('one').notifier) as _QueuedChat;
    chat.holdDelivery = Completer<void>();
    var current = true;
    final conversation = ChatCallConversation(
      container,
      () async => 'one',
      existingSession: 'one',
      isCurrent: () => current,
    );
    try {
      final send = conversation.send('待发送的语音');
      await tester.pump();
      expect(chat.prepared, isTrue);
      current = false;
      chat.holdDelivery!.complete();
      expect(await send, isFalse);
      expect(conversation.sessionId, isNull);
      expect(await conversation.send('切换后的语音'), isFalse);
      await conversation.interrupt();
      expect(chat.sent, isEmpty);
      expect(chat.cancels, 0);
    } finally {
      conversation.dispose();
      container.dispose();
    }
  });

  for (final interrupt in [false, true]) {
    testWidgets('a delayed chat opening cannot reclaim an utterance after ${interrupt ? 'stop' : 'replacement'}', (
      tester,
    ) async {
      final harness = ChatHarness(session: 'one', extra: [activeHostProvider.overrideWith(FakeCallHost.new)]);
      final container = ProviderContainer(overrides: harness.overrides);
      final gate = Completer<String?>();
      var opens = 0;
      final conversation = ChatCallConversation(container, () => opens++ == 0 ? gate.future : Future.value('two'));
      try {
        final first = conversation.send('第一句');
        if (interrupt) {
          await conversation.interrupt();
        } else {
          expect(await conversation.send('第二句'), isTrue);
          expect(harness.controllers['two']!.sent, ['第二句']);
        }
        gate.complete('one');
        expect(await first, isFalse);
        expect(harness.controllers['one'], isNull);
        expect(conversation.sessionId, interrupt ? isNull : 'two');
      } finally {
        conversation.dispose();
        container.dispose();
      }
    });
  }

  testWidgets('with interruptions off a busy chat waits for this queued voice request, not the previous reply', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(FakeCallHost.new),
        callSettingsProvider.overrideWith(_NoBargeIn.new),
        chatProvider.overrideWith2(_QueuedChat.new),
      ],
    );
    final chat = container.read(chatProvider('one').notifier) as _QueuedChat;
    final conversation = ChatCallConversation(container, () async => 'one');
    final replies = <CallReply>[];
    final subscription = conversation.replies.listen(replies.add);
    UserChatItem user(String id) =>
        UserChatItem(seq: 2, time: DateTime(2026), text: '说下一个', images: const [], files: const [], requestId: id);
    try {
      expect(await conversation.send('说下一个'), isTrue);
      expect(chat.sentModes, [SendMode.queue]);
      await tester.pump(const Duration(minutes: 2));
      const old = AssistantChatItem(id: 'old', text: '上一轮', reasoning: '');
      chat.emit(const ChatState(items: [old]));
      chat.emit(ChatState(running: true, items: [old, user('other-id')]));
      const other = AssistantChatItem(id: 'other', text: '另一个请求', reasoning: '');
      chat.emit(ChatState(items: [old, user('other-id'), other]));
      await tester.pump();
      expect(replies, isEmpty);
      final items = [old, user('other-id'), other, user('voice-id')];
      chat.emit(ChatState(running: true, items: items));
      // While the call is waiting, reconnect can mark the snapshot idle,
      // then backfill older history ahead of this utterance.
      chat.emit(ChatState(syncing: true, items: items));
      chat.emit(
        ChatState(
          items: [
            const AssistantChatItem(id: 'older', text: '很早的历史记录', reasoning: ''),
            ...items,
            const AssistantChatItem(id: 'new', text: '新回答', reasoning: ''),
          ],
        ),
      );
      await tester.pump();
      expect(replies.last.done, isTrue);
      expect(replies.map((r) => r.text).toSet(), {'新回答'});
    } finally {
      unawaited(subscription.cancel());
      conversation.dispose();
      container.dispose();
    }
  });

  testWidgets('paging in older history during a call never reads it aloud without an echo', (tester) async {
    final harness = ChatHarness(session: 'one', extra: [activeHostProvider.overrideWith(FakeCallHost.new)]);
    final container = ProviderContainer(overrides: harness.overrides);
    addTearDown(container.dispose);
    final conversation = ChatCallConversation(container, () async => 'one');
    addTearDown(conversation.dispose);
    final replies = <CallReply>[];
    final subscription = conversation.replies.listen(replies.add);
    addTearDown(subscription.cancel);
    final chat = container.read(chatProvider('one').notifier) as FakeChatController;
    const previous = AssistantChatItem(id: 'a6', seq: 6, text: '上次的回复', reasoning: '');
    chat.emit(const ChatState(loading: false, items: [previous]));
    expect(await conversation.send('继续'), isTrue);
    const backfill = AssistantChatItem(id: 'a2', seq: 2, text: '更早的私密内容', reasoning: '');
    chat.emit(const ChatState(running: true, items: [backfill, previous]));
    await tester.pump();
    expect(replies, isEmpty);
    const answer = AssistantChatItem(id: 'a9', seq: 9, text: '新的回答', reasoning: '');
    chat.emit(const ChatState(items: [backfill, previous, answer]));
    await tester.pump();
    expect(replies.map((reply) => reply.text).toSet(), {'新的回答'});
    expect(replies.last.done, isTrue);
  });

  for (final queued in [false, true]) {
    testWidgets('a call reads only its own turn after reconnect (queued: $queued)', (tester) async {
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(FakeCallHost.new),
          callSettingsProvider.overrideWith(_NoBargeIn.new),
          chatProvider.overrideWith2(_QueuedChat.new),
        ],
      );
      addTearDown(container.dispose);
      final chat = container.read(chatProvider('one').notifier) as _QueuedChat;
      if (!queued) chat.emit(const ChatState(loading: false));
      final conversation = ChatCallConversation(container, () async => 'one');
      addTearDown(conversation.dispose);
      final replies = <CallReply>[];
      final subscription = conversation.replies.listen(replies.add);
      addTearDown(subscription.cancel);
      expect(await conversation.send('帮我查一下'), isTrue);
      final now = DateTime(2026);
      UserChatItem user(int seq, String id) =>
          UserChatItem(seq: seq, time: now, text: id, images: const [], files: const [], requestId: id);
      chat.emit(
        ChatState(
          running: true,
          turns: [
            TurnTrace(turn: 1, startSeq: 1, start: now, endSeq: 6, end: now, spans: const []),
            TurnTrace(turn: 2, startSeq: 7, start: now, spans: const []),
          ],
          items: [
            user(2, 'voice-id'),
            const AssistantChatItem(id: 'a3', seq: 3, text: '我查一下', reasoning: ''),
            user(4, 'same-turn-steer'),
            const AssistantChatItem(id: 'a5', seq: 5, text: '查到了', reasoning: ''),
            user(8, 'other-id'),
            const AssistantChatItem(id: 'a9', seq: 9, text: '下一轮', reasoning: ''),
            const AssistantChatItem(id: 'draft', streaming: true, text: '还在写', reasoning: ''),
          ],
        ),
      );
      await tester.pump();
      expect(replies.map((reply) => reply.text).toSet(), {'我查一下\n查到了'});
      expect(replies.last.done, isTrue);
    });
  }

  testWidgets('speech under an approval card stays a chat message', (tester) async {
    const question = UserQuestionRequest(
      eventId: 'access',
      sessionId: 'one',
      questions: [
        UserQuestion(id: 'confirm', question: '授权吗？', intent: {'kind': 'approval'}),
      ],
    );
    final harness = ChatHarness(
      session: 'one',
      states: {
        'one': const ChatState(loading: false, running: true, questions: [question]),
      },
      extra: [activeHostProvider.overrideWith(FakeCallHost.new)],
    );
    final container = ProviderContainer(overrides: harness.overrides);
    final conversation = ChatCallConversation(container, () async => 'one');
    try {
      expect(await conversation.send('稍等一下'), isTrue);
      final chat = harness.controllers['one']!;
      expect(chat.sent, ['稍等一下']);
      expect(chat.answers, isEmpty);
    } finally {
      conversation.dispose();
      container.dispose();
    }
  });

  testWidgets('a call never follows or cancels a same-id chat after changing hosts', (tester) async {
    final harness = ChatHarness(session: 'one', extra: [activeHostProvider.overrideWith(FakeCallHost.new)]);
    final container = ProviderContainer(overrides: harness.overrides);
    addTearDown(container.dispose);
    final conversation = ChatCallConversation(container, () async => 'one');
    addTearDown(conversation.dispose);
    final replies = <CallReply>[];
    final subscription = conversation.replies.listen(replies.add);
    addTearDown(subscription.cancel);
    expect(await conversation.send('first host'), isTrue);
    final chat = harness.controllers['one']!;
    container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    chat.emit(
      const ChatState(
        running: true,
        items: [AssistantChatItem(id: 'elsewhere', text: 'another host', reasoning: '')],
      ),
    );
    await tester.pump();
    await conversation.interrupt();
    expect(replies, isEmpty);
    expect(chat.cancels, 0);
    expect(conversation.sessionId, isNull);
    expect(await conversation.send('wrong host'), isFalse);
    expect(chat.sent, ['first host']);
  });

  testWidgets('a shorter committed reply replaces the speculative transcript', (tester) async {
    final harness = ChatHarness(session: 'one', extra: [activeHostProvider.overrideWith(FakeCallHost.new)]);
    final container = ProviderContainer(overrides: harness.overrides);
    final conversation = ChatCallConversation(container, () async => 'one');
    final replies = <CallReply>[];
    final subscription = conversation.replies.listen(replies.add);
    try {
      expect(await conversation.send('改时间了？'), isTrue);
      final chat = harness.controllers['one']!;
      chat.emit(
        const ChatState(
          running: true,
          items: [AssistantChatItem(id: 'reply', text: '改在下周三上午', reasoning: '', streaming: true)],
        ),
      );
      chat.emit(
        const ChatState(
          items: [AssistantChatItem(id: 'reply', text: '改在明天', reasoning: '')],
        ),
      );
      await tester.pump();
      expect(replies.first.text, '改在下周三上午');
      expect(replies.last.done, isTrue);
      expect(replies.last.text, '改在明天');
    } finally {
      unawaited(subscription.cancel());
      conversation.dispose();
      container.dispose();
    }
  });

  for (final delayed in [false, true]) {
    testWidgets('the first send cannot end the next call turn (late failure: $delayed)', (tester) async {
      final harness = ChatHarness(session: 'one', extra: [activeHostProvider.overrideWith(FakeCallHost.new)]);
      final container = ProviderContainer(overrides: harness.overrides);
      final chat = container.read(chatProvider('one').notifier) as FakeChatController;
      final audio = FakeAudio();
      final cloud = FakeCloud();
      final out = FakeOut();
      final call = VoiceCallController(
        audio: audio,
        conversation: ChatCallConversation(container, () async => 'one'),
        recognizer: () async => cloud,
        voice: () => out,
        choices: () async =>
            (bargeIn: true, speaker: true, spokenHint: null, pause: CallPause.normal, volumeGate: false),
      );
      Future<void> say(String text) async {
        cloud.text = text;
        audio.emit(const SpeechStart(over: false));
        audio.emit(Utterance(Uint8List(32044), const Duration(seconds: 1)));
        await tester.pump();
      }

      try {
        await call.start();
        final gate = Completer<bool>();
        if (delayed) chat.sendResult = gate.future;
        await say('第一句');
        await tester.pump(const Duration(minutes: 1));
        chat.sendResult = delayed ? null : gate.future;
        await say('第二句');
        expect(chat.sent, ['第一句', '第二句']);
        if (delayed) gate.complete(false);
        await tester.pump(const Duration(minutes: 1));
        expect(call.phase, CallPhase.thinking);
        expect(call.error, isNull);
        if (!delayed) gate.complete(true);
        await tester.pump();
        chat.emit(const ChatState(running: true));
        chat.emit(
          const ChatState(
            items: [AssistantChatItem(id: 'reply', text: '听到了', reasoning: '')],
          ),
        );
        await tester.pump();
        expect(out.added, ['听到了']);
        expect(out.finished, isTrue);
        out.emit(const SpeechOutDone());
        expect(call.phase, CallPhase.listening);
        expect(call.ended, isNull);
      } finally {
        call.dispose();
        container.dispose();
      }
    });
  }
}

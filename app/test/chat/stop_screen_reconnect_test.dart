import 'dart:async';

import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/composer_quote.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';

class _Host extends Notifier<AsyncValue<HostConnection?>> {
  @override
  AsyncValue<HostConnection?> build() => AsyncData(fakeConnection);

  void use(DshClient client) => state = AsyncData(HostConnection(client: client, isLocal: true));
}

final _host = NotifierProvider<_Host, AsyncValue<HostConnection?>>(_Host.new);

class _LateChat extends FakeChatController {
  _LateChat(super.sessionId, super.initial);
  final lost = Completer<List<PendingPrompt>>();
  final answering = Completer<bool>();

  @override
  Future<bool> answer(UserQuestionRequest request, List<QuestionAnswer> values) {
    answers.add((request, values));
    return answering.future;
  }

  @override
  Future<List<PendingPrompt>> cancel() {
    cancels++;
    return lost.future;
  }

  @override
  Future<List<PendingPrompt>> sendNow(PendingPrompt prompt) {
    sentNow.add(prompt.requestId);
    return lost.future;
  }
}

const _text = '只属于旧主机的消息';
final _prompt = PendingPrompt(
  requestId: 'old-prompt',
  text: _text,
  time: DateTime(2026, 10, 27),
  mode: SendMode.queue,
  inboxId: 'old-inbox',
  slot: InboxSlot.nextTurn,
);

Future<ProviderContainer> _screen(WidgetTester tester, _LateChat chat) async {
  usePhoneView(tester);
  mockClipboard(tester);
  final harness = ChatHarness(session: 'same-id');
  await tester.pumpWidget(
    testApp(
      const ChatScreen(),
      overrides: [
        for (final override in harness.overrides)
          if (override.origin != activeConnectionProvider && override.origin != chatProvider) override,
        activeConnectionProvider.overrideWith((ref) => ref.watch(_host)),
        chatProvider.overrideWith2((_) => chat),
      ],
    ),
  );
  await pumpFrames(tester);
  return ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
}

String _composer(WidgetTester tester) => tester.widget<TextField>(find.byType(TextField)).controller!.text;

Future<void> _replace(WidgetTester tester, ProviderContainer container) async {
  final replacement = DshClient(DshConnection(Uri.parse('http://127.0.0.1:10')));
  addTearDown(replacement.close);
  container.read(_host.notifier).use(replacement);
  await pumpFrames(tester);
}

Future<void> _dispose(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final (edited, retarget) in [(false, false), (true, false), (false, true)]) {
    testWidgets('failed typed answer after reconnect (edited: $edited, switched: $retarget)', (tester) async {
      const question = UserQuestionRequest(
        eventId: 'question',
        sessionId: 'same-id',
        waitCallId: 'wait',
        questions: [UserQuestion(id: 'name', question: '怎么称呼你？')],
      );
      final chat = _LateChat('same-id', const ChatState(loading: false, running: true, questions: [question]));
      final container = await _screen(tester, chat);
      final field = find.descendant(of: find.byType(Composer), matching: find.byType(TextField));
      await tester.enterText(field, '原回答');
      await tester.pump();
      tester.widget<Composer>(find.byType(Composer)).onSend();
      await pumpFrames(tester);
      expect(chat.answers, hasLength(1));
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      if (retarget) container.read(activeHostProvider.notifier).select(const HostRef.ssh('another'));
      await _replace(tester, container);
      if (edited) await tester.enterText(field, '新的草稿');
      chat.answering.complete(false);
      await pumpFrames(tester);
      final expected = retarget ? '' : (edited ? '新的草稿' : '原回答');
      expect(tester.widget<TextField>(field).controller!.text, expected);
      if (retarget) expect(container.read(draftStoreProvider).drafts.values.map((d) => d.text), isNot(contains('原回答')));
      expect(chat.sent, isEmpty);
      expect(chat.answers, hasLength(1));
      await _dispose(tester);
    });
  }

  testWidgets('a late failure cannot add the old quote to the next message', (tester) async {
    final chat = _LateChat('same-id', const ChatState(loading: false));
    final result = Completer<bool>();
    chat.sendResult = result.future;
    final container = await _screen(tester, chat);
    container.read(composerQuoteProvider.notifier).set('same-id', 'old quote');
    await tester.enterText(find.byType(TextField), _text);
    await tester.pump();
    await tester.tap(find.byIcon(AppIcons.send));
    await tester.pump();
    expect(chat.sent, [withQuote('old quote', _text)]);
    await tester.enterText(find.byType(TextField), 'new input');
    result.complete(false);
    await pumpFrames(tester);
    expect(_composer(tester), 'new input');
    expect(container.read(composerQuoteProvider)['same-id'], isNull);
    final failed = container.read(chatProvider('same-id')).pending.single;
    expect(failed.failed, isTrue);
    expect(failed.text, withQuote('old quote', _text));
    await _dispose(tester);
  });

  for (final change in ['none', 'draft', 'host', 'new error']) {
    testWidgets('writer refusal offers a retry only for the original restored draft: $change', (tester) async {
      final chat = _LateChat('same-id', const ChatState(loading: false));
      final result = Completer<bool>();
      chat.sendResult = result.future;
      final container = await _screen(tester, chat);
      await tester.enterText(find.byType(TextField), _text);
      await tester.pump();
      await tester.tap(find.byIcon(AppIcons.send));
      await tester.pump();
      const refusal = ChatState(loading: false, error: 'writer held', writerHeldRequestId: 'rejected');
      chat.emit(refusal);
      result.complete(false);
      await pumpFrames(tester);
      expect(chat.sent, [_text]);
      expect(_composer(tester), _text);
      final retry = find.text('重试');
      expect(retry, findsOneWidget);
      chat.sendResult = Future.value(true);
      switch (change) {
        case 'none':
          await tester.tap(retry);
        case 'draft':
          await tester.enterText(find.byType(TextField), 'a different message');
        case 'host':
          await _replace(tester, container);
        case 'new error':
          chat.emit(refusal.copyWith(error: 'new error'));
      }
      await pumpFrames(tester);
      expect(retry, findsNothing);
      expect(chat.sent, [_text, if (change == 'none') _text]);
      if (change == 'draft') expect(_composer(tester), 'a different message');
      await _dispose(tester);
    });
  }

  for (final replace in [false, true]) {
    testWidgets('late failed send restores only its connection: replace=$replace', (tester) async {
      final chat = _LateChat('same-id', const ChatState(loading: false));
      final result = Completer<bool>();
      chat.sendResult = result.future;
      final container = await _screen(tester, chat);
      await tester.enterText(find.byType(TextField), _text);
      await tester.pump();
      await tester.tap(find.byIcon(AppIcons.send));
      await tester.pump();
      expect(chat.sent, [_text]);
      expect(_composer(tester), isEmpty);
      if (replace) await _replace(tester, container);
      result.complete(false);
      await pumpFrames(tester);
      expect(_composer(tester), replace ? isEmpty : _text);
      if (replace) expect(container.read(draftStoreProvider).drafts['same-id']?.text, isNot(_text));
      expect(container.read(chatProvider('same-id')).pending, isEmpty);
      await _dispose(tester);
    });
  }

  final image = DraftAttachment.sniff('old.png', tinyPng);
  final queued = PendingPrompt(
    requestId: 'queued',
    text: withQuote('old quote', _text),
    time: _prompt.time,
    mode: SendMode.queue,
    inboxId: 'queued-inbox',
    slot: InboxSlot.nextTurn,
    attachments: [image],
  );

  testWidgets('withdraw does not attach an old image to a new message', (tester) async {
    final chat = _LateChat('same-id', ChatState(loading: false, running: true, pending: [queued]));
    final container = await _screen(tester, chat);
    await tester.enterText(find.byType(TextField), '下一条');
    await tester.pump();
    await tester.tap(find.text('撤回'));
    await pumpFrames(tester);
    expect(chat.withdrawn, ['queued']);
    expect(container.read(draftStoreProvider).drafts['same-id']!.attachments, isEmpty);
    expect(_composer(tester), '下一条');
    expect(container.read(composerQuoteProvider)['same-id'], isNull);
    expect(container.read(chatProvider('same-id')).pending, isEmpty);
    await _dispose(tester);
  });

  testWidgets('an empty composer restores one queue item and keeps the rest for manual retry', (tester) async {
    final chat = _LateChat('same-id', ChatState(loading: false, running: true, pending: [queued, _prompt]));
    final container = await _screen(tester, chat);
    await tester.tap(find.text('立即发送').first);
    await tester.pump();
    chat.emit(const ChatState(loading: false));
    chat.lost.complete([queued, _prompt]);
    await pumpFrames(tester);
    expect(_composer(tester), _text);
    expect(container.read(draftStoreProvider).drafts['same-id']!.attachments.single, same(image));
    expect(container.read(composerQuoteProvider)['same-id'], 'old quote');
    final failed = container.read(chatProvider('same-id')).pending.single;
    expect(failed.failed, isTrue);
    expect(failed.text, _prompt.text);
    expect(failed.attachments, isEmpty);
    expect(chat.sent, isEmpty);
    await _dispose(tester);
  });

  for (final sendNow in [false, true]) {
    testWidgets('failed queue wakeup keeps the previous prompt separate: sendNow=$sendNow', (tester) async {
      final chat = _LateChat('same-id', ChatState(loading: false, running: true, pending: [queued]));
      final container = await _screen(tester, chat);
      await tester.tap(sendNow ? find.text('立即发送') : find.byIcon(AppIcons.stopGenerating));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '下一条');
      chat.emit(const ChatState(loading: false));
      chat.lost.complete([queued]);
      await pumpFrames(tester);
      expect(_composer(tester), '下一条');
      expect(container.read(draftStoreProvider).drafts['same-id']!.attachments, isEmpty);
      expect(container.read(composerQuoteProvider)['same-id'], isNull);
      final failed = container.read(chatProvider('same-id')).pending.single;
      expect(failed.failed, isTrue);
      expect(failed.text, queued.text);
      expect(failed.attachments.single, same(image));
      expect(chat.sent, isEmpty);
      await _dispose(tester);
    });

    testWidgets('late inbox recovery cannot populate replacement composer: sendNow=$sendNow', (tester) async {
      final chat = _LateChat(
        'same-id',
        ChatState(loading: false, running: true, pending: sendNow ? [_prompt] : const []),
      );
      final container = await _screen(tester, chat);
      if (sendNow) {
        await tester.tap(find.text('立即发送'));
      } else {
        await tester.tap(find.byIcon(AppIcons.stopGenerating));
      }
      await tester.pump();
      if (sendNow) {
        expect(chat.sentNow, ['old-prompt']);
      } else {
        expect(chat.cancels, 1);
      }
      await _replace(tester, container);
      chat.lost.complete([_prompt]);
      await pumpFrames(tester);
      expect(_composer(tester), isEmpty);
      expect(container.read(draftStoreProvider).drafts['same-id']?.text, isNot(_text));
      await _dispose(tester);
    });
  }
}

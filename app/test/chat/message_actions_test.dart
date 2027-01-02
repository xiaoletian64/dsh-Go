import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart' show AppLocale;
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/cot_translation_state.dart';
import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/themes/theme_pack.dart' show ThemeAssistantStyle;
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/dsh_ui/dsh_ui_model.dart' show dshUiPlainText;
import 'package:dsh_app/ui/chat/widgets/attachments.dart' show AttachButton;
import 'package:dsh_app/ui/chat/widgets/message_actions.dart' show ReplyActionRow;
import 'package:dsh_app/ui/chat/widgets/message_translation.dart';
import 'package:dsh_app/ui/common/segmented_pill.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart' show SettingsTile;
import 'package:dsh_app/ui/share/share_panel.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';

// ---------------------------------------------------------------------------
// A scripted Host: unary calls through a carrier, events through watch().

class _SelectedHost extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;

  @override
  void select(HostRef host) => state = host;
}

class _Carrier extends DshCarrier {
  final Map<String, RpcResult Function(Map<String, Object?> request)> handlers = {};
  final calls = <(String, Map<String, Object?>)>[];

  @override
  String get kind => 'memory';

  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    final request = (args['request'] as Map).cast<String, Object?>();
    calls.add((endpoint, request));
    return handlers[endpoint]?.call(request) ?? const RpcError(DshRemoteException('gateway/not-found', 'missing'));
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => throw UnsupportedError('watch() is scripted');

  @override
  Future<void> close() async {}

  List<String> get endpoints => [for (final (e, _) in calls) e];
  Map<String, Object?> last(String endpoint) => calls.lastWhere((c) => c.$1 == endpoint).$2;
}

class _Client extends DshClient {
  _Client(this.host) : super.withCarrier(host);

  final _Carrier host;
  final events = StreamController<DshEvent>.broadcast();

  @override
  Stream<DshEvent> watch(String sessionId, {WatchOptions options = const WatchOptions()}) => events.stream;
}

Map<String, Object?> _wire(int seq, String type, [Map<String, Object?> data = const {}]) => {
  'seq': seq,
  'time': 1760000000000 + seq,
  'type': type,
  'data': data,
};

Map<String, Object?> _prompt(int seq, String text) => _wire(seq, 'user/message', {
  'id': 'u$seq',
  'role': 'user',
  'content': [
    {'type': 'text', 'text': text},
  ],
  'source': {'kind': 'user', 'rpcId': 'r$seq'},
});

Map<String, Object?> _reply(int seq, String text, {int turn = 1}) => _wire(seq, 'assistant/message', {
  'turn': turn,
  'step': 1,
  'message': {
    'id': 'm$seq',
    'role': 'assistant',
    'content': [
      {'type': 'text', 'text': text},
    ],
    'source': {'kind': 'assistant'},
  },
});

/// Two finished turns as DSH 0.2.1 writes them.
final _log = [
  _wire(0, 'permission/preset'),
  _wire(1, 'sandbox/mode'),
  _wire(2, 'approval/policy'),
  _wire(3, 'agent/inbox/spliced', {'target': 'next-turn', 'start': 0}),
  _wire(4, 'turn/start', {'turn': 1}),
  _wire(5, 'agent/inbox/spliced', {'target': 'next-turn', 'start': 0, 'removedCount': 1}),
  _wire(6, 'step/start', {'turn': 1, 'step': 1}),
  _wire(7, 'system/message', {'turn': 1, 'step': 1}),
  _prompt(8, '第一个问题'),
  _wire(9, 'session/title', {'title': '测试标题'}),
  _reply(10, '第一个回答'),
  _wire(11, 'step/end', {'turn': 1, 'step': 1}),
  _wire(12, 'turn/end', {
    'turn': 1,
    'reason': {'kind': 'completed'},
  }),
  _wire(13, 'agent/inbox/spliced', {'target': 'next-turn', 'start': 0}),
  _wire(14, 'turn/start', {'turn': 2}),
  _wire(15, 'agent/inbox/spliced', {'target': 'next-turn', 'start': 0, 'removedCount': 1}),
  _wire(16, 'step/start', {'turn': 2, 'step': 1}),
  _prompt(17, '第二个问题'),
  _reply(18, '第二个回答', turn: 2),
  _wire(19, 'step/end', {'turn': 2, 'step': 1}),
  _wire(20, 'turn/end', {
    'turn': 2,
    'reason': {'kind': 'completed'},
  }),
];

// ---------------------------------------------------------------------------
// Widget helpers.

UserChatItem _user(int seq, String text) =>
    UserChatItem(seq: seq, time: DateTime(2026, 10, 23, 9), text: text, images: const [], files: const []);

AssistantChatItem _assistant(int seq, String text) =>
    AssistantChatItem(id: 'a$seq', seq: seq, time: DateTime(2026, 10, 23, 9), text: text, reasoning: '');

ChatState _conversation() =>
    ChatState(items: [_user(1, '帮我看看测试为什么失败'), _assistant(2, '是**超时重试**多发了一次请求。')], title: '测试失败', loading: false);

Future<void> _pump(WidgetTester tester, ChatHarness harness) async {
  usePhoneView(tester);
  await tester.pumpWidget(testApp(const ChatScreen(), overrides: harness.overrides));
  await pumpFrames(tester);
}

List<String> _composerTexts(WidgetTester tester) => [
  for (final field in tester.widgetList<TextField>(find.byType(TextField))) field.controller?.text ?? '',
];

/// Records what reaches the clipboard and the share sheet.
({List<String> copied, List<String> shared}) _platform(WidgetTester tester) {
  final copied = <String>[];
  final shared = <String>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      copied.add((call.arguments as Map)['text'] as String);
    }
    return null;
  });
  messenger.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/share'), (call) async {
    shared.add((call.arguments as Map)['text'] as String);
    return 'dev.fluttercommunity.plus/share/unavailable';
  });
  return (copied: copied, shared: shared);
}

class _BranchSessions extends FakeSessions {
  @override
  List<SessionSummary> get allSessions => listed;
}

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('ChatController message actions', () {
    late _Carrier carrier;
    late _Client client;
    late ProviderContainer container;

    ChatController chat() => container.read(chatProvider('s1').notifier);
    ChatState state() => container.read(chatProvider('s1'));
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 60));

    Future<void> play(Iterable<Map<String, Object?>> wire) async {
      for (final event in wire) {
        client.events.add(SessionLogEvent.fromJson(event));
      }
      await settle();
    }

    AssistantChatItem reply(int seq) => state().items.whereType<AssistantChatItem>().firstWhere((i) => i.seq == seq);
    UserChatItem prompt(int seq) => state().items.whereType<UserChatItem>().firstWhere((i) => i.seq == seq);

    setUp(() async {
      carrier = _Carrier()
        ..handlers['session/fork'] = ((_) => const RpcOk({'sessionId': 'fork'}))
        ..handlers['session/projections'] = ((_) => const RpcOk({
          'asOfSeq': 20,
          'values': {
            'title': '测试标题',
            'inbox': {'next-turn': <Object?>[], 'next-step': <Object?>[]},
          },
        }))
        ..handlers['session/rename'] = ((r) => RpcOk({'title': r['title'], 'seq': 30}));
      client = _Client(carrier);
      container = ProviderContainer(
        overrides: [
          sessionsProvider.overrideWith(_BranchSessions.new),
          activeConnectionProvider.overrideWithValue(
            AsyncData<HostConnection?>(HostConnection(client: client, label: '本机', isLocal: true)),
          ),
        ],
      );
      container.listen(chatProvider('s1'), (_, _) {});
      // Production watch() begins with a baseline before admitting actions.
      // Model the same G54 contract in this scripted transport.
      client.events.add(
        SessionSnapshotEvent.fromJson('s1', {
          'header': {'id': 's1'},
          'cursor': -1,
          'records': <Object?>[],
          'projections': {'asOfSeq': -1, 'values': <String, Object?>{}},
        }),
      );
      await container.pump();
      expect(state().controlReady, isTrue);
    });

    tearDown(() async {
      container.dispose();
      await client.events.close();
    });

    test('current context forks through the latest stored event during a running turn', () async {
      expect(chat().canBranchCurrent, isFalse);
      await play(_log.takeWhile((entry) => (entry['seq'] as int) <= 17));
      expect(state().running, isTrue);
      expect(chat().canBranchCurrent, isTrue);
      final outcome = await chat().branchCurrent();
      expect(outcome?.sessionId, 'fork');
      expect(carrier.last('session/fork'), {'sessionId': 's1', 'atSeq': 17});
      expect(carrier.last('session/rename')['sessionId'], 'fork');
      expect(carrier.endpoints, isNot(contains('session/prompt')));
      expect(carrier.endpoints, isNot(contains('session/cancel')));
      expect(state().running, isTrue);
    });

    test('branch from the last reply of a turn, numbered title', () async {
      await play(_log);
      expect(chat().branchPointAfter(reply(10)), 12);
      expect(chat().branchPointAfter(reply(18)), 20);
      expect(chat().replyMessageId(reply(18)), 'm18');

      final outcome = await chat().branchAfter(reply(10));
      expect(outcome?.sessionId, 'fork');
      expect(carrier.last('session/fork'), {'sessionId': 's1', 'atSeq': 12});
      expect(carrier.last('session/rename'), {'sessionId': 'fork', 'title': '测试标题 (1)'});
      expect(state().error, isNull);
    });

    test('#2748 manual branches use the next known title without another session listing', () async {
      await play(_log);
      final known = container.read(sessionsProvider.notifier) as _BranchSessions;
      known.listed = [
        for (final title in ['测试标题 (1)', '测试标题 (3)', '另一个标题 (12)'])
          SessionSummary.fromJson({
            'sessionId': title,
            'projections': {
              'values': {'title': title},
            },
          }),
      ];
      final outcome = await chat().branchAfter(reply(18));
      expect(outcome?.title, '测试标题 (4)');
      expect(carrier.endpoints, isNot(contains('session/list')));
      expect(carrier.endpoints, isNot(contains('session/prompt')));
    });

    test('edit and resend forks just before the prompt', () async {
      await play(_log);
      final outcome = await chat().forkBeforePrompt(prompt(17));
      expect(outcome?.sessionId, 'fork');
      expect(carrier.last('session/fork'), {'sessionId': 's1', 'atSeq': 12});
      // The first prompt keeps only the opening settings.
      await chat().forkBeforePrompt(prompt(8));
      expect(carrier.last('session/fork'), {'sessionId': 's1', 'atSeq': 2});
    });

    test('a standalone prompt branch keeps only the prefix and gets a separate title', () async {
      await play(_log);
      final result = await chat().forkBeforePrompt(prompt(17), bumpTitle: true);
      expect(result?.sessionId, 'fork');
      expect(carrier.last('session/fork'), {'sessionId': 's1', 'atSeq': 12});
      expect(carrier.last('session/rename'), {'sessionId': 'fork', 'title': '测试标题 (1)'});
      expect(carrier.endpoints, isNot(contains('session/prompt')));
    });

    test('editing across a relay limit follows the whole prompt prelude to the previous answer', () async {
      final reads = <(int?, int?, int?)>[];
      carrier.handlers['session/page'] = (request) {
        final max = request['maxMessages'] as int?;
        final before = request['beforeSeq'] as int?;
        reads.add((max, before, request['throughSeq'] as int?));
        if (max == null || max > 250) return const RpcError(DshRemoteException('RESPONSE_TOO_LARGE', 'size'));
        return RpcOk({
          'records': [
            for (final e in _log)
              if (before == null ? (e['seq'] as int) >= 14 && (e['seq'] as int) <= 16 : (e['seq'] as int) < before)
                {'event': e},
          ],
          'hasMore': before == null,
        });
      };
      await play(_log.where((e) => (e['seq'] as int) >= 14));
      final result = await chat().forkBeforePrompt(prompt(17));
      expect(reads, [(500, null, 16), (250, null, 16), (250, 14, 16)]);
      expect(result?.sessionId, 'fork');
      expect(carrier.last('session/fork'), {'sessionId': 's1', 'atSeq': 12});
    });

    test('editing stops at an incomplete prelude even if a duplicate hides the missing event count', () async {
      carrier.handlers['session/page'] = (request) {
        final split = request['beforeSeq'] == null;
        return RpcOk({
          'records': [
            for (final e in _log)
              if (split ? [14, 16].contains(e['seq']) : (e['seq'] as int) < 14) {'event': e},
            if (split) {'event': _log.firstWhere((e) => e['seq'] == 16)},
          ],
          'hasMore': split,
        });
      };
      await play(_log.where((e) => (e['seq'] as int) >= 14));
      expect(await chat().forkBeforePrompt(prompt(17)), isNull);
      expect(carrier.endpoints.where((e) => e == 'session/page'), hasLength(1));
      expect(carrier.endpoints, isNot(contains('session/fork')));
    });

    test('a prompt at the top of the loaded window reads what came before', () async {
      carrier.handlers['session/page'] = (_) => RpcOk({
        'records': [
          for (final e in _log.where((e) => (e['seq'] as int) <= 16)) {'event': e},
        ],
        'hasMore': false,
      });
      await play(_log.where((e) => (e['seq'] as int) >= 14));
      await chat().forkBeforePrompt(prompt(17));
      expect(carrier.last('session/page')['throughSeq'], 16);
      expect(carrier.last('session/fork'), {'sessionId': 's1', 'atSeq': 12});
    });

    test('refusals land in the error banner', () async {
      await play(_log.where((e) => (e['seq'] as int) <= 18));
      // The turn has not ended yet: nothing to branch from.
      expect(chat().branchPointAfter(reply(18)), isNull);
      expect(await chat().branchAfter(reply(18)), isNull);
      expect(state().error, contains('已完成'));
      expect(carrier.endpoints, isNot(contains('session/fork')));

      carrier.handlers['session/fork'] = (_) =>
          const RpcError(DshRemoteException('session/fork-unavailable', 'event 2 is gone'));
      expect(await chat().forkBeforePrompt(prompt(8)), isNull);
      expect(state().error, '分叉失败：这里不能分叉');
    });
  });

  group('reply actions', () {
    testWidgets('the plus panel forks the current context and offers a way back', (tester) async {
      final harness = ChatHarness(
        session: 's1',
        states: {'s1': ChatState(loading: false, running: true, items: _conversation().items)},
      );
      await _pump(tester, harness);
      final chat = harness.controllers['s1']!..canBranchCurrent = true;
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      await tester.tap(find.byType(AttachButton));
      await pumpFrames(tester, 8);
      final branch = find.text('带当前上下文另开对话');
      expect(find.textContaining('不含正在输出的文字'), findsOneWidget);
      await tester.ensureVisible(branch);
      await tester.tap(branch);
      await pumpFrames(tester, 10);
      expect(chat.currentBranchRequests, 1);
      expect(chat.cancels, 0);
      expect(chat.sent, isEmpty);
      expect(container.read(currentSessionProvider), 'fork-session');
      await tester.tap(find.text('返回原对话'));
      await pumpFrames(tester);
      expect(container.read(currentSessionProvider), 's1');
    });

    testWidgets('the row: copy, and branch when DSH allows; no rating', (tester) async {
      final platform = _platform(tester);
      final harness = ChatHarness(
        session: 's1',
        states: {'s1': _conversation()},
        settings: const AppSettings(loaded: true, apiKey: testKey, assistantStyle: ThemeAssistantStyle.card),
      );
      await _pump(tester, harness);
      // Not branchable (the fake reports nothing): copy only.
      expect(find.byTooltip('复制'), findsOneWidget);
      expect(find.byTooltip('从这里分叉'), findsNothing);

      final chat = harness.controllers['s1']!;
      chat.branchPoints[2] = 7;
      chat.replyIds[2] = 'm2';
      chat.emit(_conversation());
      await pumpFrames(tester);
      expect(find.byTooltip('从这里分叉'), findsOneWidget);
      // A stored reply id no longer brings 👍 / 👎.
      expect(find.byTooltip('好的回答'), findsNothing);
      expect(find.byTooltip('有问题的回答'), findsNothing);

      await tester.tap(find.byTooltip('复制'));
      await pumpFrames(tester, 2);
      expect(platform.copied, ['是**超时重试**多发了一次请求。']);

      await tester.tap(find.byTooltip('从这里分叉'));
      await pumpFrames(tester);
      expect(chat.branched, [2]);
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      expect(container.read(currentSessionProvider), 'fork-session');
      expect(find.text('已在新对话中继续'), findsOneWidget);
      await tester.tap(find.text('返回原对话'));
      await pumpFrames(tester);
      expect(container.read(currentSessionProvider), 's1');
    });

    testWidgets('a late fork cannot take over the newly selected conversation', (tester) async {
      _platform(tester);
      final harness = ChatHarness(session: 's1', states: {'s1': _conversation()});
      await _pump(tester, harness);
      final pending = Completer<ForkOutcome?>();
      final chat = harness.controllers['s1']!;
      chat.forkOutcome = pending.future;
      chat.branchPoints[2] = 7;
      chat.emit(_conversation());
      await pumpFrames(tester);
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      await tester.tap(find.byTooltip('从这里分叉'));
      container.read(currentSessionProvider.notifier).select('s2');
      pending.complete(const ForkOutcome('fork-session'));
      await pumpFrames(tester);
      expect(chat.branched, [2]);
      expect(container.read(currentSessionProvider), 's2');
    });

    testWidgets('copy carries a visual reply as its plain summary', (tester) async {
      final platform = _platform(tester);
      const reply = '先看这个：\n\n```dsh-ui\n{"type": "text", "text": "第一行"}\n```\n\n就这样。';
      final harness = ChatHarness(
        session: 's1',
        states: {
          's1': ChatState(items: [_user(1, '画给我看'), _assistant(2, reply)], loading: false),
        },
      );
      await _pump(tester, harness);
      await tester.tap(find.byTooltip('复制'));
      await pumpFrames(tester, 2);
      expect(platform.copied, [dshUiPlainText(reply)]);
      expect(platform.copied.single, isNot(contains('{')));
      // The key shows 「已复制」 for a moment.
      await tester.pump(const Duration(seconds: 2));
    });

    Future<ChatHarness> listMenu(WidgetTester tester, String reply) async {
      final harness = ChatHarness(
        session: 's1',
        states: {
          's1': ChatState(items: [_user(1, 'next?'), _assistant(2, reply)], loading: false),
        },
      );
      await _pump(tester, harness);
      final more = find.descendant(of: find.byType(ReplyActionRow), matching: find.byTooltip('更多'));
      await tester.tap(more);
      await pumpFrames(tester);
      return harness;
    }

    testWidgets('#1360 one whole numbered option goes into the draft at the caret', (tester) async {
      final long = '详细说明这条建议的理由。' * 12;
      final harness = await listMenu(tester, '结论。\n\n下一步建议：\n1. $long\n2. 生成一份摘要');
      final field = tester.widget<TextField>(find.byType(TextField).last).controller!;
      field.value = const TextEditingValue(text: 'first\nlast', selection: TextSelection.collapsed(offset: 6));
      await tester.pump();
      expect(find.text('填入输入框'), findsOneWidget);
      expect(find.widgetWithText(SettingsTile, long), findsOneWidget);
      final choice = find.widgetWithText(SettingsTile, '生成一份摘要');
      await tester.ensureVisible(choice);
      await pumpFrames(tester);
      await tester.tap(choice);
      await pumpFrames(tester);
      expect(field.text, 'first\n生成一份摘要 last');
      expect(harness.controllers['s1']!.sent, isEmpty);
      expect(harness.controllers['s1']!.commandLines, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('#1360 a list containing a slash command only fills the draft', (tester) async {
      final harness = await listMenu(tester, 'Commands\n- /plan\n- /compact');
      final choice = find.widgetWithText(SettingsTile, '/plan');
      await tester.ensureVisible(choice);
      await pumpFrames(tester);
      await tester.tap(choice);
      await pumpFrames(tester);
      expect(_composerTexts(tester).last.trim(), '/plan');
      expect(harness.controllers['s1']!.sent, isEmpty);
      expect(harness.controllers['s1']!.commandLines, isEmpty);
    });

    testWidgets('#1360 a stale list cannot insert into another session', (tester) async {
      await listMenu(tester, 'First line.\n- Compare both\n- Try another approach');
      final choice = find.widgetWithText(SettingsTile, 'Try another approach');
      final onTap = tester.widget<SettingsTile>(choice).onTap!;
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      container.read(currentSessionProvider.notifier).select('s2');
      await pumpFrames(tester);
      onTap();
      await pumpFrames(tester);
      expect(_composerTexts(tester), everyElement(isEmpty));
    });

    for (final (name, reply) in const [
      ('numbers in prose', '第 1. 次\n第 2. 次'),
      ('indented code', '    - hello\n    - command'),
      ('unclosed code', '~~~text\n1. hello\n2. command'),
      ('non-final list', '- hello\n- command\n\nDone.'),
    ]) {
      testWidgets('#1360 no insertion rows for $name', (tester) async {
        await listMenu(tester, reply);
        expect(find.text('填入输入框'), findsNothing);
      });
    }

    testWidgets('selected advice goes to the current draft only, without sending or replacing text', (tester) async {
      final harness = ChatHarness(
        session: 's1',
        states: {
          's1': ChatState(items: [_user(1, 'next?'), _assistant(2, 'Continue')], loading: false),
        },
      );
      await _pump(tester, harness);
      tester.view.physicalSize = const Size(1500, 1688);
      await pumpFrames(tester, 3);
      final composer = tester.widget<TextField>(find.byType(TextField).last).controller!;
      composer.value = const TextEditingValue(text: 'first\nlast', selection: TextSelection.collapsed(offset: 6));
      await tester.pump();
      await tester.longPress(find.textContaining('Continue', findRichText: true).first);
      await pumpFrames(tester);
      await tester.tap(find.widgetWithText(TextSelectionToolbarTextButton, '填入输入框'));
      await pumpFrames(tester);
      expect(composer.text, 'first\nContinue last');
      expect(composer.selection.extentOffset, 'first\nContinue '.length);
      expect(harness.controllers['s1']!.sent, isEmpty);
      expect(harness.controllers['s1']!.commandLines, isEmpty);

      await tester.longPress(find.textContaining('Continue', findRichText: true).first);
      await pumpFrames(tester);
      final stale = tester
          .widget<TextSelectionToolbarTextButton>(find.widgetWithText(TextSelectionToolbarTextButton, '填入输入框'))
          .onPressed!;
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      container.read(currentSessionProvider.notifier).select('s2');
      await pumpFrames(tester);
      stale();
      await pumpFrames(tester);
      expect(composer.text, isEmpty);
    });

    testWidgets('long-press menu: copy, select text, share, branch', (tester) async {
      final platform = _platform(tester);
      final harness = ChatHarness(session: 's1', states: {'s1': _conversation()});
      await _pump(tester, harness);
      harness.controllers['s1']!.branchPoints[2] = 7;
      harness.controllers['s1']!.emit(_conversation());
      await pumpFrames(tester);

      Future<void> menu() async {
        await tester.longPress(find.textContaining('多发了一次请求', findRichText: true).first);
        await pumpFrames(tester);
        await tester.tap(find.widgetWithText(TextSelectionToolbarTextButton, '更多'));
        await pumpFrames(tester);
      }

      await menu();
      for (final label in ['复制', '选择文字', '分享', '从这里分叉']) {
        expect(find.widgetWithText(SettingsTile, label), findsOneWidget);
      }
      await tester.tap(find.widgetWithText(SettingsTile, '复制'));
      await pumpFrames(tester);
      expect(platform.copied, ['是**超时重试**多发了一次请求。']);
      expect(find.text('已复制'), findsOneWidget);

      // 分享: the share panel at this reply (its 文字 sends what the old
      // menu item did).
      await menu();
      await tester.tap(find.widgetWithText(SettingsTile, '分享'));
      await pumpFrames(tester);
      expect(find.byType(SharePanel), findsOneWidget);
      expect(
        tester.widget<SegmentedPill<ShareScope>>(find.byType(SegmentedPill<ShareScope>)).selected,
        ShareScope.reply,
      );
      expect(platform.shared, isEmpty);
      Navigator.of(tester.element(find.byType(SharePanel))).pop();
      await pumpFrames(tester);

      await menu();
      await tester.tap(find.widgetWithText(SettingsTile, '选择文字'));
      await pumpFrames(tester);
      expect(find.text('全部复制'), findsOneWidget);
      final sheet = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_SelectTextSheet');
      expect(find.descendant(of: sheet, matching: find.byType(SelectionArea)), findsOneWidget);
    });
  });

  group('prompt actions', () {
    for (final target in ['auto', 'ja']) {
      testWidgets('changing language mid-translation respects the $target target', (tester) async {
        _platform(tester);
        addTearDown(() => AppLocale.use(AppLocale.zhCN));
        final first = Completer<String>();
        final requests = <(String, String)>[];
        final harness = ChatHarness(
          session: 's1',
          states: {
            's1': ChatState(loading: false, items: [_assistant(1, 'Start here.')]),
          },
          extra: [
            cotTranslationProvider.overrideWith(
              (ref) async => CotTranslationLimits(maxTextChars: 6, provider: 'bing', targetLanguage: target),
            ),
            reasoningTranslatorProvider.overrideWithValue((text, {required limits, sessionId}) async {
              requests.add((text, limits.targetFor(reasoningUiLanguage)));
              if (requests.length == 1) return first.future;
              return 'second fragment';
            }),
          ],
        );
        await _pump(tester, harness);
        await tester.longPress(find.textContaining('Start here.', findRichText: true).first);
        await pumpFrames(tester);
        await tester.tap(find.widgetWithText(TextSelectionToolbarTextButton, '更多'));
        await pumpFrames(tester);
        await tester.tap(find.widgetWithText(SettingsTile, '翻译'));
        await pumpFrames(tester);
        expect(requests, [('Start', target == 'auto' ? 'zh' : 'ja')]);

        AppLocale.use(AppLocale.en);
        tester.element(find.byType(TranslatableMessage)).markNeedsBuild();
        await tester.pump();
        first.complete('first fragment');
        await pumpFrames(tester);
        if (target == 'auto') {
          expect(requests, hasLength(1));
          expect(find.textContaining('first fragment'), findsNothing);
        } else {
          expect(requests, [('Start', 'ja'), ('here.', 'ja')]);
          expect(find.text('first fragment second fragment'), findsOneWidget);
        }
      });
    }

    for (final prompt in [true, false]) {
      testWidgets('explicit menu translation keeps the original and retries only failed text (prompt: $prompt)', (
        tester,
      ) async {
        _platform(tester);
        final calls = <(String, String?)>[];
        var probes = 0;
        final harness = ChatHarness(
          session: 's1',
          states: {
            's1': ChatState(
              loading: false,
              items: [
                _user(1, 'How do I **test** this?'),
                _assistant(2, 'Start here.\n\n```dart\nfinal localOnly = 1;\n```\n~~~dart\nfinal hidden = 2;\n~~~'),
              ],
            ),
          },
          extra: [
            cotTranslationProvider.overrideWith((ref) async {
              probes++;
              return const CotTranslationLimits(maxTextChars: 4000, provider: 'bing', targetLanguage: 'auto');
            }),
            reasoningTranslatorProvider.overrideWithValue((text, {required limits, sessionId}) async {
              calls.add((text, sessionId));
              if (calls.length == 1) throw StateError('offline');
              return '这条消息的译文';
            }),
          ],
        );
        await _pump(tester, harness);
        expect(probes, 0);
        final original = find.textContaining(prompt ? 'How do I' : 'Start here.', findRichText: true).first;
        await tester.longPress(original);
        await pumpFrames(tester);
        await tester.tap(find.widgetWithText(TextSelectionToolbarTextButton, '更多'));
        await pumpFrames(tester);
        expect(calls, isEmpty);
        await tester.tap(find.widgetWithText(SettingsTile, '翻译'));
        await pumpFrames(tester);
        expect(find.text('翻译暂不可用'), findsOneWidget);
        await tester.tap(find.text('重试'));
        await pumpFrames(tester);
        expect(original, findsOneWidget);
        expect(find.text('这条消息的译文'), findsOneWidget);
        expect(calls, List.filled(2, (prompt ? 'How do I test this?' : 'Start here.', 's1')));
        await tester.tap(find.text('查看原文'));
        await pumpFrames(tester);
        expect(find.text('这条消息的译文'), findsNothing);
        expect(harness.controllers['s1']!.sent, isEmpty);
      });
    }

    testWidgets('auto-translation is opt-in for new completed replies in this open chat only', (tester) async {
      _platform(tester);
      final calls = <(String, String?)>[];
      final date = DateTime(2026, 10, 23, 9);
      ChatState turn(int n, String text, {String? end = 'completed'}) {
        final seq = 10 * n;
        return ChatState(
          items: [_user(seq, 'Private prompt'), _assistant(seq + 1, text)],
          turns: [
            TurnTrace(
              turn: n,
              startSeq: seq,
              start: date,
              spans: const [],
              endSeq: end == null ? null : seq + 2,
              end: end == null ? null : date.add(const Duration(seconds: 1)),
              endReason: end == null ? null : TurnEndReason(end),
            ),
          ],
          loading: false,
          running: end == null,
        );
      }

      var online = true;
      final harness = ChatHarness(
        session: 's1',
        states: {'s1': turn(1, 'First response')},
        extra: [
          activeHostProvider.overrideWith(_SelectedHost.new),
          cotTranslationProvider.overrideWith(
            (ref) async => online
                ? const CotTranslationLimits(maxTextChars: 4000, provider: 'bing', targetLanguage: 'auto')
                : null,
          ),
          reasoningTranslatorProvider.overrideWithValue((text, {required limits, sessionId}) async {
            calls.add((text, sessionId));
            return '新回复译文';
          }),
        ],
      );

      Future<void> toggle(String original, String title) async {
        await tester.longPress(find.textContaining(original, findRichText: true).first);
        await pumpFrames(tester);
        await tester.tap(find.widgetWithText(TextSelectionToolbarTextButton, '更多'));
        await pumpFrames(tester);
        final tile = find.widgetWithText(SettingsTile, title);
        expect(tile, findsOneWidget);
        await tester.ensureVisible(tile);
        await tester.tap(tile);
        await pumpFrames(tester);
      }

      await _pump(tester, harness);
      final controller = harness.controllers['s1']!;
      await toggle('First response', '自动翻译新回复');
      expect(calls, isEmpty);
      controller.emit(turn(2, 'Still generating', end: null));
      await pumpFrames(tester);
      controller.emit(turn(2, 'Interrupted answer', end: 'interrupted'));
      await pumpFrames(tester);
      controller.emit(turn(3, '这句本来就是中文'));
      await pumpFrames(tester);
      expect(calls, isEmpty);
      const response =
          'Read this answer.\n\n```dart\nprivateCode();\n```\n'
          'user(Time sampled while preparing turn 4, step 1: 2026-11-20T14:59:14+08:00) Private prompt';
      controller.emit(turn(4, response));
      await pumpFrames(tester);
      expect(calls, [('Read this answer.', 's1')]);
      expect(find.text('新回复译文'), findsOneWidget);
      expect(find.textContaining('Read this answer', findRichText: true), findsWidgets);
      await tester.tap(find.text('查看原文'));
      await pumpFrames(tester);
      controller.emit(turn(4, response));
      await pumpFrames(tester);
      expect(find.text('新回复译文'), findsNothing);
      expect(calls, hasLength(1));
      await toggle('Read this answer', '停止自动翻译');
      controller.emit(turn(5, 'Later reply'));
      await pumpFrames(tester);
      expect(calls, hasLength(1));
      await toggle('Later reply', '自动翻译新回复');
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      online = false;
      container.invalidate(cotTranslationProvider);
      controller.emit(turn(6, 'While the service is disabled'));
      await pumpFrames(tester);
      online = true;
      container.invalidate(cotTranslationProvider);
      await pumpFrames(tester);
      expect(calls, hasLength(1));
      controller.emit(
        turn(
          7,
          '<thinking>Private reasoning</thinking>\nNext reply\n'
          'user\nCurrent runtime context. This snapshot supersedes earlier runtime-context snapshots.\n'
          'Current working directory: "/private"',
        ),
      );
      await pumpFrames(tester);
      expect(calls.last, ('Next reply', 's1'));
      container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
      await pumpFrames(tester);
      controller.emit(turn(8, 'Private on a different host'));
      await pumpFrames(tester);
      expect(find.textContaining('Private on a different host', findRichText: true), findsWidgets);
      expect(calls, hasLength(2));
      expect(controller.sent, isEmpty);
    });

    testWidgets('branch before the prompt starts blank and keeps the source draft', (tester) async {
      _platform(tester);
      final harness = ChatHarness(session: 's1', states: {'s1': _conversation()});
      await _pump(tester, harness);
      await tester.enterText(find.byType(TextField), '原对话草稿');
      await tester.longPress(find.text('帮我看看测试为什么失败'));
      await pumpFrames(tester);
      await tester.tap(find.widgetWithText(TextSelectionToolbarTextButton, '更多'));
      await pumpFrames(tester);
      await tester.tap(find.widgetWithText(SettingsTile, '从这条消息之前分叉'));
      await pumpFrames(tester);
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      expect(harness.controllers['s1']!.edited, [1]);
      expect(container.read(currentSessionProvider), 'fork-session');
      expect(container.read(draftStoreProvider).drafts['s1']!.text, '原对话草稿');
      expect(_composerTexts(tester), isNot(contains('帮我看看测试为什么失败')));
      expect(harness.controllers['fork-session']!.sent, isEmpty);
    });

    testWidgets('long press offers edit and resend directly, with the original draft preserved', (tester) async {
      _platform(tester);
      final harness = ChatHarness(session: 's1', states: {'s1': _conversation()});
      await _pump(tester, harness);
      await tester.enterText(find.byType(TextField), '原对话草稿');
      await tester.longPress(find.text('帮我看看测试为什么失败'));
      await pumpFrames(tester);
      final edit = find.widgetWithText(TextSelectionToolbarTextButton, '编辑后重发').hitTestable();
      expect(edit, findsOneWidget);
      await tester.tap(edit);
      await pumpFrames(tester);

      expect(harness.controllers['s1']!.edited, [1]);
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      expect(container.read(currentSessionProvider), 'fork-session');
      expect(container.read(draftStoreProvider).drafts['s1']!.text, '原对话草稿');
      expect(_composerTexts(tester), contains('帮我看看测试为什么失败'));
      expect(harness.controllers['fork-session']!.sent, isEmpty);
      expect(find.text('正在编辑，发送后保留为新版本'), findsOneWidget);
    });

    testWidgets('a failed fork stays put', (tester) async {
      _platform(tester);
      final harness = ChatHarness(session: 's1', states: {'s1': _conversation()});
      await _pump(tester, harness);
      harness.controllers['s1']!.forkOutcome = null;
      await tester.longPress(find.text('帮我看看测试为什么失败'));
      await pumpFrames(tester);
      await tester.tap(find.widgetWithText(TextSelectionToolbarTextButton, '更多'));
      await pumpFrames(tester);
      for (final label in ['复制', '选择文字', '编辑后重发']) {
        expect(find.widgetWithText(SettingsTile, label), findsOneWidget);
      }
      expect(find.widgetWithText(SettingsTile, '分享'), findsNothing);
      await tester.tap(find.widgetWithText(SettingsTile, '编辑后重发'));
      await pumpFrames(tester);
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      expect(container.read(currentSessionProvider), 's1');
      expect(_composerTexts(tester), isNot(contains('帮我看看测试为什么失败')));
    });

    testWidgets('a queued message offers copy and select only', (tester) async {
      final platform = _platform(tester);
      final harness = ChatHarness(
        session: 's1',
        states: {
          's1': ChatState(
            loading: false,
            running: true,
            pending: [
              PendingPrompt(requestId: 'r1', text: '再看看依赖', time: DateTime(2026, 10, 23, 9), mode: SendMode.queue),
            ],
          ),
        },
      );
      await _pump(tester, harness);
      await tester.longPress(find.text('再看看依赖'));
      await pumpFrames(tester);
      expect(find.widgetWithText(TextSelectionToolbarTextButton, '编辑后重发'), findsNothing);
      await tester.tap(find.widgetWithText(TextSelectionToolbarTextButton, '更多'));
      await pumpFrames(tester);
      expect(find.widgetWithText(SettingsTile, '编辑后重发'), findsNothing);
      expect(find.widgetWithText(SettingsTile, '从这条消息之前分叉'), findsNothing);
      await tester.tap(find.widgetWithText(SettingsTile, '复制'));
      await pumpFrames(tester);
      expect(platform.copied, ['再看看依赖']);
    });
  });
}

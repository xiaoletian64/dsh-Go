import 'package:dsh_app/plugins/native/native_model.dart';
import 'package:dsh_app/plugins/native/native_state.dart';
import 'package:dsh_app/state/agents_state.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_app/ui/chat/dock/dock_stack.dart';
import 'package:dsh_app/ui/chat/dock/question_bar.dart';
import 'package:dsh_app/ui/chat/run_info.dart';
import 'package:dsh_app/ui/chat/widgets/activity_strip.dart';
import 'package:dsh_app/ui/chat/widgets/whale_tail.dart';
import 'package:dsh_app/ui/plugins/native/composer_strip.dart';
import 'package:dsh_app/ui/plugins/native/native_panel.dart';
import 'package:dsh_app/ui/session/conversation_panel.dart';
import 'package:dsh_app/ui/shell/drawer/drawer_destination.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../chat/support/harness.dart';
import 'support.dart';

class _Plugins extends ConversationPaneController {
  @override
  String build() => ConversationPanel.plugins;
}

void main() {
  setUpAll(() async {
    await loadTestFonts();
    await WhaleSprites.load();
  });
  setUp(() => SharedPreferences.setMockInitialValues({}));

  const running = ChatState(loading: false, running: true);
  const idle = ChatState(loading: false);
  final panel = find.byType(ConversationPanel);
  final lines = find.descendant(of: panel, matching: find.byType(ComposerStrip));

  Future<(ChatHarness, ValueNotifier<String>)> open(
    WidgetTester t,
    FakeBridge bridge, {
    ValueChanged<DrawerDestination>? onOpen,
  }) async {
    final session = ValueNotifier('s1');
    addTearDown(session.dispose);
    final harness = ChatHarness(
      session: 's1',
      states: const {'s1': running, 's2': running},
      extra: [...nativeOverrides(bridge), conversationPaneProvider.overrideWith(_Plugins.new)],
    );
    await t.pumpWidget(
      testApp(
        Scaffold(
          body: ValueListenableBuilder(
            valueListenable: session,
            builder: (context, id, _) => Consumer(
              builder: (context, ref, _) => Column(
                children: [
                  Expanded(
                    child: ConversationPanel(sessionId: id, onOpen: onOpen ?? (_) {}),
                  ),
                  ComposerStripSlot(sessionId: id, visible: !ref.watch(chatProvider(id)).running),
                ],
              ),
            ),
          ),
        ),
        overrides: harness.overrides,
      ),
    );
    await pumpFrames(t);
    return (harness, session);
  }

  void push(FakeBridge bridge, String id, String text) {
    bridge.socket.push({
      't': 'data',
      'sub': bridge.socket.subOf(id)!['sub'],
      'rev': '1',
      'data': {'text': text},
    });
  }

  Future<(ChatHarness, FakeBridge)> openDock(WidgetTester t, {bool readOnly = false}) async {
    usePhoneView(t);
    mockClipboard(t);
    final bridge = FakeBridge(
      contributions([
        plugin(
          'quota',
          strip: [
            {'id': 'balance', 'live': true},
          ],
        ),
      ]),
    );
    final harness = ChatHarness(
      session: 's1',
      states: const {'s1': idle},
      extra: [
        ...nativeOverrides(bridge),
        if (readOnly)
          subagentParentProvider('s1').overrideWithValue(
            const SubagentParent(
              address: SubagentAddress(parentSessionId: 'p', childSessionId: 's1', mode: SubagentMode.oneShot),
              label: 'Child',
              parentTitle: 'Parent',
            ),
          ),
      ],
    );
    await t.pumpWidget(testApp(const ChatScreen(), overrides: harness.overrides));
    await pumpFrames(t, 9);
    if (!readOnly) {
      push(bridge, 'balance', 'Quota');
      await pumpFrames(t);
    }
    return (harness, bridge);
  }

  testWidgets('reply dock keeps a plugin card behind activity and questions with the draft intact', (t) async {
    final (harness, bridge) = await openDock(t);
    final line = find.byType(ComposerStripSlot);
    final deck = find.byType(DockStack);
    final activity = find.byType(ActivityStripSlot);
    final field = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));
    expect(find.text('Quota'), findsOneWidget);
    await t.enterText(field, 'Draft for later');
    await t.pump();
    final controller = harness.controllers['s1']!;
    controller.emit(running);
    await pumpFrames(t, 9);
    expect(t.getSize(line).height, greaterThan(0));
    expect(t.getTopLeft(activity).dy, greaterThan(t.getTopLeft(line).dy));
    await t.drag(deck, const Offset(0, 60));
    await pumpFrames(t, 9);
    expect(t.getTopLeft(line).dy, greaterThan(t.getTopLeft(activity).dy));
    expect(t.widget<EditableText>(field).focusNode.hasFocus, isTrue);
    expect(t.widget<EditableText>(field).controller.text, 'Draft for later');

    ChatState waitFor(String text) => ChatState(
      loading: false,
      running: true,
      questions: [
        UserQuestionRequest(
          eventId: 'q',
          sessionId: 's1',
          questions: [UserQuestion(id: 'note', question: text)],
        ),
      ],
    );
    controller.emit(waitFor('Which item?'));
    await pumpFrames(t, 9);
    final waiting = find.byWidgetPredicate((w) => w is QuestionDockSlot && w.waiting);
    expect(t.getTopLeft(waiting).dy, greaterThan(t.getTopLeft(line).dy));
    expect(activity, findsNothing);
    await t.drag(deck, const Offset(0, 60));
    await pumpFrames(t, 9);
    controller.emit(waitFor('Which item to keep?'));
    await pumpFrames(t, 9);
    expect(t.getTopLeft(line).dy, greaterThan(t.getTopLeft(waiting).dy));
    controller.emit(idle);
    await pumpFrames(t, 9);
    expect(t.getSize(line).height, greaterThan(0));
    expect(t.widget<EditableText>(field).controller.text, 'Draft for later');
    expect(bridge.socket.sent.where((m) => m['t'] == 'sub' && m['id'] == 'balance'), hasLength(1));
  });

  testWidgets('reply dock prioritizes a new approval, then returns to the pending question', (t) async {
    final (harness, _) = await openDock(t);
    final controller = harness.controllers['s1']!;
    const approval = ApprovalRequest(eventId: 'a', sessionId: 's1', toolName: 'read');
    const question = UserQuestionRequest(
      eventId: 'q',
      sessionId: 's1',
      questions: [UserQuestion(id: 'note', question: 'Which item?')],
    );
    controller.emit(running);
    await pumpFrames(t, 9);
    final deck = find.byType(DockStack);
    final plugin = find.byType(ComposerStripSlot);
    await t.drag(deck, const Offset(0, 60));
    await pumpFrames(t, 9);
    controller.emit(const ChatState(loading: false, running: true, approvals: [approval], questions: [question]));
    await pumpFrames(t, 9);
    expect(t.widget<ActivityStrip>(find.byType(ActivityStrip)).activity.kind, ActivityKind.approval);
    expect(t.getTopLeft(find.byType(ActivityStripSlot)).dy, greaterThan(t.getTopLeft(plugin).dy));
    await t.drag(deck, const Offset(0, 60));
    await pumpFrames(t, 9);
    controller.emit(const ChatState(loading: false, running: true, questions: [question]));
    await pumpFrames(t, 9);
    final waiting = find.byWidgetPredicate((w) => w is QuestionDockSlot && w.waiting);
    expect(t.getTopLeft(waiting).dy, greaterThan(t.getTopLeft(plugin).dy));
  });

  testWidgets('reply dock omits composer strips in read-only child sessions', (t) async {
    final (harness, bridge) = await openDock(t, readOnly: true);
    harness.controllers['s1']!.emit(running);
    await pumpFrames(t, 9);
    expect(find.byType(ComposerStripSlot), findsNothing);
    expect(bridge.sockets.where((socket) => socket.subOf('balance') != null), isEmpty);
  });

  testWidgets('a short empty plugin pane can scroll to its action', (t) async {
    await t.binding.setSurfaceSize(const Size(420, 254));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final opened = <DrawerDestination>[];
    await open(t, FakeBridge(contributions([])), onOpen: opened.add);
    final button = find.byKey(const ValueKey('pane-find-plugins'));
    await t.ensureVisible(button);
    await pumpFrames(t);
    await t.tap(button);
    expect(opened, [DrawerDestination.plugins]);
  });

  testWidgets('static status lines do not consume a live slot or disappear after the fourth plugin', (t) async {
    await t.binding.setSurfaceSize(const Size(420, 254));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final bridge = FakeBridge(
      contributions([
        plugin(
          'first',
          strip: [
            {'id': 'intro', 'text': 'Start', 'live': false},
          ],
        ),
        for (var i = 1; i <= 5; i++)
          plugin(
            'live$i',
            strip: [
              {'id': 'line$i', 'text': 'Fallback $i', 'live': true},
            ],
          ),
        plugin(
          'last',
          strip: [
            {'id': 'end', 'text': 'End', 'live': false},
          ],
        ),
      ]),
    );
    await open(t, bridge);
    expect(bridge.socket.sent.where((m) => m['t'] == 'sub').map((m) => m['id']), ['line1', 'line2', 'line3', 'line4']);
    push(bridge, 'line4', 'Fourth live balance');
    await pumpFrames(t);
    Iterable<String> labels() => t.widgetList<ComposerStrip>(lines).map((s) => s.text);
    expect(labels().first, 'Start');
    final pane = find.byType(ComposerStripPane);
    await t.drag(pane, const Offset(0, -220));
    await pumpFrames(t, 24);
    expect(labels(), containsAllInOrder(['Fourth live balance', 'Fallback 5', 'End']));
    expect(t.getBottomRight(lines.last).dy, lessThanOrEqualTo(t.getBottomRight(pane).dy));
    expect(bridge.socket.sent.where((m) => m['t'] == 'sub'), hasLength(4));

    final scope = ProviderScope.containerOf(t.element(panel), listen: false);
    final retired = bridge.socket.subOf('line1')!['sub'];
    bridge.raw = contributions([
      for (var i = 2; i <= 5; i++)
        plugin(
          'live$i',
          strip: [
            {'id': 'line$i', 'text': 'Fallback $i', 'live': true},
          ],
        ),
    ]);
    scope.invalidate(nativeRawContributionsProvider);
    await pumpFrames(t, 16);
    expect(bridge.socket.sent.where((m) => m['t'] == 'unsub' && m['sub'] == retired), hasLength(1));
    expect(bridge.socket.sent.where((m) => m['t'] == 'sub' && m['id'] == 'line5'), hasLength(1));
    push(bridge, 'line5', 'New live balance');
    await pumpFrames(t);
    expect(t.widgetList<ComposerStrip>(lines).last.text, 'New live balance');
  });

  testWidgets('during a reply, the plugins pane reuses the composer feed and its tap within that session', (t) async {
    final bridge = FakeBridge(
      contributions([
        plugin(
          'workflow',
          strip: [
            {'id': 'nodes', 'live': true, 'tappable': true},
          ],
        ),
      ]),
    );
    final (harness, session) = await open(t, bridge);
    expect(find.byKey(const ValueKey('pane-find-plugins')), findsOneWidget);
    push(bridge, 'nodes', 'First workflow');
    await pumpFrames(t);
    expect(t.widget<ComposerStrip>(lines).text, 'First workflow');
    expect(bridge.socket.sent.where((m) => m['t'] == 'sub' && m['id'] == 'nodes'), hasLength(1));
    await t.tap(lines);
    await pumpFrames(t);
    expect(bridge.invocations.single.scope, const DshGoScope(sessionId: 's1'));
    expect(bridge.invocations.single.surface, 'composer.strip');

    harness.controllers['s1']!.emit(idle);
    await pumpFrames(t);
    expect(lines, findsNothing);
    expect(find.text('First workflow'), findsOneWidget);
    harness.controllers['s1']!.emit(running);
    await pumpFrames(t);
    expect(lines, findsOneWidget);
    expect(bridge.socket.sent.where((m) => m['t'] == 'sub' && m['id'] == 'nodes'), hasLength(1));
    session.value = 's2';
    await t.pump();
    expect(lines, findsNothing);
    await pumpFrames(t);
    expect(bridge.socket.subOf('nodes')!['scope'], {'sessionId': 's2'});
    push(bridge, 'nodes', 'Second workflow');
    await pumpFrames(t);
    expect(t.widget<ComposerStrip>(lines).text, 'Second workflow');
    await t.tap(lines);
    await pumpFrames(t);
    expect(bridge.invocations.last.scope, const DshGoScope(sessionId: 's2'));

    final container = ProviderScope.containerOf(t.element(panel));
    await container
        .read(nativeSurfacePrefsProvider.notifier)
        .set(HostRef.local, 'workflow', NativeSurface.composerStrip, false);
    await pumpFrames(t);
    expect(lines, findsNothing);
    expect(find.byKey(const ValueKey('pane-find-plugins')), findsOneWidget);
  });

  testWidgets('a status line still opens its declared panel from the running conversation', (t) async {
    final bridge = FakeBridge(contributions([usagePlugin()]));
    bridge.views['dsh-go-example-usage/usage'] = const DshGoView(
      pkg: 'dsh-go-example-usage',
      id: 'usage',
      title: '用量',
      view: {'type': 'metric', 'label': '本对话', 'value': '¥0.42'},
    );
    await open(t, bridge);
    final editor = t.element(find.byType(NativePanelView));
    push(bridge, 'cost', '本对话 ¥0.42');
    await pumpFrames(t);
    expect(t.element(find.byType(NativePanelView)), same(editor), reason: 'the active panel keeps its form state');
    await t.tap(find.text('状态条'));
    await pumpFrames(t);
    await t.tap(lines);
    await pumpFrames(t);
    expect(t.widget<NativePanelPage>(find.byType(NativePanelPage)).sessionId, 's1');
    expect(bridge.invocations, isEmpty);
  });
}

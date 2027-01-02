// 对话详情: entry from the chat header, tab switching, the changes and files
// tabs, and goldens (light + dark) of every tab over the synthetic timed
// session (test/chat/support/run_info_fixture.dart). Regenerate with
// `flutter test --update-goldens test/session/session_detail_test.dart`.

import 'dart:async';

import 'package:dsh_app/state/adaptive_layout_state.dart' show SessionDetailTabController, sessionDetailTabProvider;
import 'package:dsh_app/state/chat_reveal.dart';
import 'package:dsh_app/state/chat_state.dart' show ChatState;
import 'package:dsh_app/state/features_state.dart' show jobsProvider;
import 'package:dsh_app/state/hosts_state.dart' show HostRef, activeHostProvider;
import 'package:dsh_app/state/session_detail_state.dart';
import 'package:dsh_app/state/usage_state.dart';
import 'package:dsh_app/state/workspace_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/diff_page.dart';
import 'package:dsh_app/ui/chat/empty_state.dart';
import 'package:dsh_app/ui/chat/trajectory_sheet.dart' show TrajectoryList;
import 'package:dsh_app/ui/chat/widgets/live_clock.dart';
import 'package:dsh_app/ui/session/session_detail_page.dart';
import 'package:dsh_app/ui/session/trajectory_search.dart';
import 'package:dsh_app/ui/session/workspace_files.dart';
import 'package:dsh_client/dsh_client.dart' show AssistantChatItem, FileAttachment, JobInfo, TurnTrace, UserChatItem;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show ProviderScope;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';
import '../chat/support/run_info_fixture.dart';
import '../files/support/memory_workspace.dart';

/// Serves fixed projections instead of watching the Host.
class FakePanels extends SessionPanelsController {
  FakePanels(super.sessionId, this.panels);
  final SessionPanels panels;

  @override
  SessionPanels build() => panels;
}

/// An in-memory workspace (test/files/support/memory_workspace.dart).
class FakeWorkspaceFiles extends MemoryWorkspace {
  FakeWorkspaceFiles()
    : super(
        files: {
          'README.md':
              '# Login demo\n\nA tiny Flutter login demo.\n\n## Run\n\n'
              'flutter pub get\nflutter run',
          '.gitignore': 'build/\n',
          'pubspec.yaml': 'name: login_demo\n',
        },
        folders: {'app/lib', 'test'},
        // Another year: the row shows a date, whatever day the test runs.
        modified: DateTime(2024, 3, 2, 10),
      );

  /// Folders listed, in order ('' = the workspace root).
  List<String> get requested => [
    for (final call in calls)
      if (call.startsWith('list ')) call.substring(5),
  ];
}

const _usage = SessionUsage(
  uncachedInput: 10446,
  cacheRead: 126208,
  output: 2532,
  pressureTokens: 21800,
  contextWindow: 1000000,
  systemTokens: 1467,
  toolsTokens: 5157,
  messageTokens: 15176,
  turns: 2,
);

const _goal = SessionGoal(objective: '修好登录的重复提交,并让测试覆盖连点', phase: 'active', roundsStarted: 2, maxRounds: 8);

late FakeWorkspaceFiles _files;

/// 后台 left selected on another chat.
class _RememberedJobs extends SessionDetailTabController {
  @override
  SessionTab build() => SessionTab.jobs;
}

List<Override> _overrides(ChatHarness harness, {SessionPanels? panels}) => [
  ...harness.overrides,
  sessionPanelsProvider.overrideWith2((id) => FakePanels(id, panels ?? SessionPanels.empty)),
  workspaceSourceProvider.overrideWith((ref, id) => _files),
  workspaceRootProvider.overrideWith((ref, id) => null),
];

Future<void> _pumpPage(
  WidgetTester tester, {
  bool finished = false,
  SessionTab tab = SessionTab.trajectory,
  Brightness brightness = Brightness.light,
  SessionPanels? panels,
}) async {
  usePhoneView(tester);
  mockClipboard(tester);
  final harness = ChatHarness(
    session: 's1',
    states: {'s1': runInfoState(finished: finished)},
    usage: const {'s1': _usage},
  );
  await tester.pumpWidget(
    testApp(
      SessionDetailPage(sessionId: 's1', initialTab: tab),
      brightness: brightness,
      overrides: _overrides(harness, panels: panels),
    ),
  );
  await pumpFrames(tester, 6);
}

void main() {
  setUpAll(() async {
    await loadTestFonts();
    chatClock = () => DateTime(2026, 10, 23, 15, 20);
  });

  setUp(() {
    _files = FakeWorkspaceFiles();
    runClock = () => runInfoTestDispatched.add(const Duration(milliseconds: 12300));
  });

  tearDown(() => runClock = DateTime.now);

  group('behaviour', () {
    testWidgets('the header title opens the page; segments switch tabs', (tester) async {
      usePhoneView(tester);
      final harness = ChatHarness(session: 's1', states: {'s1': runInfoState()}, usage: const {'s1': _usage});
      await tester.pumpWidget(testApp(const ChatScreen(), overrides: _overrides(harness)));
      await pumpFrames(tester, 6);
      await tester.tap(find.text('修复登录重复提交'));
      await pumpFrames(tester, 8);
      expect(find.byType(SessionDetailPage), findsOneWidget);
      // The hero: rounds and the figures.
      expect(find.text('共 2 轮 · 进行中'), findsOneWidget);
      expect(find.text('改动文件'), findsOneWidget);
      // No subagent was ever called: no such tab.
      expect(find.text('子代理'), findsNothing);
      // Newest turn first and open; the older one is collapsed.
      expect(find.text('第 2 轮'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('第 1 轮'),
        200,
        scrollable: find.descendant(of: find.byType(TrajectoryTab), matching: find.byType(Scrollable)).first,
      );
      expect(find.text('第 1 轮'), findsOneWidget);
      expect(find.text('进行中'), findsOneWidget);

      await tester.tap(find.text('进度'));
      await pumpFrames(tester, 8);
      expect(find.text('跑一遍测试确认'), findsOneWidget);
      expect(find.text('4/5'), findsOneWidget);

      // A screen reader's tap switches too (#157).
      final semantics = tester.ensureSemantics();
      tester.semantics.tap(find.semantics.byLabel('轨迹'));
      await pumpFrames(tester, 8);
      expect(find.text('第 2 轮'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('a turn tapped in 轨迹: the page steps back, the chat lands on its prompt', (tester) async {
      usePhoneView(tester);
      final harness = ChatHarness(
        session: 's1',
        states: {'s1': runInfoState(finished: true)},
        usage: const {'s1': _usage},
      );
      await tester.pumpWidget(testApp(const ChatScreen(), overrides: _overrides(harness)));
      await pumpFrames(tester, 6);
      final first = harness.controllers['s1']!.state.items.whereType<UserChatItem>().first;
      await tester.tap(find.text('修复登录重复提交'));
      await pumpFrames(tester, 8);
      await tester.scrollUntilVisible(
        find.text('第 1 轮'),
        200,
        scrollable: find.descendant(of: find.byType(TrajectoryTab), matching: find.byType(Scrollable)).first,
      );

      await tester.tap(find.text('第 1 轮'));
      await pumpFrames(tester, 10);

      expect(find.byType(SessionDetailPage), findsNothing);
      final prompt = find.textContaining(first.text.trim().split('\n').first);
      expect(prompt.hitTestable(), findsWidgets);
    });

    testWidgets('trajectory accepts a turn number and rejects a missing turn', (tester) async {
      usePhoneView(tester);
      final t = DateTime(2026, 4, 2);
      final state = ChatState(
        loading: false,
        items: [
          for (final i in [96, 150])
            UserChatItem(seq: i * 3 + 2, time: t, text: 'test $i', images: const [], files: const []),
        ],
        turns: [
          for (final i in [96, 150])
            TurnTrace(turn: i, startSeq: i * 3 + 1, endSeq: i * 3 + 3, start: t, end: t, spans: const []),
        ],
      );
      final harness = ChatHarness(session: 's1', states: {'s1': state});
      await tester.pumpWidget(
        testApp(
          const Scaffold(body: TrajectoryTab(sessionId: 's1')),
          overrides: _overrides(harness),
        ),
      );
      await pumpFrames(tester, 6);
      final container = ProviderScope.containerOf(tester.element(find.byType(TrajectoryTab)));
      await tester.tap(find.text('按轮次跳转'));
      await pumpFrames(tester);
      await tester.enterText(find.byType(TextField), '97');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpFrames(tester);
      expect(find.text('没有找到这一轮的提问'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '96');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpFrames(tester);
      expect(container.read(chatRevealProvider)?.promptSeq, 290);
      expect(container.read(chatRevealProvider)?.toTurn, isTrue);
    });

    testWidgets('#4429 the question index includes follow-ups in the same turn and file-only prompts', (tester) async {
      usePhoneView(tester);
      final t = DateTime(2026, 4, 2);
      final state = ChatState(
        loading: false,
        hasMoreHistory: true,
        items: [
          UserChatItem(seq: 1, time: t, text: '第一问', images: const [], files: const []),
          AssistantChatItem(id: 'a2', seq: 2, time: t, text: '回答', reasoning: ''),
          UserChatItem(seq: 3, time: t, text: '继续提问', images: const [], files: const []),
          UserChatItem(
            seq: 5,
            time: t,
            text: '',
            images: const [],
            files: const [FileAttachment(name: 'notes.md')],
          ),
        ],
        turns: [
          TurnTrace(turn: 17, startSeq: 0, endSeq: 3, start: t, end: t, spans: const []),
          TurnTrace(turn: 18, startSeq: 4, endSeq: 6, start: t, end: t, spans: const []),
        ],
      );
      final harness = ChatHarness(session: 's1', states: {'s1': state});
      await tester.pumpWidget(
        testApp(
          const Scaffold(body: TrajectoryTab(sessionId: 's1')),
          overrides: _overrides(harness),
        ),
      );
      await pumpFrames(tester, 6);
      final container = ProviderScope.containerOf(tester.element(find.byType(TrajectoryTab)));
      await tester.tap(find.text('提问目录'));
      await tester.pumpAndSettle();
      expect(find.text('第一问'), findsOneWidget);
      expect(find.text('回答'), findsNothing);
      expect(find.text('notes.md'), findsOneWidget);
      expect(find.textContaining('第 17 轮'), findsNWidgets(2));
      expect(find.textContaining('第 18 轮'), findsOneWidget);
      await tester.tap(find.text('加载更早的轮次'));
      await tester.pumpAndSettle();
      expect(harness.controllers['s1']!.loadOlderCalls, 1);
      await tester.enterText(find.byType(TextField), '继续');
      await tester.pumpAndSettle();
      expect(find.text('第一问'), findsNothing);
      await tester.tap(find.text('继续提问'));
      await tester.pumpAndSettle();
      expect(container.read(chatRevealProvider)?.promptSeq, 3);
      expect(container.read(chatRevealProvider)?.toTurn, isTrue);
    });

    testWidgets('trajectory filters loaded text by local date and jumps to the exact reply', (tester) async {
      usePhoneView(tester);
      final t = DateTime(2026, 4, 2);
      final state = ChatState(
        loading: false,
        hasMoreHistory: true,
        items: [
          UserChatItem(seq: 1, time: t.subtract(const Duration(minutes: 1)).toUtc(), text: 'Blue 灯 之前', images: const [], files: const []),
          AssistantChatItem(id: 'a2', seq: 2, time: t.toUtc(), text: 'ＢＬＵＥ 灯 零点', reasoning: '隐含内容'),
          UserChatItem(seq: 3, time: DateTime(2026, 4, 3, 23, 59).toUtc(), text: '灯 Blue 晚上', images: const [], files: const []),
          AssistantChatItem(id: 'a4', seq: 4, time: DateTime(2026, 4, 4).toUtc(), text: 'Blue 灯 之后', reasoning: ''),
          AssistantChatItem(id: 'draft', time: t, streaming: true, text: 'Blue 灯 草稿', reasoning: ''),
        ],
        turns: [TurnTrace(turn: 1, startSeq: 0, endSeq: 5, start: t, end: t, spans: const [])],
      );
      final harness = ChatHarness(session: 's1', states: {'s1': state});
      await tester.pumpWidget(testApp(const Scaffold(body: TrajectoryTab(sessionId: 's1')), overrides: _overrides(harness)));
      await pumpFrames(tester, 6);
      final container = ProviderScope.containerOf(tester.element(find.byType(TrajectoryTab)));
      await tester.tap(find.byTooltip('查找已加载的消息'));
      await tester.pumpAndSettle();
      final material = MaterialLocalizations.of(tester.element(find.byType(TrajectorySearch)));
      expect(find.text('Blue 灯 草稿'), findsNothing);
      await tester.enterText(find.byType(TextField), '隐含内容');
      await tester.pumpAndSettle();
      expect(find.text('已加载的提问和回复中没有匹配项。'), findsOneWidget);
      await tester.tap(find.text('加载更早的轮次'));
      await tester.pumpAndSettle();
      expect(harness.controllers['s1']!.loadOlderCalls, 1);
      await tester.enterText(find.byType(TextField), 'blue 灯');
      await tester.pumpAndSettle();
      expect(find.text('Blue 灯 之前'), findsOneWidget);
      expect(find.text('Blue 灯 之后'), findsOneWidget);
      await tester.tap(find.byTooltip(material.dateRangePickerHelpText));
      await tester.pumpAndSettle();
      await tester.tap(find.text('2'));
      await tester.pump();
      await tester.tap(find.text('3'));
      await tester.pump();
      await tester.tap(find.text(material.saveButtonLabel));
      await tester.pumpAndSettle();
      expect(find.text('Blue 灯 之前'), findsNothing);
      expect(find.text('Blue 灯 之后'), findsNothing);
      expect(find.text('灯 Blue 晚上'), findsOneWidget);
      await tester.tap(find.text('ＢＬＵＥ 灯 零点'));
      await tester.pumpAndSettle();
      expect(container.read(chatRevealProvider)?.messageId, 'a2');
      expect(container.read(chatRevealProvider)?.toTurn, isTrue);
    });

    testWidgets('an open trajectory search never displays another host with the same session id', (tester) async {
      usePhoneView(tester);
      final t = DateTime(2026, 4, 1);
      final state = ChatState(
        loading: false,
        items: [UserChatItem(seq: 1, time: t, text: '旧主机', images: const [], files: const [])],
        turns: [TurnTrace(turn: 1, startSeq: 0, endSeq: 2, start: t, end: t, spans: const [])],
      );
      final harness = ChatHarness(session: 's1', states: {'s1': state});
      await tester.pumpWidget(testApp(const Scaffold(body: TrajectoryTab(sessionId: 's1')), overrides: _overrides(harness)));
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(tester.element(find.byType(TrajectoryTab)));
      await tester.tap(find.byTooltip('查找已加载的消息'));
      await tester.pumpAndSettle();
      expect(find.text('旧主机'), findsOneWidget);
      container.read(activeHostProvider.notifier).select(const HostRef.ssh('another'));
      harness.controllers['s1']!.emit(ChatState(
        loading: false,
        items: [UserChatItem(seq: 1, time: t, text: '新主机', images: const [], files: const [])],
      ));
      await tester.pumpAndSettle();
      expect(find.text('新主机'), findsNothing);
      expect(find.text('旧主机'), findsNothing);
      expect(container.read(chatRevealProvider), isNull);
    });

    testWidgets('trajectory calendar jumps to the first loaded prompt on a chosen local day', (tester) async {
      usePhoneView(tester);
      final times = [DateTime(2026, 4, 2, 0, 1), DateTime(2026, 4, 2, 23), DateTime(2026, 4, 5)];
      final state = ChatState(
        loading: false,
        items: [
          for (final (i, t) in times.indexed)
            UserChatItem(seq: i * 3 + 2, time: t.toUtc(), text: 'test $i', images: const [], files: const []),
        ],
        turns: [
          for (final (i, t) in times.indexed)
            TurnTrace(turn: i + 1, startSeq: i * 3 + 1, endSeq: i * 3 + 3, start: t, end: t, spans: const []),
        ],
      );
      final harness = ChatHarness(session: 's1', states: {'s1': state});
      await tester.pumpWidget(
        testApp(const Scaffold(body: TrajectoryTab(sessionId: 's1')), overrides: _overrides(harness)),
      );
      await pumpFrames(tester, 6);
      final container = ProviderScope.containerOf(tester.element(find.byType(TrajectoryTab)));
      await tester.tap(find.text('按日期跳转到已加载的轮次'));
      await pumpFrames(tester, 8);
      final picker = tester.widget<CalendarDatePicker>(find.byType(CalendarDatePicker));
      expect(picker.selectableDayPredicate!(DateTime(2026, 4, 3)), isFalse);
      expect(container.read(chatRevealProvider), isNull);
      await tester.tap(find.text('2'));
      final ok = MaterialLocalizations.of(tester.element(find.byType(CalendarDatePicker))).okButtonLabel;
      await tester.tap(find.text(ok));
      await pumpFrames(tester, 8);
      expect(container.read(chatRevealProvider)?.promptSeq, 2);
      expect(container.read(chatRevealProvider)?.toTurn, isTrue);
    });

    testWidgets('a turn card\'s chevron strip opens its steps instead', (tester) async {
      await _pumpPage(tester, finished: true);
      final collapsed = find.text('第 1 轮');
      await tester.scrollUntilVisible(
        collapsed,
        200,
        scrollable: find.descendant(of: find.byType(TrajectoryTab), matching: find.byType(Scrollable)).first,
      );
      // Finished turns start folded.
      final steps = find.byType(TrajectoryList);
      final open = tester.widgetList(steps).length;
      final card = tester.getRect(find.ancestor(of: collapsed, matching: find.byType(Material)).first);

      await tester.tapAt(Offset(card.right - 20, card.top + 20));
      await pumpFrames(tester, 6);

      expect(tester.widgetList(steps).length, open + 1, reason: 'its steps open');
      final container = ProviderScope.containerOf(tester.element(find.byType(SessionDetailPage)));
      expect(container.read(chatRevealProvider), isNull, reason: 'not a trip to the chat');
    });

    testWidgets('后台 comes with the first background job, its count in the head', (tester) async {
      usePhoneView(tester);
      mockClipboard(tester);
      final jobs = StreamController<List<JobInfo>>();
      addTearDown(jobs.close);
      final harness = ChatHarness(session: 's1', states: {'s1': runInfoState()}, usage: const {'s1': _usage});
      await tester.pumpWidget(
        testApp(
          const SessionDetailPage(sessionId: 's1'),
          overrides: [..._overrides(harness), jobsProvider.overrideWith((ref, id) => jobs.stream)],
        ),
      );
      await pumpFrames(tester, 6);
      expect(find.text('后台'), findsNothing);
      jobs.add([const JobInfo(id: 'j1', kind: 'bash', label: 'npm run dev', status: 'running')]);
      await pumpFrames(tester, 6);
      expect(find.text('后台任务'), findsOneWidget, reason: 'the head counts the running job');
      await tester.tap(find.text('后台'));
      await pumpFrames(tester, 8);
      expect(find.byType(JobsTab), findsOneWidget);
      expect(find.text('npm run dev'), findsOneWidget);
    });

    testWidgets('a 后台 remembered from another chat does not carry into one without jobs', (tester) async {
      usePhoneView(tester);
      mockClipboard(tester);
      final harness = ChatHarness(session: 's1', states: {'s1': runInfoState()}, usage: const {'s1': _usage});
      await tester.pumpWidget(
        testApp(
          const SessionDetailPage(sessionId: 's1', mode: SessionDetailMode.sheet),
          overrides: [..._overrides(harness), sessionDetailTabProvider.overrideWith(_RememberedJobs.new)],
        ),
      );
      await pumpFrames(tester, 6);
      expect(find.text('后台'), findsNothing);
      expect(find.byType(TrajectoryTab), findsOneWidget);
    });

    testWidgets('changes: one row per file across turns → change page', (tester) async {
      await _pumpPage(tester, tab: SessionTab.changes);
      expect(find.text('改动了 3 个文件'), findsOneWidget);
      expect(find.textContaining('第 2 轮'), findsOneWidget);
      await tester.tap(find.text('README.md'));
      await pumpFrames(tester, 8);
      expect(find.byType(ChangeDiffPage), findsOneWidget);
      expect(find.text('对话改动'), findsOneWidget);
    });

    testWidgets('files: browse into a folder, preview a file', (tester) async {
      await _pumpPage(tester, tab: SessionTab.files);
      expect(find.text('pubspec.yaml'), findsOneWidget);
      await tester.tap(find.text('app'));
      await pumpFrames(tester, 4);
      expect(_files.requested, ['', 'app']);
      expect(find.text('lib'), findsOneWidget);
      await tester.tap(find.text('工作区'));
      await pumpFrames(tester, 4);
      await tester.tap(find.text('README.md'));
      await pumpFrames(tester, 8);
      expect(find.byType(FilePreviewPage), findsOneWidget);
      expect(find.textContaining('flutter pub get', findRichText: true), findsWidgets);
    });
  });

  for (final brightness in Brightness.values) {
    final suffix = brightness == Brightness.dark ? 'dark' : 'light';

    group('goldens ($suffix)', () {
      for (final tab in [
        SessionTab.trajectory,
        SessionTab.changes,
        SessionTab.files,
        SessionTab.progress,
        SessionTab.context,
      ]) {
        testWidgets(tab.label, (tester) async {
          await _pumpPage(
            tester,
            tab: tab,
            brightness: brightness,
            panels: tab == SessionTab.progress ? const SessionPanels(goal: _goal) : null,
          );
          await expectLater(
            find.byType(SessionDetailPage),
            matchesGoldenFile('goldens/session_${tab.name}_$suffix.png'),
          );
        });
      }
    });
  }
}

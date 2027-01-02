import 'dart:ui' show CheckedState, Tristate;

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/l10n/question_text.dart';
import 'package:dsh_app/notify/chat_alerts.dart' show questionText;
import 'package:dsh_app/ui/chat/widgets/question_card.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

const request = UserQuestionRequest(
  eventId: 'q1',
  sessionId: 's1',
  questions: [
    UserQuestion(
      id: 'db',
      question: '数据库',
      options: [QuestionOption('PostgreSQL', null), QuestionOption('SQLite', null)],
    ),
  ],
);

Future<void> _fillCustom(WidgetTester tester, List<QuestionAnswer> answers) async {
  await tester.pumpWidget(
    testApp(
      Scaffold(
        body: QuestionCard(request: request, onAnswer: (_, value) async => answers.addAll(value)),
      ),
    ),
  );
  await tester.tap(find.text('其他回答'));
  await pumpFrames(tester);
  await tester.enterText(find.byType(TextField), '  保留旧数据  ');
  await tester.pump();
}

void main() {
  setUpAll(loadTestFonts);
  test('localized approval wording stays specific to its action and locale', () {
    const access = UserQuestion(
      id: 'session',
      question: 'Raw',
      detail: 'Original detail',
      intent: {
        'kind': 'approval',
        'approve': 'Allow for this session',
        'display': {
          'approve': {'zh': '允许控制此窗口', 'en': 'Allow this window'},
          'detail': {'zh': ' ', 'en': 12},
          'question': {'zh-CN': '允许控制当前窗口吗？', 'en': 'Control this window?'},
        },
      },
    );
    expect(access.promptText(appL10n), '允许控制当前窗口吗？');
    expect(access.choiceText('Allow for this session', appL10n), '允许控制此窗口');
    expect(access.detailText(appL10n), access.detail);
    expect(access.choiceText('Always deny', appL10n), 'Always deny', reason: 'no remember action');
    expect(request.questions.single.choiceText('Deny', appL10n), 'Deny', reason: 'ordinary question');
    expect(access.promptText(lookupL10n(const Locale('en'))), 'Control this window?');
  });

  test('custom questions and host-specific plan guidance keep their wording', () {
    const prompt = 'Approve this plan and leave plan mode?';
    const ordinary = UserQuestion(id: 'ask', question: prompt, header: 'Plan review');
    expect(ordinary.promptText(appL10n), prompt);
    expect(ordinary.choiceText('Approve', appL10n), 'Approve');
    const custom = UserQuestion(
      id: 'plan-review',
      header: 'Release checklist',
      question: 'Review all paths?',
      intent: {'kind': 'plan-review', 'approve': 'Approve'},
    );
    expect(custom.promptText(appL10n), custom.question);
    expect(custom.headerText(appL10n), custom.header);
    expect(custom.choiceDescription(const QuestionOption('Approve', 'Review changes'), appL10n), 'Review changes');
    expect(custom.choiceText('Review later', appL10n), 'Review later');
    expect(custom.choiceText('Approve', lookupL10n(const Locale('en'))), 'Approve');
  });

  testWidgets('DSH plan review translates its controls and keeps both original answers', (tester) async {
    usePhoneView(tester);
    const review = UserQuestionRequest(
      eventId: 'review',
      sessionId: 's1',
      questions: [
        UserQuestion(
          id: 'plan-review',
          header: 'Plan review',
          question: 'Approve this plan and leave plan mode?',
          detail: 'Original plan',
          options: [
            QuestionOption('Approve', 'Leave plan mode; the plan is carried out from the next step.'),
            QuestionOption('Keep planning', 'Stay in plan mode; feedback goes back to the model.'),
          ],
          intent: {'kind': 'plan-review', 'approve': 'Approve'},
        ),
      ],
    );
    final answers = <QuestionAnswer>[];
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: SingleChildScrollView(
            child: QuestionCard(request: review, onAnswer: (_, value) async => answers.addAll(value)),
          ),
        ),
      ),
    );
    await pumpFrames(tester);
    expect(find.text('计划待审'), findsOneWidget);
    expect(find.text('同意这份计划并退出计划模式？'), findsOneWidget);
    expect(questionText(review), contains('同意这份计划并退出计划模式？'));
    expect(find.textContaining('Original plan', findRichText: true), findsOneWidget);
    expect(find.text('退出计划模式，从下一步开始执行这份计划。'), findsOneWidget);
    expect(find.text('留在计划模式，将反馈发给模型。'), findsOneWidget);
    for (final (display, original) in [('同意执行', 'Approve'), ('继续规划', 'Keep planning')]) {
      await tester.tap(find.text(display));
      await pumpFrames(tester);
      await tester.ensureVisible(find.text('提交'));
      await tester.tap(find.text('提交'));
      await pumpFrames(tester);
      expect(answers.last.selected, [original]);
    }
    expect(answers, hasLength(2));
  });

  testWidgets('application access localizes the subject and choices but submits the original label', (tester) async {
    usePhoneView(tester);
    final access = UserQuestionRequest.fromWaterfall('event', 's1', {
      'questions': [
        {
          'id': 'cua-app-access',
          'question': 'Allow access to Settings?',
          'detail': 'English detail',
          'options': [
            for (final label in ['Allow for this session', 'Deny', 'Always allow', 'Always deny']) {'label': label},
          ],
          'intent': {
            'kind': 'approval',
            'approve': 'Allow for this session',
            'reject': 'Deny',
            'remember': {'approve': 'Always allow', 'reject': 'Always deny'},
            'subject': {'name': '设置'},
            'display': {
              'question': {'en': 'Allow access?', 'zh': '允许操作此应用吗？'},
              'detail': {'en': 'English detail', 'zh': '授权后可查看并操作此应用。'},
            },
          },
        },
      ],
    });
    final answers = <QuestionAnswer>[];
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: SingleChildScrollView(
            child: QuestionCard(request: access, onAnswer: (_, value) async => answers.addAll(value)),
          ),
        ),
      ),
    );
    await pumpFrames(tester);
    expect(find.textContaining('允许操作此应用吗？'), findsOneWidget);
    expect(find.textContaining('设置'), findsOneWidget);
    expect(questionText(access), contains('允许操作此应用吗？'));
    expect(questionText(access), contains('设置'));
    expect(find.textContaining('授权后可查看', findRichText: true), findsOneWidget);
    expect(find.text('其他回答'), findsNothing);
    expect(find.text('本对话允许'), findsOneWidget);
    expect(find.text('拒绝'), findsOneWidget);
    expect(find.text('始终允许'), findsOneWidget);
    expect(find.text('始终拒绝'), findsOneWidget);
    await tester.tap(find.text('始终拒绝'));
    await pumpFrames(tester);
    await tester.ensureVisible(find.text('提交'));
    await tester.tap(find.text('提交'));
    await pumpFrames(tester);
    expect(answers.single.selected, ['Always deny']);
    expect(answers.single.custom, isNull);
  });

  testWidgets('#4558 ACP cards allow custom text only on the fields that accept it', (tester) async {
    usePhoneView(tester);
    final transcript = AgentTranscript()
      ..apply([
        {
          'type': 'question.request',
          'request': {
            'requestId': 'acp-form-1',
            'questions': [
              {
                'question': 'Confirm',
                'hideCustomInput': true,
                'options': [
                  {'label': 'Yes'},
                  {'label': 'No'},
                ],
              },
              {
                'question': 'Choose',
                'hideCustomInput': false,
                'options': [
                  {'label': 'A'},
                ],
              },
            ],
          },
        },
      ]);
    final answers = <QuestionAnswer>[];
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: SingleChildScrollView(
            child: QuestionCard(
              request: transcript.questions.single,
              onAnswer: (_, value) async => answers.addAll(value),
            ),
          ),
        ),
      ),
    );
    await pumpFrames(tester);
    expect(find.text('其他回答'), findsOneWidget);
    await tester.tap(find.text('Yes'));
    await tester.tap(find.text('其他回答'));
    await pumpFrames(tester);
    await tester.enterText(find.byType(TextField), 'B');
    await tester.pump();
    await tester.ensureVisible(find.text('提交'));
    await tester.tap(find.text('提交'));
    await pumpFrames(tester);
    expect(answers.first.selected, ['Yes']);
    expect(answers.first.custom, isNull);
    expect(answers.last.custom, 'B');
  });

  testWidgets('selection and custom text survive scrolling and route remount', (tester) async {
    usePhoneView(tester);
    final bucket = PageStorageBucket();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    List<QuestionAnswer>? answers;
    Widget page({bool show = true}) => testApp(
      Scaffold(
        body: PageStorage(
          bucket: bucket,
          child: show
              ? ListView.builder(
                  controller: scroll,
                  reverse: true,
                  itemCount: 31,
                  itemBuilder: (_, i) => i == 0
                      ? QuestionCard(
                          request: request,
                          onAnswer: (_, value) async {
                            answers = value;
                          },
                        )
                      : SizedBox(height: 90, child: Text('消息 $i')),
                )
              : const SizedBox(),
        ),
      ),
    );
    await tester.pumpWidget(page());
    await tester.tap(find.text('PostgreSQL'));
    await tester.tap(find.text('其他回答'));
    await pumpFrames(tester, 4);
    await tester.enterText(find.byType(TextField), '补充说明');
    FocusManager.instance.primaryFocus?.unfocus();
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    scroll.jumpTo(0);
    await tester.pump();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '补充说明');
    await tester.pumpWidget(page(show: false));
    await tester.pumpWidget(page());
    await tester.pump();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '补充说明');
    await tester.tap(find.text('提交'));
    await tester.pump();
    expect(answers!.single.selected, ['PostgreSQL']);
    expect(answers!.single.custom, '补充说明');
  });

  for (final remount in [false, true]) {
    testWidgets('a replacement delivery starts with a fresh form (remount: $remount)', (tester) async {
      final bucket = PageStorageBucket();
      final answers = <QuestionAnswer>[];
      Widget page(UserQuestionRequest? current) => testApp(
        Scaffold(
          body: PageStorage(
            bucket: bucket,
            child: current == null
                ? const SizedBox()
                : QuestionCard(request: current, onAnswer: (_, value) async => answers.addAll(value)),
          ),
        ),
      );
      await tester.pumpWidget(page(request));
      await tester.tap(find.text('PostgreSQL'));
      await tester.tap(find.text('其他回答'));
      await pumpFrames(tester);
      await tester.enterText(find.byType(TextField), '保留旧数据');
      await tester.pump();
      if (remount) await tester.pumpWidget(page(null));
      // A cancelled question may be reissued with the exact same text.
      final replacement = UserQuestionRequest(
        eventId: request.eventId,
        sessionId: request.sessionId,
        questions: request.questions,
      );
      await tester.pumpWidget(page(replacement));
      final submit = find.widgetWithText(FilledButton, '提交');
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      expect(find.text('保留旧数据'), findsNothing);
      await tester.tap(find.text('SQLite'));
      await tester.pump();
      await tester.pumpWidget(
        page(
          const UserQuestionRequest(
            eventId: 'q1',
            sessionId: 's1',
            waitCallId: 'other',
            questions: [
              UserQuestion(
                id: 'operation',
                question: '操作',
                options: [QuestionOption('读取', null), QuestionOption('删除', null)],
              ),
              UserQuestion(id: 'other', question: '备注'),
            ],
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      expect(answers, isEmpty);
    });
  }

  testWidgets('tapping a single choice twice leaves a custom-only response', (tester) async {
    final answers = <QuestionAnswer>[];
    await _fillCustom(tester, answers);
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.text('SQLite'));
      await tester.pump();
    }
    await tester.tap(find.text('提交'));
    await tester.pump();
    expect(answers.single.selected, isEmpty);
    expect(answers.single.custom, '保留旧数据');
  });

  testWidgets('changing a single choice keeps custom text visible and submits both', (tester) async {
    final answers = <QuestionAnswer>[];
    await _fillCustom(tester, answers);
    for (final option in ['PostgreSQL', 'SQLite']) {
      await tester.tap(find.text(option));
      await pumpFrames(tester);
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '  保留旧数据  ');
    }
    await tester.tap(find.text('提交'));
    await tester.pump();
    expect(answers.single.selected, ['SQLite']);
    expect(answers.single.custom, '保留旧数据');
  });

  testWidgets('a manually collapsed draft neither enables submit nor accompanies a choice', (tester) async {
    final answers = <QuestionAnswer>[];
    await _fillCustom(tester, answers);
    final submit = find.widgetWithText(FilledButton, '提交');
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
    await tester.tap(find.text('其他回答'));
    await pumpFrames(tester);
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    await tester.tap(find.text('SQLite'));
    await tester.pump();
    await tester.tap(submit);
    await tester.pump();
    expect(answers.single.selected, ['SQLite']);
    expect(answers.single.custom, isNull);
  });

  testWidgets('single choice exposes checked, exclusive, enabled and tap semantics', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: QuestionCard(request: request, onAnswer: (_, _) async {}),
        ),
      ),
    );
    await tester.tap(find.text('PostgreSQL'));
    await tester.pump();
    final node = tester.getSemantics(find.text('PostgreSQL'));
    final flags = node.flagsCollection;
    expect(flags.isChecked, CheckedState.isTrue);
    expect(flags.isInMutuallyExclusiveGroup, isTrue);
    expect(flags.isEnabled, Tristate.isTrue);
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    semantics.dispose();
  });
}

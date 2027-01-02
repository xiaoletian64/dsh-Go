// 「翻译」 in the expanded thinking view: offered only with the translation
// bundle on and reasoning outside Chinese; the translation replaces the text
// in place with a toggle back; failures keep the original with a retry.
// Goldens: `flutter test --update-goldens test/agents/thinking_translate_test.dart`.

import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/cot_translation_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/ui/chat/widgets/thinking_pill.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';

const _english =
    'The user wants double taps on the login button to send one request.\n\n'
    'I should disable the button while the request is in flight, then '
    're-enable it when the response arrives.';

const _lastParagraph = 'Now check the result with one more example.';
const _complete = '$_english\n\n$_lastParagraph';

const _limits = CotTranslationLimits(
  maxTextChars: 4000,
  provider: 'bing',
  targetLanguage: 'auto',
  availableProviders: ['bing', 'google'],
);

const _translations = {
  _lastParagraph: '最后再用一个例子验证。',
  'The user wants double taps on the login button to send one request.': '用户希望连点登录按钮时只发出一次请求。',
  'I should disable the button while the request is in flight, then '
          're-enable it when the response arrives.':
      '我应该在请求进行中禁用按钮，收到响应后再恢复。',
};

class _Host extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
}

class _Translator {
  final asked = <(String, String?, String)>[];
  bool fail = false;
  Completer<String>? waiting;

  Future<String> call(String text, {required CotTranslationLimits limits, String? sessionId}) async {
    asked.add((text, sessionId, limits.targetFor(reasoningUiLanguage)));
    if (fail) throw StateError('offline');
    if (waiting != null) return waiting!.future;
    return _translations[text] ?? text;
  }
}

Widget _app(
  String reasoning, {
  bool streaming = false,
  TranslationTarget? translateOnOpen,
  bool expandByDefault = false,
  CotTranslationLimits? limits = _limits,
  _Translator? translator,
  Brightness brightness = Brightness.light,
}) => testApp(
  Scaffold(
    body: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Align(
          alignment: Alignment.topLeft,
          child: ThinkingPill(
            reasoning: reasoning,
            active: streaming,
            streaming: streaming,
            translateOnOpen: translateOnOpen,
            expandByDefault: expandByDefault,
          ),
        ),
      ),
    ),
  ),
  brightness: brightness,
  overrides: [
    currentSessionProvider.overrideWith(() => FixedSession('s1')),
    activeHostProvider.overrideWith(_Host.new),
    cotTranslationProvider.overrideWith((ref) async => limits),
    reasoningTranslatorProvider.overrideWithValue((translator ?? _Translator()).call),
  ],
);

Future<void> _expand(WidgetTester tester) async {
  await tester.tap(find.text('思考'));
  await pumpFrames(tester, 6);
}

Future<void> _translateAndFoldWhileStreaming(WidgetTester tester, _Translator translator) async {
  await tester.pumpWidget(_app(_english, streaming: true, translator: translator));
  await pumpFrames(tester, 2);
  await tester.tap(find.byType(ThinkingLabel));
  await pumpFrames(tester);
  expect(translator.asked, isEmpty);
  await tester.tap(find.text('翻译'));
  await pumpFrames(tester);
  expect(translator.asked, hasLength(1));
  await tester.tap(find.byType(ThinkingLabel));
  await pumpFrames(tester);
  expect(find.text('查看原文'), findsNothing);
}

void main() {
  setUpAll(loadTestFonts);

  const target = (host: HostRef.local, sessionId: 's1');
  testWidgets('opted-in taps translate once and preserve the choice to view original', (tester) async {
    final translator = _Translator();
    await tester.pumpWidget(_app(_english, translator: translator, translateOnOpen: target));
    expect(translator.asked, isEmpty);
    await _expand(tester);
    expect(translator.asked.map((e) => e.$2), ['s1', 's1']);
    await tester.tap(find.text('查看原文'));
    await pumpFrames(tester);
    await _expand(tester);
    await _expand(tester);
    expect(find.text('查看译文'), findsOneWidget);
    expect(translator.asked, hasLength(2));
  });

  testWidgets('automatic expansion, different host and stale chat do not send reasoning', (tester) async {
    final translator = _Translator();
    await tester.pumpWidget(_app(_english, translator: translator, translateOnOpen: target, expandByDefault: true));
    await pumpFrames(tester);
    expect(find.text('翻译'), findsOneWidget);
    await _expand(tester);
    for (final stale in [
      const (host: HostRef.ssh('other'), sessionId: 's1'),
      const (host: HostRef.local, sessionId: 's2'),
    ]) {
      await tester.pumpWidget(_app(_english, translator: translator, translateOnOpen: stale));
      await _expand(tester);
      expect(find.text('翻译'), findsOneWidget);
      await _expand(tester);
    }
    expect(translator.asked, isEmpty);
  });

  testWidgets('translation swaps whole paragraphs together and survives scrolling out of view', (tester) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final last = Completer<String>();
    var calls = 0;
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: ListView.builder(
            controller: scroll,
            itemCount: 100,
            itemBuilder: (_, index) =>
                index == 3 ? const ThinkingPill(reasoning: _english) : SizedBox(height: 110, child: Text('row $index')),
          ),
        ),
        overrides: [
          currentSessionProvider.overrideWith(() => FixedSession('s1')),
          cotTranslationProvider.overrideWith((ref) async => _limits),
          reasoningTranslatorProvider.overrideWithValue((text, {required limits, sessionId}) async {
            calls++;
            return calls == 1 ? '第一段译文' : last.future;
          }),
        ],
      ),
    );
    await _expand(tester);
    await tester.tap(find.text('翻译'));
    await pumpFrames(tester);
    expect(calls, 2);
    expect(find.textContaining('double taps'), findsOneWidget);
    expect(find.textContaining('第一段译文'), findsNothing);
    last.complete('第二段译文');
    await pumpFrames(tester);
    expect(find.textContaining('第一段译文'), findsOneWidget);
    scroll.jumpTo(6200);
    await pumpFrames(tester);
    scroll.jumpTo(0);
    await pumpFrames(tester);
    expect(find.textContaining('第二段译文'), findsOneWidget);
    expect(calls, 2);
  });

  testWidgets('the translated prefix stays visible while the final paragraph finishes', (tester) async {
    final translator = _Translator();
    await tester.pumpWidget(_app(_english, streaming: true, translator: translator));
    await pumpFrames(tester);
    await tester.tap(find.byType(ThinkingLabel));
    await pumpFrames(tester);
    await tester.tap(find.text('翻译'));
    await pumpFrames(tester);
    expect(find.textContaining('只发出一次请求'), findsOneWidget);
    final last = translator.waiting = Completer<String>();
    await tester.pumpWidget(_app(_english, translator: translator));
    await pumpFrames(tester);
    expect(find.textContaining('只发出一次请求'), findsOneWidget);
    expect(find.textContaining('double taps'), findsNothing);
    last.complete('最后一段');
    await pumpFrames(tester);
    expect(find.textContaining('最后一段'), findsOneWidget);
  });

  testWidgets('translate, show the original, back to the translation', (tester) async {
    final translator = _Translator();
    await tester.pumpWidget(_app(_english, translator: translator));
    await pumpFrames(tester, 2);
    expect(find.text('翻译'), findsNothing);
    await _expand(tester);
    expect(find.text('翻译'), findsOneWidget);
    await tester.tap(find.text('翻译'));
    await pumpFrames(tester, 4);
    expect(translator.asked.map((a) => a.$2), ['s1', 's1']);
    expect(translator.asked.map((a) => a.$3).toSet(), {'zh'});
    expect(find.textContaining('只发出一次请求'), findsOneWidget);
    expect(find.text('查看原文'), findsOneWidget);
    await tester.tap(find.text('查看原文'));
    await pumpFrames(tester, 2);
    expect(find.textContaining('double taps'), findsOneWidget);
    expect(find.text('查看译文'), findsOneWidget);
    await tester.tap(find.text('查看译文'));
    await pumpFrames(tester, 2);
    expect(find.textContaining('只发出一次请求'), findsOneWidget);

    // Collapse and reopen: the translation is still there, nothing re-sent.
    await tester.tap(find.text('思考'));
    await pumpFrames(tester, 6);
    await _expand(tester);
    expect(find.textContaining('只发出一次请求'), findsOneWidget);
    expect(translator.asked, hasLength(2));
  });

  for (final stillStreaming in [false, true]) {
    testWidgets('reopening catches up with reasoning appended while folded (streaming: $stillStreaming)', (
      tester,
    ) async {
      final translator = _Translator();
      await _translateAndFoldWhileStreaming(tester, translator);
      await tester.pumpWidget(_app(_complete, streaming: stillStreaming, translator: translator));
      await pumpFrames(tester);
      await tester.tap(find.byType(ThinkingLabel));
      await pumpFrames(tester);
      if (stillStreaming) {
        expect(find.textContaining(_lastParagraph), findsOneWidget);
        expect(translator.asked, hasLength(2));
        await tester.pumpWidget(_app(_complete, translator: translator));
        await pumpFrames(tester);
        expect(find.text('查看原文'), findsOneWidget);
      }
      expect(find.textContaining(_translations[_lastParagraph]!), findsOneWidget);
      expect(translator.asked.map((request) => request.$1), _complete.split('\n\n'));

      await tester.tap(find.byType(ThinkingLabel));
      await pumpFrames(tester);
      await _expand(tester);
      expect(translator.asked, hasLength(3));
    });
  }

  testWidgets('a language change while folded discards the previous translation before catching up', (tester) async {
    addTearDown(() => AppLocale.use(AppLocale.zhCN));
    final translator = _Translator();
    await _translateAndFoldWhileStreaming(tester, translator);
    AppLocale.use(AppLocale.en);
    await tester.pumpWidget(_app(_complete, translator: translator));
    await pumpFrames(tester);
    await tester.tap(find.byType(ThinkingLabel));
    await pumpFrames(tester);
    expect(find.textContaining(_lastParagraph), findsOneWidget);
    expect(translator.asked, hasLength(1));
  });

  testWidgets('not offered without the bundle or for Chinese reasoning', (tester) async {
    await tester.pumpWidget(_app(_english, limits: null));
    await pumpFrames(tester, 2);
    await _expand(tester);
    expect(find.textContaining('double taps'), findsOneWidget);
    expect(find.text('翻译'), findsNothing);

    await tester.pumpWidget(_app('先确认按钮在请求期间是否禁用。\n\n再补一个连点测试。'));
    await pumpFrames(tester, 2);
    await _expand(tester);
    expect(find.text('翻译'), findsNothing);
  });

  testWidgets('in the English interface, auto translates Chinese reasoning into English', (tester) async {
    AppLocale.use(AppLocale.en);
    addTearDown(() => AppLocale.use(AppLocale.zhCN));
    final translator = _Translator();
    await tester.pumpWidget(_app('先确认按钮在请求期间是否禁用。', translator: translator));
    await pumpFrames(tester, 2);
    await tester.tap(find.text('Thinking'));
    await pumpFrames(tester, 6);
    await tester.tap(find.text('Translate'));
    await pumpFrames(tester, 4);
    expect(translator.asked.map((a) => a.$3), ['en']);
  });

  testWidgets('switching the interface language drops the translation until asked again', (tester) async {
    addTearDown(() => AppLocale.use(AppLocale.zhCN));
    final translator = _Translator();
    await tester.pumpWidget(_app(_english, translator: translator));
    await pumpFrames(tester, 2);
    await _expand(tester);
    await tester.tap(find.text('翻译'));
    await pumpFrames(tester, 4);
    expect(find.textContaining('只发出一次请求'), findsOneWidget);
    expect(translator.asked, hasLength(2));

    AppLocale.use(AppLocale.en);
    await tester.pumpWidget(_app(_english, translator: translator));
    await pumpFrames(tester, 2);
    expect(find.textContaining('只发出一次请求'), findsNothing);
    expect(find.textContaining('double taps'), findsOneWidget);
    // English reasoning in the English interface: nothing to translate.
    expect(find.text('Translate'), findsNothing);
    expect(translator.asked, hasLength(2));

    AppLocale.use(AppLocale.zhCN);
    await tester.pumpWidget(_app(_english, translator: translator));
    await pumpFrames(tester, 2);
    expect(find.textContaining('只发出一次请求'), findsNothing);
    await tester.tap(find.text('翻译'));
    await pumpFrames(tester, 4);
    expect(find.textContaining('只发出一次请求'), findsOneWidget);
    expect(translator.asked, hasLength(4));
  });

  testWidgets('a failure keeps the original and offers a retry', (tester) async {
    final translator = _Translator()..fail = true;
    await tester.pumpWidget(_app(_english, translator: translator));
    await pumpFrames(tester, 2);
    await _expand(tester);
    await tester.tap(find.text('翻译'));
    await pumpFrames(tester, 4);
    expect(find.text('翻译暂不可用'), findsOneWidget);
    expect(find.textContaining('double taps'), findsOneWidget);
    translator.fail = false;
    await tester.tap(find.text('重试'));
    await pumpFrames(tester, 4);
    expect(find.text('翻译暂不可用'), findsNothing);
    expect(find.textContaining('只发出一次请求'), findsOneWidget);
  });

  testWidgets('the chip: equal insets, icon and label centred', (tester) async {
    await tester.pumpWidget(_app(_english));
    await pumpFrames(tester, 2);
    await _expand(tester);
    final chip = tester.getRect(find.ancestor(of: find.text('翻译'), matching: find.byType(Container)).first);
    final icon = tester.getRect(find.byIcon(AppIcons.translate));
    final label = tester.getRect(find.text('翻译'));
    expect(icon.left - chip.left, closeTo(10, 0.01));
    expect(chip.right - label.right, closeTo(10, 0.01));
    expect(icon.center.dy, closeTo(chip.center.dy, 0.5));
    expect(label.center.dy, closeTo(chip.center.dy, 0.5));
    expect(chip.height, greaterThanOrEqualTo(26));
  });

  for (final brightness in Brightness.values) {
    final mode = brightness == Brightness.dark ? 'dark' : 'light';
    testWidgets('golden: translated reasoning ($mode)', (tester) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(780, 560);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_app(_english, brightness: brightness));
      await pumpFrames(tester, 2);
      await _expand(tester);
      await tester.tap(find.text('翻译'));
      await pumpFrames(tester, 4);
      await expectLater(find.byType(Scaffold), matchesGoldenFile('goldens/thinking_translated_$mode.png'));
    });

    testWidgets('golden: offer ($mode)', (tester) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(780, 560);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_app(_english, brightness: brightness));
      await pumpFrames(tester, 2);
      await _expand(tester);
      await expectLater(find.byType(Scaffold), matchesGoldenFile('goldens/thinking_offer_$mode.png'));
    });
  }
}

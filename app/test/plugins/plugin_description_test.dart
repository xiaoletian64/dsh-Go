import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/cot_translation_state.dart';
import 'package:dsh_app/ui/plugins/plugin_description.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import 'support/fake_plugin_host.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> show(
    WidgetTester tester,
    String text,
    ReasoningTranslator? translate, {
    String language = 'auto',
    int limit = 4000,
  }) async {
    await tester.pumpWidget(
      testApp(
        Scaffold(body: PluginDescription(text)),
        overrides: [
          ...pluginOverrides(null),
          cotTranslationProvider.overrideWith(
            (ref) async =>
                CotTranslationLimits(maxTextChars: limit, targetLanguage: language, provider: 'deepseek-official'),
          ),
          reasoningTranslatorProvider.overrideWithValue(translate),
        ],
      ),
    );
    await tester.pumpAndSettle();
  }

  String shown(WidgetTester tester) => tester.widget<SelectableText>(find.byType(SelectableText)).data!;

  testWidgets('a paid host translation is opt-in, reversible and cached for this source and target', (tester) async {
    final calls = <String>[];
    Future<String> translate(String text, {required CotTranslationLimits limits, String? sessionId}) async {
      expect(sessionId, isNull);
      expect(limits.provider, 'deepseek-official');
      calls.add('${limits.targetLanguage} $text');
      return '译$text';
    }

    const original = 'one\n\ntwo';
    await show(tester, original, translate);
    expect(calls, isEmpty);
    expect(find.text(appL10n.engineTranslationApiPaid), findsOneWidget);
    await tester.tap(find.text(appL10n.chatTranslate));
    await tester.pumpAndSettle();
    expect(calls, ['zh one', 'zh two']);
    expect(shown(tester), '译one\n\n译two');
    await tester.tap(find.text(appL10n.chatViewOriginal));
    await tester.pumpAndSettle();
    expect(shown(tester), original);
    await tester.tap(find.text(appL10n.chatViewTranslation));
    await tester.pumpAndSettle();
    expect(shown(tester), '译one\n\n译two');
    await tester.pumpWidget(const SizedBox());
    await show(tester, original, translate);
    expect(shown(tester), '译one\n\n译two');
    await show(tester, 'new', translate);
    expect(shown(tester), 'new');
    await tester.pumpWidget(const SizedBox());
    await show(tester, original, translate, language: 'ja');
    expect(shown(tester), original);
    expect(calls, hasLength(2));
  });

  testWidgets('a late result cannot overwrite the next description or send the remaining paragraphs', (tester) async {
    final first = Completer<String>();
    final sent = <String>[];
    Future<String> translate(String text, {required CotTranslationLimits limits, String? sessionId}) {
      sent.add(text);
      return first.future;
    }

    await show(tester, 'one\n\ntwo', translate);
    await tester.tap(find.text(appL10n.chatTranslate));
    await tester.pump();
    expect(find.text(appL10n.chatTranslating), findsOneWidget);
    await show(tester, 'another plugin', translate);
    first.complete('旧译文');
    await tester.pumpAndSettle();
    expect(shown(tester), 'another plugin');
    expect(sent, ['one']);
  });

  testWidgets('failure shows only the HTTP status and can retry without losing the original', (tester) async {
    var attempts = 0;
    await show(tester, 'source', (text, {required limits, sessionId}) async {
      if (++attempts == 1) throw const DshHttpException(429, 'private error');
      return '可用';
    });
    await tester.tap(find.text(appL10n.chatTranslate));
    await tester.pumpAndSettle();
    expect(shown(tester), 'source');
    expect(find.textContaining('HTTP 429'), findsOneWidget);
    expect(find.textContaining('private error'), findsNothing);
    await tester.tap(find.text(appL10n.commonRetry));
    await tester.pumpAndSettle();
    expect(shown(tester), '可用');
  });

  testWidgets('retries only untranslated paragraphs after a partial failure', (tester) async {
    final sent = <String>[];
    const source = 'first\n\nsecond\n\nfirst';
    await show(tester, source, (text, {required limits, sessionId}) async {
      sent.add(text);
      if (sent.length == 2) throw TimeoutException('offline');
      return text.toUpperCase();
    });
    await tester.tap(find.text(appL10n.chatTranslate));
    await tester.pumpAndSettle();
    expect(shown(tester), source);
    expect(find.text(appL10n.workshopErrorTimeout), findsOneWidget);
    await tester.tap(find.text(appL10n.commonRetry));
    await tester.pumpAndSettle();
    expect(sent, ['first', 'second', 'second']);
    expect(shown(tester), source.toUpperCase());
  });

  testWidgets('one-unit requests skip consecutive emoji while keeping them in the description', (tester) async {
    final sent = <String>[];
    await show(tester, 'a😀🐋b', (text, {required limits, sessionId}) async {
      sent.add(text);
      return text.toUpperCase();
    }, limit: 1);
    await tester.tap(find.text(appL10n.chatTranslate));
    await tester.pumpAndSettle();
    expect(shown(tester), 'A😀🐋B');
    expect(sent, ['a', 'b']);
  });

  testWidgets('the original remains selectable without a translator', (tester) async {
    await show(tester, 'offline', null);
    expect(shown(tester), 'offline');
    expect(find.byType(TextButton), findsNothing);
  });
}

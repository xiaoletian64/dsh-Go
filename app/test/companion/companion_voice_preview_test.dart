import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/companion/companion_voice.dart';
import 'package:dsh_app/companion/companion_voice_source.dart';
import 'package:dsh_app/l10n/gen/app_localizations.dart';
import 'package:dsh_app/ui/companion/companion_voice_page.dart';
import 'package:dsh_app/ui/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Speaker extends Fake implements CompanionSpeaker {
  final requests = <Completer<String?>>[];
  int? status;

  @override
  int? lastCustomStatusFor(CompanionVoiceSettings settings) => status;

  @override
  Future<String?> preview(CompanionVoiceSettings next, String text) {
    requests.add(Completer<String?>());
    return requests.last.future;
  }
}

void main() {
  const keys = {'mimo': 'test-a', 'openai': 'test-b'};
  const voices = {'mimo': '茉莉', 'openai': 'coral'};
  late ProviderContainer container;
  late _Speaker speaker;
  late String storedKeys;
  CompanionVoiceSettings saved() => container.read(companionVoiceSettingsProvider)!;
  Finder keyField() => find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == 'sk-…');

  Future<void> open(WidgetTester tester, {Future<void> Function()? beforeWrite}) async {
    tester.view.physicalSize = const Size(1080, 4800);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({
      'companion_voice_v1': jsonEncode({'source': 'preset', 'presetVoices': voices}),
    });
    storedKeys = jsonEncode(keys);
    const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map<Object?, Object?>;
      if (args['key'] != 'companion_voice_preset_keys') return null;
      if (call.method == 'read') return storedKeys;
      if (call.method == 'write') {
        await beforeWrite?.call();
        storedKeys = args['value'] as String;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    speaker = _Speaker();
    container = ProviderContainer(overrides: [companionSpeakerProvider.overrideWithValue(speaker)]);
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildDarkTheme(),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('zh'),
          home: const CompanionVoicePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(saved().presetKeys, keys);
    await tester.tap(find.text('让她出声'));
    await tester.pump();
    expect(speaker.requests, hasLength(1));
  }

  testWidgets('a late preview cannot copy keys between services or enable another service', (tester) async {
    await open(tester);
    await tester.tap(find.text('OpenAI'));
    await tester.pump();
    expect(tester.widget<TextField>(keyField()).controller!.text, keys['openai']);
    await tester.tap(find.text('让她出声'));
    await tester.pump();
    expect(speaker.requests, hasLength(2));

    speaker.requests.first.complete();
    await tester.pump();
    expect(saved().presetKeys, keys);
    expect(saved().presetVoices, voices);
    expect(jsonDecode(storedKeys), keys);
    expect(saved().preset, 'openai');
    expect(saved().on, isFalse);
    expect(find.text('正在请求…'), findsOneWidget);

    speaker.requests.last.complete();
    await tester.pumpAndSettle();
    expect(saved().on, isTrue);
    expect(saved().preset, 'openai');
    expect(find.text('能用，听到了吗？'), findsOneWidget);
  });

  testWidgets('editing during enable invalidates the result but keeps the pending save', (tester) async {
    await open(tester);
    await tester.enterText(keyField(), 'test-edited');
    speaker.requests.single.complete();
    await tester.pump(const Duration(milliseconds: 400));
    expect(saved().on, isFalse);
    expect(find.text('能用，听到了吗？'), findsNothing);
    expect(jsonDecode(storedKeys), {...keys, 'mimo': 'test-edited'});

    await tester.tap(find.text('试听'));
    await tester.pump();
    expect(speaker.requests, hasLength(2));
    await tester.enterText(keyField(), 'test-on-leave');
    await tester.pumpWidget(const SizedBox());
    speaker.requests.last.complete('HTTP 401');
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(saved().on, isFalse);
    expect(jsonDecode(storedKeys), {...keys, 'mimo': 'test-on-leave'});
  });

  testWidgets('a previous custom HTTP limit is shown on its own voice and cleared by a good preview', (tester) async {
    await open(tester);
    speaker.status = 429;
    speaker.requests.single.complete('not-set-up');
    await tester.pumpAndSettle();
    expect(find.textContaining('HTTP 429'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('voice-source-custom')));
    await tester.pumpAndSettle();
    expect(find.textContaining('HTTP 429'), findsOneWidget);
    expect(find.textContaining('请求太多了'), findsOneWidget);
    await tester.tap(find.text('试听'));
    await tester.pump();
    speaker.requests.last.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('HTTP 429'), findsNothing);
    expect(find.text('能用，听到了吗？'), findsOneWidget);
  });

  testWidgets('changing source dismisses an ordinary preview and its late error', (tester) async {
    await open(tester);
    speaker.requests.single.complete('HTTP 401');
    await tester.pumpAndSettle();
    expect(saved().on, isFalse);
    expect(find.textContaining('HTTP 401'), findsOneWidget);
    await tester.tap(find.text('试听'));
    await tester.pump();
    expect(speaker.requests, hasLength(2));

    await tester.tap(find.byKey(const ValueKey('voice-source-system')));
    await tester.pump();
    speaker.requests.last.complete('HTTP 401');
    await tester.pumpAndSettle();
    expect(saved().source, CompanionVoiceSource.system);
    expect(find.textContaining('HTTP 401'), findsNothing);
    expect(find.text('正在请求…'), findsNothing);
  });

  testWidgets('two previews that flush different edits persist the last key even after leaving', (tester) async {
    final release = Completer<void>();
    var writes = 0;
    await open(
      tester,
      beforeWrite: () async {
        if (++writes == 1) await release.future;
      },
    );
    speaker.requests.single.complete('HTTP 401');
    await tester.pump();
    for (final key in ['test-first', 'test-last']) {
      await tester.enterText(keyField(), key);
      await tester.pump();
      await tester.tap(find.text('试听'));
      await tester.pump();
      expect(saved().presetKey, key);
      speaker.requests.last.complete();
      await tester.pump();
    }
    expect(writes, 1);
    await tester.pumpWidget(const SizedBox());
    release.complete();
    await tester.pump();
    expect(writes, 2);
    expect(jsonDecode(storedKeys), {...keys, 'mimo': 'test-last'});
    final reopened = ProviderContainer();
    addTearDown(reopened.dispose);
    reopened.read(companionVoiceSettingsProvider);
    await tester.pump();
    expect(reopened.read(companionVoiceSettingsProvider)!.presetKey, 'test-last');
  });
}

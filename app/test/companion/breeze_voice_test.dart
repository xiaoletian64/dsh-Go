import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/companion/companion_voice.dart';
import 'package:dsh_app/companion/companion_voice_source.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/ui/companion/companion_voice_page.dart';
import 'package:dsh_app/ui/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _settings = CompanionVoiceSettings(
  source: CompanionVoiceSource.preset,
  preset: 'breeze',
  presetKeys: {'breeze': 'fixture-key'},
);

void main() {
  test('Breeze requires an explicit voice, keeps the API key private and sends only the sentence and style', () async {
    expect(_settings.presetInfo.name, 'Breeze Blue');
    expect(_settings.configured, isFalse);
    final selected = _settings.copyWith(presetVoices: {'breeze': 'voice/2'}, presetStyle: '自然');
    expect(selected.configured, isTrue);
    expect(jsonEncode(selected.plain()), isNot(contains('fixture-key')));
    final client = MockClient((request) async {
      expect(request.method, 'POST');
      expect(request.url.toString(), 'https://api.breeze.blue/v1/text-to-speech/voice%2F2?output_format=mp3');
      expect(request.headers['xi-api-key'], 'fixture-key');
      expect(request.followRedirects, isFalse);
      expect(jsonDecode(utf8.decode(request.bodyBytes)), {'text': '你好，"test"', 'instructions': '自然'});
      return http.Response.bytes(ascii.encode('ID3'), 200);
    });
    final audio = await fetchCompanionVoice(selected, '你好，"test"', client);
    expect(audio.ext, 'mp3');
    expect(audio.bytes, ascii.encode('ID3'));
  });

  test('Breeze rejects redirects and JSON masquerading as audio without echoing private details', () async {
    for (final status in [200, 302, 401]) {
      final client = MockClient((_) async => http.Response('{"detail":"fixture-key"}', status));
      await expectLater(
        fetchCompanionVoice(_settings.copyWith(presetVoices: {'breeze': 'fixture-1'}), 'Hello', client),
        throwsA(isA<CompanionVoiceError>().having((e) => e.reason, 'reason', isNot(contains('fixture-key')))),
      );
    }
  });

  testWidgets('voice picker loads saved voices only on demand, handles pages and forgets a replaced key', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(780, 4200);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final pending = Completer<http.Response>();
    var requests = 0;
    http.Client client() => MockClient((request) async {
      requests++;
      expect(request.method, 'GET');
      expect(request.url.host, 'api.breeze.blue');
      expect(request.url.path, '/v1/voices');
      expect(request.headers['xi-api-key'], 'fixture-key');
      expect(request.url.queryParameters['voice_type'], 'personal');
      if (requests == 1) {
        expect(request.url.queryParameters.containsKey('next_page_token'), isFalse);
        return http.Response.bytes(
          utf8.encode('{"voices":[{"name":"声音甲","voice_id":"voice-1"}],"has_more":true,"next_page_token":"next?1"}'),
          200,
        );
      }
      expect(request.url.queryParameters['next_page_token'], 'next?1');
      return pending.future;
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [companionVoiceClientProvider.overrideWithValue(client)],
        child: MaterialApp(
          theme: buildDarkTheme(),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('zh'),
          home: const CompanionVoicePage(shared: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('常用服务'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OpenAI'));
    await tester.pumpAndSettle();
    expect(find.textContaining('2027'), findsOneWidget);
    await tester.tap(find.text('OpenAI Realtime'));
    await tester.pumpAndSettle();
    expect(find.textContaining('按 Realtime 计费'), findsOneWidget);
    await tester.tap(find.text('Breeze Blue'));
    await tester.pumpAndSettle();
    Finder field(String hint) => find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == hint);
    await tester.enterText(field('API Key'), 'fixture-key');
    await tester.pump();
    expect(requests, 0);
    await tester.tap(find.text('加载我的音色'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('声音甲'));
    await tester.pump();
    expect(tester.widget<TextField>(field('voice_id')).controller!.text, 'voice-1');
    await tester.tap(find.text('更多'));
    await tester.pump();
    expect(requests, 2);
    await tester.enterText(field('API Key'), 'other-key');
    await tester.pump();
    pending.complete(http.Response('{"voices":[{"name":"Old","voice_id":"voice-2"}]}', 200));
    await tester.pumpAndSettle();
    expect(find.text('声音甲'), findsNothing);
    expect(find.text('Old'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}

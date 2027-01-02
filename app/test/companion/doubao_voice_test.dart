import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/companion/companion_voice_source.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/speech/speech_settings.dart';
import 'package:dsh_app/ui/companion/companion_voice_page.dart';
import 'package:dsh_app/ui/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _v2 = CompanionVoiceSettings(
  source: CompanionVoiceSource.preset,
  preset: 'doubao2',
  presetKeys: {'doubao2': 'fixture-2', 'doubao3': 'fixture-3'},
);
final _v3 = _v2.copyWith(preset: 'doubao3');
const _text = '你好，"test"\n{voice}';
const _done = '{"event":"final","is_final":true,"reason":"TTS_STREAM_FINAL_REASON_CLOSED"}';

void main() {
  test('each generation has its own key and voice, neither key enters plain settings', () {
    expect(_v2.defaultPresetVoice, 'zh_female_vv_uranus_bigtts');
    expect(_v3.defaultPresetVoice, 'multi_female_tuanzi_v3_uranus_bigtts');
    expect(_v2.presetKey, 'fixture-2');
    expect(_v3.presetKey, 'fixture-3');
    expect(_v3.copyWith(presetKeys: {'doubao2': 'fixture-2'}).configured, isFalse);
    expect(jsonEncode(_v3.plain()), isNot(contains('fixture-')));
  });

  test('both generation labels follow the current app language', () {
    final original = AppLocale.current;
    addTearDown(() => AppLocale.use(original));
    AppLocale.use(AppLocale.en);
    expect(_v2.presetInfo.name, 'Volcengine · Doubao 2.0');
    expect(_v3.presetInfo.name, 'Volcengine · Doubao 3.0');
    AppLocale.use(AppLocale.zhCN);
    expect(_v2.presetInfo.name, '火山引擎 · 豆包语音 2.0');
    expect(_v3.presetInfo.name, '火山引擎 · 豆包语音 3.0');
  });

  testWidgets('switching shared voice before autosave keeps each key and voice with its generation', (tester) async {
    tester.view.physicalSize = const Size(780, 3600);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final secure = <String, String>{};
    const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      final key = args['key'] as String;
      if (call.method == 'read') return secure[key];
      if (call.method == 'write') secure[key] = args['value'] as String;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      ProviderScope(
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
    Finder field(String hint) => find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == hint);
    final key = field('API Key');
    final v2 = find.text('火山引擎 · 豆包语音 2.0');
    final v3 = find.text('火山引擎 · 豆包语音 3.0');
    await tester.tap(v2);
    await tester.pump();
    await tester.enterText(key, 'fixture-2');
    await tester.enterText(field(_v2.defaultPresetVoice), 'voice-2');
    await tester.tap(v3);
    await tester.pump();
    expect(tester.widget<TextField>(key).controller!.text, isEmpty);
    expect(tester.widget<TextField>(field(_v3.defaultPresetVoice)).controller!.text, isEmpty);
    await tester.enterText(key, 'fixture-3');
    await tester.enterText(field(_v3.defaultPresetVoice), 'voice-3');
    await tester.tap(v2);
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.widget<TextField>(key).controller!.text, 'fixture-2');
    expect(tester.widget<TextField>(field(_v2.defaultPresetVoice)).controller!.text, 'voice-2');
    expect(jsonDecode(secure[speechVoiceKeys.presetKeys]!), containsPair('doubao2', 'fixture-2'));
    expect(jsonDecode(secure[speechVoiceKeys.presetKeys]!), containsPair('doubao3', 'fixture-3'));
    final prefs = await SharedPreferences.getInstance();
    final plain = prefs.getString(speechVoiceKeys.plain)!;
    expect(plain, isNot(contains('fixture-')));
    expect(jsonDecode(plain)['presetVoices'], {'doubao2': 'voice-2', 'doubao3': 'voice-3'});
    await tester.pumpWidget(const SizedBox());
  });

  test('Doubao 2.0 decodes SSE through split UTF-8 and joins individually padded audio frames', () async {
    final client = MockClient.streaming((request, body) async {
      expect(request.method, 'POST');
      expect(request.url.toString(), 'https://openspeech.bytedance.com/api/v3/tts/unidirectional/sse');
      expect(request.headers['X-Api-Key'], 'fixture-2');
      expect(request.headers['X-Api-Resource-Id'], 'seed-tts-2.0');
      expect(request.headers['X-Api-Request-Id'], hasLength(36));
      expect(jsonDecode(utf8.decode(await body.toBytes())), {
        'req_params': {
          'text': _text,
          'speaker': 'zh_female_vv_uranus_bigtts',
          'audio_params': {'format': 'mp3', 'sample_rate': 24000},
        },
      });
      const reply =
          'event: 352\r\ndata: {"code":0,"data":"SQ=="}\r\n\r\n'
          'event: 351\ndata: {"code":0,"data":null,"sentence":{"text":"中文"}}\n\n'
          'event: 352\ndata: {"code":0,"data":"RDM="}\n\n'
          'event: 152\ndata: {"code":20000000,"data":null}\n\n';
      return http.StreamedResponse(Stream.fromIterable(utf8.encode(reply).map((byte) => [byte])), 200);
    });
    final audio = await fetchCompanionVoice(_v2, _text, client);
    expect(audio.ext, 'mp3');
    expect(audio.bytes, ascii.encode('ID3'));
  });

  test('Doubao 3.0 encodes the voice as one path segment and stops at the JSONL final event', () async {
    final response = StreamController<List<int>>();
    addTearDown(() => unawaited(response.close()));
    final client = MockClient.streaming((request, body) async {
      expect(request.method, 'POST');
      expect(request.url.host, 'voice.cn-beijing.volces.com');
      expect(request.url.pathSegments, ['api', 'v3', 'text-to-speech', 'speaker/a ?#', 'streaming']);
      expect(request.url.query, isEmpty);
      expect(request.headers['X-Api-Key'], 'fixture-3');
      expect(request.headers.containsKey('X-Api-Resource-Id'), isFalse);
      expect(jsonDecode(utf8.decode(await body.toBytes())), {'text': _text, 'model_id': 'doubao-seed-tts-3.0'});
      response.add(utf8.encode('{"event":"ready"}\n{"event":"audio","audio":"SUQ="}\n{"event":"ali'));
      response.add(utf8.encode('gnment"}\n{"event":"audio","audio":"Mw=="}\n$_done\n'));
      return http.StreamedResponse(response.stream, 200);
    });
    final settings = _v3.copyWith(presetVoices: {'doubao3': 'speaker/a ?#'});
    final audio = await fetchCompanionVoice(settings, _text, client, timeout: const Duration(seconds: 2));
    expect(audio.bytes, ascii.encode('ID3'));
    expect(response.hasListener, isFalse);
  });

  test('a stalled stream releases the subscription on timeout', () async {
    final response = StreamController<List<int>>();
    addTearDown(() => unawaited(response.close()));
    final client = MockClient.streaming((request, body) async {
      response.add(utf8.encode('{"event":"audio","audio":"SUQ="}\n'));
      return http.StreamedResponse(response.stream, 200);
    });
    await expectLater(
      fetchCompanionVoice(_v3, _text, client, timeout: const Duration(milliseconds: 50)),
      throwsA(isA<CompanionVoiceError>().having((e) => e.reason, 'reason', 'timeout')),
    );
    expect(response.hasListener, isFalse);
  });

  test('HTTP and transport failures do not expose text or keys', () async {
    for (final (client, reason) in [
      (MockClient((_) async => http.Response('private content', 401)), 'HTTP 401'),
      (MockClient((req) async => throw ArgumentError(req.headers['X-Api-Key'])), 'Doubao request failed'),
    ]) {
      await expectLater(
        fetchCompanionVoice(_v2, _text, client),
        throwsA(isA<CompanionVoiceError>().having((e) => e.reason, 'reason', reason)),
      );
    }
  });

  for (final (name, settings, reply) in [
    ('invalid JSON', _v2, 'data: private text\n'),
    ('service refusal', _v2, 'data: {"code":0,"data":"SUQz"}\ndata: {"code":45000000,"message":"private"}\n'),
    ('incomplete SSE', _v2, 'data: {"code":0,"data":"SUQz"}\n'),
    ('stream error', _v3, '{"event":"audio","audio":"SUQz"}\n{"event":"error","error":{"message":"private"}}\n'),
    ('invalid audio', _v3, '{"event":"audio","audio":"**"}\n$_done\n'),
    ('unsuccessful final', _v3, '{"event":"audio","audio":"SUQz"}\n{"event":"final","reason":"private"}\n'),
    ('incomplete JSONL', _v3, '{"event":"audio","audio":"SUQz"}\n'),
    ('empty', _v3, '$_done\n'),
  ]) {
    test('$name rejects partial playback without returning private service text', () async {
      final client = MockClient((_) async => http.Response(reply, 200));
      await expectLater(
        fetchCompanionVoice(settings, 'private', client),
        throwsA(isA<CompanionVoiceError>().having((e) => e.reason, 'reason', isNot(contains('private')))),
      );
    });
  }
}

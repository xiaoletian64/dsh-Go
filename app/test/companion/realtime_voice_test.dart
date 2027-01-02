import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/companion/companion_voice.dart';
import 'package:dsh_app/companion/companion_voice_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';

const _settings = CompanionVoiceSettings(
  source: CompanionVoiceSource.preset,
  preset: 'openai-realtime',
  presetKeys: {'openai-realtime': 'fixture'},
  presetVoices: {'openai-realtime': 'cedar'},
  presetStyle: '语气自然',
);
const _text = '请读原文。\n"hello"';
final _noHttp = MockClient((_) async => throw StateError('unexpected Speech API request'));

// Keep Dart's actual upgrade, frame handling and close behavior on loopback.
class _Loopback implements HttpClient {
  _Loopback(this.client, this.port);
  final HttpClient client;
  final int port;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri uri) {
    expect(uri.scheme, 'https');
    expect(uri.host, 'api.openai.com');
    expect(uri.path, '/v1/realtime');
    expect(uri.queryParameters, {'model': 'gpt-realtime-2.1-mini'});
    return client.openUrl(method, uri.replace(scheme: 'http', host: '127.0.0.1', port: port));
  }

  @override
  void close({bool force = false}) => client.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RealHttp extends HttpOverrides {}

Future<void> _run(void Function(WebSocket, Map) respond, Future<void> Function() action) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final finished = Completer<void>();
  server.listen((request) async {
    expect(request.headers.value(HttpHeaders.authorizationHeader), 'Bearer fixture');
    final socket = await WebSocketTransformer.upgrade(request);
    socket.add('{"type":"session.created"}');
    socket.listen((event) => respond(socket, jsonDecode(event as String) as Map), onDone: finished.complete);
  });
  try {
    await HttpOverrides.runZoned(
      action,
      createHttpClient: (context) => _Loopback(_RealHttp().createHttpClient(context), server.port),
    );
    await finished.future.timeout(const Duration(seconds: 3));
  } finally {
    await server.close(force: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Realtime is opt-in and keeps its own voice, API key and model protocol', () {
    expect(_settings.presetInfo.name, 'OpenAI Realtime');
    expect(_settings.presetInfo.voices.map((v) => v.id), containsAll(['marin', 'cedar', 'coral']));
    expect(_settings.presetInfo.voices.map((v) => v.id), isNot(contains('onyx')));
    expect(_settings.configured, isTrue);
    expect(_settings.copyWith(presetKeys: {'openai': 'legacy'}).configured, isFalse);
    expect(jsonEncode(_settings.plain()), isNot(contains('fixture')));
    expect(_settings.copyWith(preset: 'openai').resolved().source, CompanionVoiceSource.openai);
  });

  test('text and style are separate, only complete Realtime audio becomes a 24 kHz WAV', () async {
    await _run(
      (socket, event) {
        expect(event['type'], 'response.create');
        final response = event['response'] as Map;
        expect(response['conversation'], 'none');
        expect(response['output_modalities'], ['audio']);
        expect(response['instructions'], contains('语气自然'));
        expect(response['instructions'], isNot(contains(_text)));
        expect(response['input'].single['content'].single, {'type': 'input_text', 'text': _text});
        expect(response['audio']['output'], {
          'format': {'type': 'audio/pcm', 'rate': 24000},
          'voice': 'cedar',
        });
        socket
          ..add('{"type":"response.output_audio.delta","delta":"AQI="}')
          ..add('{"type":"response.output_audio.delta","delta":"AwQ="}')
          ..add('{"type":"response.output_audio.done"}')
          ..add('{"type":"response.done","response":{"status":"completed"}}');
      },
      () async {
        final audio = await fetchCompanionVoice(_settings, _text, _noHttp);
        expect(audio.ext, 'wav');
        expect(companionAudioKind(audio.bytes), 'wav');
        expect(ByteData.sublistView(audio.bytes).getUint32(24, Endian.little), 24000);
        expect(audio.bytes.skip(44), [1, 2, 3, 4]);
      },
    );
  });

  for (final last in [
    '{"type":"response.done","response":{"status":"incomplete"}}',
    '{"type":"error","error":{"message":"fixture"}}',
    '{"type":"response.output_audio.delta","delta":"bad payload fixture"}',
    null,
  ]) {
    test('rejects partial audio without disclosing provider content after $last', () async {
      await _run(
        (socket, event) {
          socket.add('{"type":"response.output_audio.delta","delta":"AQI="}');
          if (last != null) socket.add(last);
          unawaited(socket.close());
        },
        () async {
          await expectLater(
            fetchCompanionVoice(_settings, _text, _noHttp),
            throwsA(isA<CompanionVoiceError>().having((e) => e.reason, 'safe reason', isNot(contains('fixture')))),
          );
        },
      );
    });
  }

  test('stopping a pending preview closes its socket immediately', () async {
    final voice = CompanionVoice();
    final speaker = CompanionSpeaker(voice, () => _noHttp, () => throw StateError('no audio'));
    addTearDown(voice.dispose);
    addTearDown(speaker.dispose);
    await _run((socket, event) => speaker.stop(), () async {
      expect(await speaker.preview(_settings, _text), 'cancelled');
    });
  });
}

part of 'companion_voice_source.dart';

// The same API key authenticates listing and synthesis. Keep it on Breeze's
// own endpoint, including when a server replies with a redirect.
Future<Uint8List> _breezeRequest(http.Client client, String key, http.Request request, Duration timeout) async {
  request.followRedirects = false;
  request.headers['xi-api-key'] = key.trim();
  final response = await client.send(request).then(http.Response.fromStream).timeout(timeout);
  if (response.statusCode != 200) throw CompanionVoiceError('HTTP ${response.statusCode}');
  return response.bodyBytes;
}

typedef BreezeVoices = ({Map<String, String> names, String? next});

/// Only saved voices, requested explicitly on the voice settings page.
Future<BreezeVoices> fetchBreezeVoices(http.Client client, String apiKey, {String? next}) async {
  final url = Uri.https('api.breeze.blue', '/v1/voices', {'voice_type': 'personal', 'next_page_token': ?next});
  final bytes = await _breezeRequest(client, apiKey, http.Request('GET', url), companionVoiceTimeout);
  final json = jsonDecode(utf8.decode(bytes)) as Map;
  final names = <String, String>{};
  for (final voice in json['voices'] as List) {
    final id = voice['voice_id'] as String;
    final name = (voice['name'] as String?)?.trim();
    names[id] = name == null || name.isEmpty ? id : name;
  }
  return (names: names, next: json['has_more'] == true ? json['next_page_token'] as String? : null);
}

Future<CompanionVoiceAudio> _breezeVoice(
  CompanionVoiceSettings settings,
  String text,
  http.Client client,
  Duration timeout,
  Future<void>? _,
) async {
  final url = Uri(
    scheme: 'https',
    host: 'api.breeze.blue',
    pathSegments: ['v1', 'text-to-speech', settings.presetVoice.trim()],
    queryParameters: {'output_format': 'mp3'},
  );
  final style = settings.presetStyle.trim();
  final request = http.Request('POST', url)
    ..headers['content-type'] = 'application/json'
    ..bodyBytes = utf8.encode(jsonEncode({'text': text, if (style.isNotEmpty) 'instructions': style}));
  final bytes = await _breezeRequest(client, settings.presetKey, request, timeout);
  if (companionAudioKind(bytes) != 'mp3') throw const CompanionVoiceError('not audio');
  return CompanionVoiceAudio(bytes, 'mp3');
}

// Voice input: the platform bridge (a seam for tests).

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../speech/speech_settings.dart';
import '../voice/voice_bridge.dart';
import 'connection_state.dart';
import 'notify_state.dart' show appForegroundProvider, voiceCallOpenProvider;
import 'voice_settings.dart';

final voiceBridgeProvider = Provider<VoiceBridge>((ref) => MethodChannelVoiceBridge());

/// A minimized call still owns the microphone, including on the chat underneath it.
final voiceEntriesProvider = Provider<({bool input, bool call})>((ref) {
  if (ref.watch(voiceCallOpenProvider)) return (input: false, call: false);
  return ref.watch(callSettingsProvider.select((s) => (input: s.showInput, call: s.showCall)));
});

/// Asked once per page that shows them.
final voiceCapabilitiesProvider = FutureProvider.autoDispose<VoiceCapabilities>(
  (ref) => ref.watch(voiceBridgeProvider).capabilities(),
);

/// Preparation belongs to the Host. Only follow progress while settings are open.
final remoteSpeechCatalogProvider = FutureProvider.autoDispose<SpeechCatalog?>((ref) async {
  final host = ref.watch(activeConnectionProvider).asData?.value;
  if (host == null || !usesRemoteSpeech(host.kind) || !ref.watch(appForegroundProvider)) return null;
  final catalog = await host.client.speechCatalog();
  if (ref.mounted && (catalog?.providers.any((p) => p.preparing) ?? false)) {
    final timer = Timer(const Duration(seconds: 2), () => ref.invalidateSelf());
    ref.onDispose(timer.cancel);
  }
  return catalog;
}, retry: (_, _) => null);

/// Dictation into the composer is on (starting, listening or transcribing).
/// The chat page reports it; what waits for a quiet moment reads it.
class VoiceInputActiveController extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool active) {
    if (ref.mounted && active != state) state = active;
  }
}

final voiceInputActiveProvider = NotifierProvider<VoiceInputActiveController, bool>(VoiceInputActiveController.new);

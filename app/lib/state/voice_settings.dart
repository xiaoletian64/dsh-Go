import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'android_features.dart';
import 'connection_state.dart';
import 'hosts_state.dart';

/// How 语音输入 listens. [deepseek]: DeepSeek's recognizer (the signed-in account or
/// the API key); [cloud]: an OpenAI-compatible service set up in 设置 › 语音; auto
/// uses DeepSeek's when someone can pay for it, else as before.
enum VoiceMode { auto, deepseek, system, engine, cloud }

bool usesRemoteSpeech(HostKind? kind) => kind == HostKind.ssh || kind == HostKind.relay || kind == HostKind.direct;

/// [mode] as it works on HarmonyOS's own engine, which has no voice model: one
/// chosen for a remote host's recognizer is automatic here.
VoiceMode voiceModeOnHarmonyLocal(VoiceMode mode) => mode == VoiceMode.engine ? VoiceMode.auto : mode;

/// HarmonyOS, talking to its own engine, which has no voice model.
final harmonyLocalVoiceProvider = Provider<bool>(
  (ref) => ref.watch(operatingSystemProvider) == 'ohos' && ref.watch(activeHostProvider).isLocal,
);

/// Keep a preferred remote model on file, but show and use the recognizer
/// actually available on this host when returning to an iPhone or HarmonyOS.
final dictationModeProvider = Provider<VoiceMode>((ref) {
  final mode = ref.watch(voiceSettingsProvider);
  if (mode != VoiceMode.engine) return mode;
  if (ref.watch(operatingSystemProvider) == 'ios' && !usesRemoteSpeech(ref.watch(activeHostProvider).kind)) {
    return VoiceMode.system;
  }
  return ref.watch(harmonyLocalVoiceProvider) ? voiceModeOnHarmonyLocal(mode) : mode;
});

class VoiceSettingsController extends Notifier<VoiceMode> {
  static const preferenceKey = 'voice_recognition_mode';
  late Future<void> _loaded;
  late VoiceMode _saved;
  DshClient? _remote;
  ProviderSubscription<AsyncValue<HostConnection?>>? _hostChanges;

  // A phone/SSH preference is not permission to send audio to a Remote Host.
  bool allowsRemote(DshClient client) =>
      ref.mounted && identical(client, _remote) && identical(client, ref.read(activeConnectionProvider).value?.client);

  // Explicitly selecting this Host can replace an inherited engine preference.
  @override
  bool updateShouldNotify(VoiceMode previous, VoiceMode next) => previous != next || next == VoiceMode.engine;

  @override
  VoiceMode build() {
    // iOS initially offered only system dictation. Keep recordings there until
    // the person explicitly selects a different recognition mode.
    _saved = ref.watch(operatingSystemProvider) == 'ios' ? VoiceMode.system : VoiceMode.auto;
    _loaded = _load();
    return _saved;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted) return;
      final stored = prefs.getString(preferenceKey);
      _saved = VoiceMode.values.firstWhere((mode) => mode.name == stored, orElse: () => _saved);
      state = _saved;
    } catch (_) {
      // Keep the platform default if preferences are unreadable.
    }
  }

  Future<VoiceMode> ready() async {
    await _loaded;
    return ref.mounted ? state : _saved;
  }

  Future<void> setMode(VoiceMode mode, {DshClient? remote}) async {
    await _loaded;
    if (!ref.mounted) return;
    if (remote != null && mode == VoiceMode.engine) {
      if (!identical(ref.read(activeConnectionProvider).value?.client, remote)) return;
      // Even a weak listener registers a connection for ref.exists. Tavern
      // must not start the local runtime just by checking microphone settings.
      _hostChanges ??= ref.listen(activeConnectionProvider, (_, next) {
        if (!identical(next.value?.client, _remote)) {
          _clearRemote();
          state = _saved;
        }
      }, weak: true);
      _remote = remote;
      state = mode;
      return;
    }
    _clearRemote();
    _saved = mode;
    state = mode;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(preferenceKey, mode.name);
  }

  void _clearRemote() {
    _remote = null;
    _hostChanges?.close();
    _hostChanges = null;
  }
}

final voiceSettingsProvider = NotifierProvider<VoiceSettingsController, VoiceMode>(VoiceSettingsController.new);

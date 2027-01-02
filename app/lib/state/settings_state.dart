import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../companion/companion_mind.dart';
import '../desktop/platform.dart';
import '../performance/performance_state.dart';
import '../secrets/secure_storage.dart';
import '../themes/theme_pack.dart' show ThemeAssistantStyle;
import 'provider_keys.dart';
import 'read_list_epoch.dart';

/// User settings: the DeepSeek API key (and custom-provider keys, see
/// [ProviderKeyVault]) live in the Android Keystore-backed secure storage;
/// plain preferences go to SharedPreferences.
class AppSettings {
  const AppSettings({
    this.apiKey = '',
    this.themeMode = ThemeMode.system,
    this.autoStartLocal = true,
    this.autoStartLocalExplicit = true,
    this.stopOnTaskRemoval = false,
    this.autoApproveCommands = false,
    this.automaticDiagnostics = false,
    this.phoneStorage = false,
    this.webPhoneLayout = true,
    this.webHybridComposition = false,
    this.sidebarBrowser = false,
    this.chooseShareChat = false,
    this.chatSuggestions = true,
    this.showMessageTimes = false,
    this.hardwareEnterSends = false,
    this.hideReplyFork = false,
    this.hideReplyRegenerate = false,
    this.mobileWebEnterSends = false,
    this.queueDuringTurn = false,
    this.startNewChat = false,
    this.holdEmptyFieldToTalk = true,
    this.sendVoiceOnRelease = false,
    this.chatTextScale = 1.0,
    this.foldCompletedTurns = true,
    this.keepFoldedReplies = false,
    this.hideInlineThinking = false,
    this.jumpToReplyStart = false,
    this.liveProcessCount = defaultLiveProcessCount,
    this.foldAfterLines = 0,
    this.expandProcessDetails = false,
    this.translateOnExpand = false,
    this.chatFollowWindow = false,
    this.assistantAvatarSize = AssistantAvatarSize.standard,
    this.assistantStyle = ThemeAssistantStyle.plain,
    this.visualReplies = true,
    this.hiveAcross = true,
    this.hiveSeen = false,
    this.customProviderIds = const {},
    this.companionLightModel = 'deepseek-flash',
    this.companionPicked,
    this.companionTyped,
    this.loaded = false,
  });

  final String apiKey;
  final ThemeMode themeMode;

  /// Start the local DSH automatically when the app opens.
  final bool autoStartLocal;

  /// A stored user choice. Policy defaults never create this preference.
  final bool autoStartLocalExplicit;

  /// The implicit setting follows the startup host. An explicit choice applies to every launch.
  bool startsLocalOnLaunch({required bool remote}) => autoStartLocal && (!remote || autoStartLocalExplicit);

  /// Android only. Leaving the app visible in Recents keeps its local engine.
  final bool stopOnTaskRemoval;

  /// New local sessions use DSH's `danger-full-access` preset (commands run without asking).
  /// Off by default: there is no sandbox on Android, so each command escalation asks first.
  final bool autoApproveCommands;

  /// Explicit opt-in to sending content-free local failure facts to the model.
  final bool automaticDiagnostics;

  /// Mount the phone's shared storage at /sdcard in the Linux environment.
  final bool phoneStorage;

  /// Fit the embedded DSH Web to a phone (`assets/web/`). Off shows the
  /// official layout untouched, e.g. to check a plugin that restyles it.
  final bool webPhoneLayout;
  final bool webHybridComposition;
  final bool sidebarBrowser;

  /// Ask which native chat draft receives a regular share or opened file.
  final bool chooseShareChat;

  /// Show the fixed suggestion cards on the native chat's start page.
  final bool chatSuggestions;
  final bool showMessageTimes;

  /// Hardware Enter sends; Shift+Enter and the software keyboard still insert newlines.
  final bool hardwareEnterSends;
  final bool hideReplyFork;
  final bool hideReplyRegenerate;
  final bool mobileWebEnterSends;
  final bool holdEmptyFieldToTalk;
  final bool sendVoiceOnRelease;

  /// Ordinary composer sends in a running DSH chat wait for the next turn.
  final bool queueDuringTurn;
  final bool startNewChat;

  /// Applied after system scaling to chat content only, not the header or composer.
  final double chatTextScale;

  /// A normally finished turn folds its process into a summary above the answer.
  final bool foldCompletedTurns;
  final bool keepFoldedReplies;
  final bool hideInlineThinking;
  final bool jumpToReplyStart;

  /// Completed steps left outside a running turn's summary.
  static const defaultLiveProcessCount = 7;
  final int liveProcessCount;

  /// Preview height of long prompts and completed answers. Zero keeps the full body.
  final int foldAfterLines;

  /// In the native conversation only, while completed turns stay unfolded.
  final bool expandProcessDetails;

  /// Explicit taps on a native chat’s reasoning may use the Host translation service.
  final bool translateOnExpand;

  /// Desktop native chats use the whole pane instead of the fixed reading column.
  final bool chatFollowWindow;

  /// A local display preference, independent of the theme pack on disk.
  final double assistantAvatarSize;

  /// Only the default theme uses this override. Packs supply their own reply style.
  final ThemeAssistantStyle assistantStyle;

  /// Tell the local DSH it may answer with ```dsh-ui views (charts, cards,
  /// options): a section of the managed AGENTS.md, written at engine start.
  /// Off only drops the instructions; views that arrive are still drawn.
  final bool visualReplies;

  /// Agents on the person's devices may talk to each other. They do it through this phone,
  /// which is linked to all of them, so this is where it is decided.
  final bool hiveAcross;

  /// The person has been to the hive: from then on every conversation has the way back to it.
  final bool hiveSeen;

  /// Custom providers created on the local engine whose key is kept on the
  /// phone ([ProviderKeyVault]). Known at launch, before the engine runs, so
  /// the first-run gate can tell "has a model to talk to" without it.
  final Set<String> customProviderIds;
  final bool loaded;

  bool get hasApiKey => apiKey.trim().isNotEmpty;

  /// The DeepSeek model the companion uses in light mode (伙伴小屋 → 她的模型).
  final String companionLightModel;

  /// Another service's model picked for her instead; null for DeepSeek's own.
  final CompanionMind? companionPicked;

  /// The last one typed by hand (别的模型), there to come back to.
  final CompanionMind? companionTyped;

  /// What she thinks with on the phone.
  CompanionMind get companionMind =>
      companionPicked ?? CompanionMind.deepseek(apiKey: apiKey, model: companionLightModel);

  /// A DeepSeek key or a custom provider on the local engine.
  bool get hasModelAccess => hasApiKey || customProviderIds.isNotEmpty;

  AppSettings copyWith({
    String? apiKey,
    ThemeMode? themeMode,
    bool? autoStartLocal,
    bool? autoStartLocalExplicit,
    bool? stopOnTaskRemoval,
    bool? autoApproveCommands,
    bool? automaticDiagnostics,
    bool? phoneStorage,
    bool? webPhoneLayout,
    bool? webHybridComposition,
    bool? sidebarBrowser,
    bool? chooseShareChat,
    bool? chatSuggestions,
    bool? showMessageTimes,
    bool? hardwareEnterSends,
    bool? hideReplyFork,
    bool? hideReplyRegenerate,
    bool? mobileWebEnterSends,
    bool? queueDuringTurn,
    bool? startNewChat,
    bool? holdEmptyFieldToTalk,
    bool? sendVoiceOnRelease,
    double? chatTextScale,
    bool? foldCompletedTurns,
    bool? keepFoldedReplies,
    bool? hideInlineThinking,
    bool? jumpToReplyStart,
    int? liveProcessCount,
    int? foldAfterLines,
    bool? expandProcessDetails,
    bool? translateOnExpand,
    bool? chatFollowWindow,
    double? assistantAvatarSize,
    ThemeAssistantStyle? assistantStyle,
    bool? visualReplies,
    bool? hiveAcross,
    bool? hiveSeen,
    Set<String>? customProviderIds,
    String? companionLightModel,
    CompanionMind? Function()? companionPicked,
    CompanionMind? Function()? companionTyped,
    bool? loaded,
  }) => AppSettings(
    apiKey: apiKey ?? this.apiKey,
    themeMode: themeMode ?? this.themeMode,
    autoStartLocal: autoStartLocal ?? this.autoStartLocal,
    autoStartLocalExplicit: autoStartLocalExplicit ?? this.autoStartLocalExplicit,
    stopOnTaskRemoval: stopOnTaskRemoval ?? this.stopOnTaskRemoval,
    autoApproveCommands: autoApproveCommands ?? this.autoApproveCommands,
    automaticDiagnostics: automaticDiagnostics ?? this.automaticDiagnostics,
    phoneStorage: phoneStorage ?? this.phoneStorage,
    webPhoneLayout: webPhoneLayout ?? this.webPhoneLayout,
    webHybridComposition: webHybridComposition ?? this.webHybridComposition,
    sidebarBrowser: sidebarBrowser ?? this.sidebarBrowser,
    chooseShareChat: chooseShareChat ?? this.chooseShareChat,
    chatSuggestions: chatSuggestions ?? this.chatSuggestions,
    showMessageTimes: showMessageTimes ?? this.showMessageTimes,
    hardwareEnterSends: hardwareEnterSends ?? this.hardwareEnterSends,
    hideReplyFork: hideReplyFork ?? this.hideReplyFork,
    hideReplyRegenerate: hideReplyRegenerate ?? this.hideReplyRegenerate,
    mobileWebEnterSends: mobileWebEnterSends ?? this.mobileWebEnterSends,
    queueDuringTurn: queueDuringTurn ?? this.queueDuringTurn,
    startNewChat: startNewChat ?? this.startNewChat,
    holdEmptyFieldToTalk: holdEmptyFieldToTalk ?? this.holdEmptyFieldToTalk,
    sendVoiceOnRelease: sendVoiceOnRelease ?? this.sendVoiceOnRelease,
    chatTextScale: chatTextScale ?? this.chatTextScale,
    foldCompletedTurns: foldCompletedTurns ?? this.foldCompletedTurns,
    keepFoldedReplies: keepFoldedReplies ?? this.keepFoldedReplies,
    hideInlineThinking: hideInlineThinking ?? this.hideInlineThinking,
    jumpToReplyStart: jumpToReplyStart ?? this.jumpToReplyStart,
    liveProcessCount: liveProcessCount ?? this.liveProcessCount,
    foldAfterLines: foldAfterLines ?? this.foldAfterLines,
    expandProcessDetails: expandProcessDetails ?? this.expandProcessDetails,
    translateOnExpand: translateOnExpand ?? this.translateOnExpand,
    chatFollowWindow: chatFollowWindow ?? this.chatFollowWindow,
    assistantAvatarSize: assistantAvatarSize ?? this.assistantAvatarSize,
    assistantStyle: assistantStyle ?? this.assistantStyle,
    visualReplies: visualReplies ?? this.visualReplies,
    hiveAcross: hiveAcross ?? this.hiveAcross,
    hiveSeen: hiveSeen ?? this.hiveSeen,
    customProviderIds: customProviderIds ?? this.customProviderIds,
    companionLightModel: companionLightModel ?? this.companionLightModel,
    companionPicked: companionPicked == null ? this.companionPicked : companionPicked(),
    companionTyped: companionTyped == null ? this.companionTyped : companionTyped(),
    loaded: loaded ?? this.loaded,
  );
}

abstract final class AssistantAvatarSize {
  static const standard = 24.0;
  static const min = 16.0;
  static const max = 64.0;
}

/// Settings show the logical bodyLarge size; preferences keep the original ratio.
abstract final class ChatTextSize {
  static const base = 16.0;
  static const min = 8;
  static const max = 32;

  static bool isValidScale(double scale) => scale.isFinite && scale >= min / base && scale <= max / base;
}

typedef _Credentials = ({String apiKey, Set<String> providerIds, CompanionMind? picked, CompanionMind? typed});

class SettingsController extends Notifier<AppSettings> {
  static const _apiKeyKey = 'deepseek_api_key';
  static const _themeKey = 'theme_mode';
  static const _autoStartKey = 'auto_start_local';
  static const _stopOnRemovalKey = 'stop_on_task_removal';
  static const _autoApproveKey = 'auto_approve_commands';
  static const _automaticDiagnosticsKey = 'automatic_diagnostics';
  static const _phoneStorageKey = 'phone_storage';
  static const _webPhoneLayoutKey = 'web_phone_layout';
  static const _webHybridKey = 'web_hybrid_composition';
  static const _sidebarBrowserKey = 'sidebar_browser';
  static const _chooseShareChatKey = 'choose_share_chat';
  static const _chatSuggestionsKey = 'chat_suggestions';
  static const _showMessageTimesKey = 'show_message_times';
  static const _holdEmptyFieldKey = 'hold_empty_field_to_talk';
  static const _sendVoiceOnReleaseKey = 'send_voice_on_release';
  static const _queueDuringTurnKey = 'queue_during_turn';
  static const startNewChatKey = 'start_new_chat_on_launch';
  static const _hardwareEnterKey = 'hardware_enter_sends';
  static const _hideReplyForkKey = 'hide_reply_fork';
  static const _hideReplyRegenerateKey = 'hide_reply_regenerate';
  static const _mobileWebEnterKey = 'mobile_web_enter_sends';
  static const _chatTextScaleKey = 'chat_text_scale';
  static const _foldTurnsKey = 'fold_completed_turns';
  static const _keepFoldedRepliesKey = 'keep_folded_replies';
  static const _hideInlineThinkingKey = 'hide_inline_thinking';
  static const _jumpToReplyStartKey = 'jump_to_reply_start';
  static const _liveProcessCountKey = 'live_process_count';
  static const _foldAfterLinesKey = 'chat_fold_after_lines';
  static const foldLineOptions = [0, 4, 8, 12];
  static const _expandDetailsKey = 'expand_process_details';
  static const _translateOnExpandKey = 'translate_on_expand';
  static const _chatFollowWindowKey = 'chat_follow_window';
  static const _assistantAvatarSizeKey = 'assistant_avatar_size';
  static const _assistantStyleKey = 'assistant_reply_style';
  static const assistantStyles = [ThemeAssistantStyle.plain, ThemeAssistantStyle.card, ThemeAssistantStyle.leftRule];
  static const _visualRepliesKey = 'visual_replies';
  static const _hiveAcrossKey = 'hive_across';
  static const _hiveSeenKey = 'hive_seen';
  static const _companionLightModelKey = 'companion_light_model';
  // In the secure storage whole: they carry a key or a service's own headers.
  static const _companionPickedKey = 'companion_mind';
  static const _companionTypedKey = 'companion_mind_typed';
  static const _secure = AppSecureStorage();
  late Future<void> _loaded;

  Future<void> get ready => _loaded;

  @override
  AppSettings build() {
    ref.listen(performanceDefaultsProvider.select((p) => p.autoStartLocal), (_, next) {
      if (!state.autoStartLocalExplicit) state = state.copyWith(autoStartLocal: next);
    });
    _loaded = _load();
    return const AppSettings(autoStartLocalExplicit: false);
  }

  // A damaged profile should not discard unrelated credentials or block startup.
  static CompanionMind? _mind(String? stored, Map<String, String> providerKeys) {
    if (stored == null) return null;
    try {
      return CompanionMind.fromJson(jsonDecode(stored) as Map<String, Object?>, providerKeys);
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  Future<_Credentials> _readCredentials(ProviderKeyVault vault) async {
    if (vault is SecureProviderKeyVault && vault.sharesAppSecureStorage) {
      try {
        final all = await _secure.readAll();
        final keys = SecureProviderKeyVault.extractProviderKeys(all);
        return (
          apiKey: all[_apiKeyKey] ?? '',
          providerIds: keys.keys.toSet(),
          picked: _mind(all[_companionPickedKey], keys),
          typed: _mind(all[_companionTypedKey], keys),
        );
      } catch (_) {
        // Keystore `readAll` failed (e.g. a corrupted entry); still try the
        // primary API key alone so the user does not lose access unnecessarily.
        var apiKey = '';
        try {
          apiKey = await _secure.read(key: _apiKeyKey) ?? '';
        } catch (_) {
          // Keystore unavailable or corrupted; the user can re-enter the key.
        }
        return (apiKey: apiKey, providerIds: const <String>{}, picked: null, typed: null);
      }
    }
    Future<String?> read(String key) => _secure.read(key: key).then<String?>((v) => v, onError: (Object _) => null);
    final (apiKey, keys, picked, typed) = await (
      read(_apiKeyKey),
      vault.readAll().catchError((Object _) => const <String, String>{}),
      read(_companionPickedKey),
      read(_companionTypedKey),
    ).wait;
    return (
      apiKey: apiKey ?? '',
      providerIds: keys.keys.toSet(),
      picked: _mind(picked, keys),
      typed: _mind(typed, keys),
    );
  }

  Future<void> _load() async {
    final vault = ref.read(providerKeyVaultProvider);
    final credsFuture = _readCredentials(vault);
    final perfFuture = performanceReady(ref).catchError((Object _) {});
    final prefsFuture = SharedPreferences.getInstance().then<SharedPreferences?>(
      (p) => p,
      // Preferences unavailable or corrupted; defaults still let the app finish startup.
      onError: (Object _) => null,
    );
    final results = await Future.wait<Object?>([credsFuture, prefsFuture, perfFuture]);
    if (!ref.mounted) return;
    final creds = results[0]! as _Credentials;
    final prefs = results[1] as SharedPreferences?;
    final explicitAutoStart = prefs?.containsKey(_autoStartKey) ?? false;
    final scale = prefs?.get(_chatTextScaleKey);
    final lines = prefs?.get(_foldAfterLinesKey);
    final count = prefs?.get(_liveProcessCountKey);
    final avatarSize = prefs?.get(_assistantAvatarSizeKey);
    state = AppSettings(
      apiKey: creds.apiKey,
      themeMode: ThemeMode.values.firstWhere(
        (m) => m.name == prefs?.getString(_themeKey),
        orElse: () => ThemeMode.system,
      ),
      autoStartLocal: prefs?.getBool(_autoStartKey) ?? ref.read(performanceDefaultsProvider).autoStartLocal,
      autoStartLocalExplicit: explicitAutoStart,
      stopOnTaskRemoval: prefs?.getBool(_stopOnRemovalKey) ?? false,
      autoApproveCommands: prefs?.getBool(_autoApproveKey) ?? false,
      automaticDiagnostics: prefs?.getBool(_automaticDiagnosticsKey) ?? false,
      phoneStorage: prefs?.getBool(_phoneStorageKey) ?? false,
      webPhoneLayout: prefs?.getBool(_webPhoneLayoutKey) ?? true,
      webHybridComposition: prefs?.getBool(_webHybridKey) ?? false,
      sidebarBrowser: prefs?.getBool(_sidebarBrowserKey) ?? false,
      chooseShareChat: prefs?.getBool(_chooseShareChatKey) ?? false,
      chatSuggestions: prefs?.getBool(_chatSuggestionsKey) ?? true,
      showMessageTimes: prefs?.getBool(_showMessageTimesKey) ?? false,
      startNewChat: prefs?.getBool(startNewChatKey) ?? false,
      queueDuringTurn: prefs?.getBool(_queueDuringTurnKey) ?? false,
      // A computer's keyboard: Enter sends, Shift+Enter breaks the line.
      hardwareEnterSends: prefs?.getBool(_hardwareEnterKey) ?? isDesktop,
      hideReplyFork: prefs?.getBool(_hideReplyForkKey) ?? false,
      hideReplyRegenerate: prefs?.getBool(_hideReplyRegenerateKey) ?? false,
      mobileWebEnterSends: prefs?.getBool(_mobileWebEnterKey) ?? false,
      holdEmptyFieldToTalk: prefs?.getBool(_holdEmptyFieldKey) ?? true,
      sendVoiceOnRelease: prefs?.getBool(_sendVoiceOnReleaseKey) ?? false,
      chatTextScale: scale is double && ChatTextSize.isValidScale(scale) ? scale : 1.0,
      foldCompletedTurns: prefs?.getBool(_foldTurnsKey) ?? true,
      keepFoldedReplies: prefs?.getBool(_keepFoldedRepliesKey) ?? false,
      hideInlineThinking: prefs?.getBool(_hideInlineThinkingKey) ?? false,
      jumpToReplyStart: prefs?.getBool(_jumpToReplyStartKey) ?? false,
      liveProcessCount: count is int && count >= 0 ? count : AppSettings.defaultLiveProcessCount,
      foldAfterLines: lines is int && foldLineOptions.contains(lines) ? lines : 0,
      expandProcessDetails: prefs?.getBool(_expandDetailsKey) ?? false,
      translateOnExpand: prefs?.getBool(_translateOnExpandKey) ?? false,
      chatFollowWindow: prefs?.getBool(_chatFollowWindowKey) ?? false,
      assistantStyle: assistantStyles.asNameMap()[prefs?.get(_assistantStyleKey)] ?? ThemeAssistantStyle.plain,
      assistantAvatarSize:
          avatarSize is double && avatarSize >= AssistantAvatarSize.min && avatarSize <= AssistantAvatarSize.max
          ? avatarSize
          : AssistantAvatarSize.standard,
      visualReplies: prefs?.getBool(_visualRepliesKey) ?? true,
      hiveAcross: prefs?.getBool(_hiveAcrossKey) ?? true,
      hiveSeen: prefs?.getBool(_hiveSeenKey) ?? false,
      customProviderIds: creds.providerIds,
      companionLightModel: prefs?.getString(_companionLightModelKey) ?? const AppSettings().companionLightModel,
      companionPicked: creds.picked,
      companionTyped: creds.typed,
      loaded: true,
    );
  }

  /// Takes the keys in again once the saved credentials were cleared
  /// (credential_recovery.dart). Only the keys: invalidating this provider would
  /// drop [AppSettings.loaded] and the whole app back to the splash.
  Future<void> reloadCredentials() async {
    await _loaded;
    if (!ref.mounted) return;
    final creds = await _readCredentials(ref.read(providerKeyVaultProvider));
    if (!ref.mounted) return;
    state = state.copyWith(
      apiKey: creds.apiKey,
      customProviderIds: creds.providerIds,
      companionPicked: () => creds.picked,
      companionTyped: () => creds.typed,
    );
  }

  /// Keeps [key] for the local engine's custom provider [id] (see
  /// [ProviderKeyVault]).
  Future<void> saveProviderKey(String id, String key) async {
    ref.read(readListCredentialEpochProvider.notifier).advance();
    await ref.read(providerKeyVaultProvider).write(id, key);
    state = state.copyWith(
      customProviderIds: {...state.customProviderIds, id},
      companionPicked: () => _borrowed(id)?.copyWith(apiKey: key) ?? state.companionPicked,
    );
  }

  Future<void> removeProviderKey(String id) async {
    ref.read(readListCredentialEpochProvider.notifier).advance();
    await ref.read(providerKeyVaultProvider).delete(id);
    state = state.copyWith(
      customProviderIds: {...state.customProviderIds}..remove(id),
      companionPicked: () => _borrowed(id)?.copyWith(apiKey: '') ?? state.companionPicked,
    );
  }

  /// What she thinks with, when its key is the provider [id]'s.
  CompanionMind? _borrowed(String id) => state.companionPicked?.keyRef == id ? state.companionPicked : null;

  /// The provider [id] was edited on this phone's engine: one she borrows
  /// moves with it, so its key never goes to the address it left.
  Future<void> followProvider(
    String id, {
    required ProviderApi api,
    required String baseUrl,
    Map<String, String>? headers,
  }) async {
    final mind = _borrowed(id);
    if (mind == null) return;
    await (companionSpeaks(api)
        ? setCompanionMind(mind.copyWith(api: api, baseUrl: baseUrl, headers: headers))
        : setCompanionLightModel(state.companionLightModel));
  }

  Future<void> setApiKey(String key) async {
    ref.read(readListCredentialEpochProvider.notifier).advance();
    final trimmed = key.trim();
    if (trimmed.isEmpty) {
      await _secure.delete(key: _apiKeyKey);
    } else {
      await _secure.write(key: _apiKeyKey, value: trimmed);
    }
    state = state.copyWith(apiKey: trimmed);
  }

  Future<bool> setThemeMode(ThemeMode mode) async {
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setString(_themeKey, mode.name);
    state = state.copyWith(themeMode: mode);
    return saved;
  }

  Future<void> setAutoApproveCommands(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoApproveKey, value);
    state = state.copyWith(autoApproveCommands: value);
  }

  Future<void> setAutomaticDiagnostics(bool value) async {
    await _loaded;
    if (!ref.mounted) return;
    // Revocation is immediate; enabling must not start a paid request before
    // its opt-in is durably saved. Storage exceptions fail closed too.
    if (!value) state = state.copyWith(automaticDiagnostics: false);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setBool(_automaticDiagnosticsKey, value)) {
        throw StateError('automatic_diagnostics_store_failed');
      }
      if (ref.mounted && value) state = state.copyWith(automaticDiagnostics: true);
    } catch (_) {
      if (ref.mounted) state = state.copyWith(automaticDiagnostics: false);
      rethrow;
    }
  }

  Future<void> setPhoneStorage(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_phoneStorageKey, value);
    state = state.copyWith(phoneStorage: value);
  }

  Future<bool> setChatTextScale(double value) async {
    if (!ChatTextSize.isValidScale(value)) return false;
    if (!state.loaded) await _loaded;
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setDouble(_chatTextScaleKey, value);
    if (ref.mounted) state = state.copyWith(chatTextScale: value);
    return saved;
  }

  /// Back to DeepSeek's own [model].
  Future<void> setCompanionLightModel(String model) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_companionLightModelKey, model);
    if (state.companionPicked != null) await _secure.delete(key: _companionPickedKey);
    state = state.copyWith(companionLightModel: model, companionPicked: () => null);
  }

  /// She thinks with [mind] from her next round on; one [typed] by hand is kept to come back to.
  Future<void> setCompanionMind(CompanionMind mind, {bool typed = false}) async {
    final stored = jsonEncode(mind.toJson());
    await _secure.write(key: _companionPickedKey, value: stored);
    if (typed) await _secure.write(key: _companionTypedKey, value: stored);
    state = state.copyWith(companionPicked: () => mind, companionTyped: typed ? () => mind : null);
  }

  Future<bool> setAssistantStyle(ThemeAssistantStyle style) async {
    if (!state.loaded) await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(assistantStyle: style);
    return (await SharedPreferences.getInstance()).setString(_assistantStyleKey, style.name);
  }

  Future<bool> setAssistantAvatarSize(double size) async {
    if (!state.loaded) await _loaded;
    if (!ref.mounted) return false;
    // A previous write may have failed after the slider changed on screen.
    if (state.assistantAvatarSize != size) state = state.copyWith(assistantAvatarSize: size);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setDouble(_assistantAvatarSizeKey, size);
  }

  Future<bool> setFoldAfterLines(int value) async {
    if (!state.loaded) await _loaded;
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setInt(_foldAfterLinesKey, value);
    if (ref.mounted) state = state.copyWith(foldAfterLines: value);
    return saved;
  }

  Future<bool> setLiveProcessCount(int value) async {
    if (value < 0) return false;
    if (!state.loaded) await _loaded;
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setInt(_liveProcessCountKey, value);
    if (ref.mounted) state = state.copyWith(liveProcessCount: value);
    return saved;
  }

  Future<bool> setKeepFoldedReplies(bool value) async {
    if (!state.loaded) await _loaded;
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setBool(_keepFoldedRepliesKey, value);
    if (ref.mounted) state = state.copyWith(keepFoldedReplies: value);
    return saved;
  }

  Future<bool> setHideInlineThinking(bool value) async {
    if (!state.loaded) await _loaded;
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setBool(_hideInlineThinkingKey, value);
    if (ref.mounted) state = state.copyWith(hideInlineThinking: value);
    return saved;
  }

  Future<bool> setJumpToReplyStart(bool value) async {
    if (!state.loaded) await _loaded;
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setBool(_jumpToReplyStartKey, value);
    if (ref.mounted) state = state.copyWith(jumpToReplyStart: value);
    return saved;
  }

  Future<bool> setExpandProcessDetails(bool value) async {
    if (!state.loaded) await _loaded;
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setBool(_expandDetailsKey, value);
    if (ref.mounted) state = state.copyWith(expandProcessDetails: value);
    return saved;
  }

  Future<bool> setTranslateOnExpand(bool value) async {
    if (!state.loaded) await _loaded;
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setBool(_translateOnExpandKey, value);
    if (ref.mounted) state = state.copyWith(translateOnExpand: value);
    return saved;
  }

  Future<bool> setChatFollowWindow(bool value) async {
    if (!state.loaded) await _loaded;
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setBool(_chatFollowWindowKey, value);
    if (ref.mounted) state = state.copyWith(chatFollowWindow: value);
    return saved;
  }

  Future<bool> setFoldCompletedTurns(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setBool(_foldTurnsKey, value);
    state = state.copyWith(foldCompletedTurns: value);
    return saved;
  }

  /// Takes effect at the next engine start (the instructions live in the
  /// managed AGENTS.md, written before DSH starts).
  Future<void> setVisualReplies(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_visualRepliesKey, value);
    state = state.copyWith(visualReplies: value);
  }

  Future<void> setHiveAcross(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_hiveAcrossKey, value);
    state = state.copyWith(hiveAcross: value);
  }

  Future<void> markHiveSeen() async {
    if (state.hiveSeen) return;
    state = state.copyWith(hiveSeen: true);
    await (await SharedPreferences.getInstance()).setBool(_hiveSeenKey, true);
  }

  Future<bool> setWebPhoneLayout(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setBool(_webPhoneLayoutKey, value);
    state = state.copyWith(webPhoneLayout: value);
    return saved;
  }

  Future<bool> setChooseShareChat(bool value) async {
    await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(chooseShareChat: value);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(_chooseShareChatKey, value);
  }

  Future<void> setWebHybridComposition(bool value) async {
    await _loaded;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_webHybridKey, value);
    if (ref.mounted) state = state.copyWith(webHybridComposition: value);
  }

  Future<void> setSidebarBrowser(bool value) async {
    await _loaded;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_sidebarBrowserKey, value);
    if (ref.mounted) state = state.copyWith(sidebarBrowser: value);
  }

  Future<bool> setStartNewChat(bool value) async {
    await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(startNewChat: value);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(startNewChatKey, value);
  }

  Future<bool> setQueueDuringTurn(bool value) async {
    await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(queueDuringTurn: value);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(_queueDuringTurnKey, value);
  }

  Future<bool> setHardwareEnterSends(bool value) async {
    await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(hardwareEnterSends: value);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(_hardwareEnterKey, value);
  }

  Future<bool> setMobileWebEnterSends(bool value) async {
    await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(mobileWebEnterSends: value);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(_mobileWebEnterKey, value);
  }

  Future<bool> setHideReplyFork(bool value) async {
    await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(hideReplyFork: value);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(_hideReplyForkKey, value);
  }

  Future<bool> setHideReplyRegenerate(bool value) async {
    await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(hideReplyRegenerate: value);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(_hideReplyRegenerateKey, value);
  }

  Future<bool> setHoldEmptyFieldToTalk(bool value) async {
    await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(holdEmptyFieldToTalk: value);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(_holdEmptyFieldKey, value);
  }

  Future<bool> setSendVoiceOnRelease(bool value) async {
    await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(sendVoiceOnRelease: value);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(_sendVoiceOnReleaseKey, value);
  }

  Future<bool> setShowMessageTimes(bool value) async {
    await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(showMessageTimes: value);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(_showMessageTimesKey, value);
  }

  Future<bool> setChatSuggestions(bool value) async {
    await _loaded;
    if (!ref.mounted) return false;
    state = state.copyWith(chatSuggestions: value);
    final prefs = await SharedPreferences.getInstance();
    return prefs.setBool(_chatSuggestionsKey, value);
  }

  Future<void> setAutoStartLocal(bool value) async {
    await _loaded;
    if (!ref.mounted) return;
    state = state.copyWith(autoStartLocal: value, autoStartLocalExplicit: true);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoStartKey, value);
  }

  Future<void> setStopOnTaskRemoval(bool value) async {
    await _loaded;
    if (!ref.mounted) return;
    state = state.copyWith(stopOnTaskRemoval: value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_stopOnRemovalKey, value);
  }
}

final settingsProvider = NotifierProvider<SettingsController, AppSettings>(SettingsController.new);

// User actions from the floating pet. Offers pin the host, connection and
// generation and the selected engine. Both DSH and external questions use
// their regular chat controller. No background host is selected here.
import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import '../state/agent_activity_state.dart';
import '../state/agent_backend_state.dart';
import '../state/attachments.dart';
import '../state/chat_state.dart';
import '../state/compose_inbox.dart';
import '../state/connection_state.dart';
import '../state/hosts_state.dart';
import '../state/notify_state.dart';
import '../state/read_list_identity.dart' show selectedHostConnection;
import '../state/sessions_state.dart';
import '../voice/voice_model_assets.dart';
import 'overlay_channel.dart';
import 'pet_prefs.dart';
import 'pet_signals.dart';
import 'pet_state.dart';

/// Unlike persisted host preferences, an action must never decode malformed
/// input as permission to act on the local engine.
HostRef? petActionHost(Object? raw) {
  if (raw is! String) return null;
  try {
    final m = jsonDecode(raw);
    if (m is! Map || m['id'] is! String || (m['id'] as String).isEmpty) return null;
    return switch (m['kind']) {
      'local' when m['id'] == 'local' => HostRef.local,
      'ssh' => HostRef.ssh(m['id'] as String),
      'direct' => HostRef.direct(m['id'] as String),
      'relay' => HostRef.relay(m['id'] as String),
      'computer' => HostRef.computer(m['id'] as String),
      _ => null,
    };
  } catch (_) {
    return null;
  }
}

final petHostChoicesProvider = Provider<List<PetHostChoice>>((ref) {
  final current = ref.watch(activeHostProvider);
  final hosts = <(HostRef, String)>[
    (HostRef.local, appL10n.commonThisPhone),
    for (final h in ref.watch(hostsProvider).ssh)
      if (h.hostKeyFingerprint != null) (HostRef.ssh(h.id), hostLabel(HostKind.ssh, h.name)),
    for (final h in ref.watch(relayAccountProvider).value?.hosts ?? <RelayHost>[])
      if (h.trust == RelayTrust.pinned) (HostRef.relay(h.id, name: h.name), hostLabel(HostKind.relay, h.name)),
  ];
  return [for (final (host, label) in hosts) PetHostChoice(host, snippet(label, max: 40)!, current: host == current)];
});

class _AskOffer {
  _AskOffer(
    this.id,
    this.host,
    this.connection,
    this.generation,
    this.sessionId, {
    required this.allowFresh,
    required this.screenshot,
    this.backend,
    this.conversation,
  });
  final int id;
  final HostRef host;
  final HostConnection? connection;
  final MuxGeneration? generation;
  String? sessionId;
  final bool allowFresh;
  final bool screenshot;
  final String? backend;
  int? conversation;
  String? created;
}

class PetOverlayActions {
  PetOverlayActions(this.ref);
  final Ref ref;
  _AskOffer? _offer;
  int _next = 0;
  bool _sending = false;

  HostConnection? _connection(HostRef host) => selectedHostConnection(ref.read(activeConnectionProvider), host);

  bool _current(_AskOffer offer) =>
      ref.mounted &&
      ref.read(activeHostProvider) == offer.host &&
      ((!offer.allowFresh && offer.backend == null) || ref.read(activeAgentBackendProvider) == offer.backend) &&
      identical(_connection(offer.host), offer.connection) &&
      identical(offer.connection?.client.mux.generation, offer.generation);

  Future<Object?> handle(MethodCall call) async {
    final args = call.arguments is Map ? call.arguments as Map : const {};
    switch (call.method) {
      case 'touch':
        // The floating pet touched: as a touch on the chat page's (it wakes, sleep waits again).
        ref.read(petInteractionProvider.notifier).touch();
        return null;
      case 'askTarget':
        return _target(args);
      case 'ask':
        return _send(args);
      case 'answer':
        final host = petActionHost(args['host']);
        final event = args['eventId'];
        final session = args['sessionId'];
        final token = args['token'];
        final decision = switch (args['decision']) {
          'allow' => ApprovalDecision.allowOnce,
          'reject' => ApprovalDecision.reject,
          _ => null,
        };
        final kind = args['kind'];
        if (host == null ||
            event is! String ||
            session is! String ||
            token is! int ||
            (kind != 'approval' && kind != 'question') ||
            (kind == 'approval' && decision == null) ||
            (kind == 'question' && args['choice'] is! String)) {
          return {'result': 'failed'};
        }
        final result = await ref
            .read(chatAlertsProvider.notifier)
            .answerFromPet(
              host,
              event,
              sessionId: session,
              token: token,
              decision: kind == 'approval' ? decision : null,
              choice: kind == 'question' ? args['choice'] as String : null,
            );
        return {'result': result.name};
      case 'transcribe':
        return _transcribe(args['wav']);
      case 'switchHost':
        final host = petActionHost(args['host']);
        if (host == null || !ref.read(petHostChoicesProvider).any((h) => h.host == host)) return false;
        ref.read(activeHostProvider.notifier).select(host);
        _offer = null;
        return true;
      case 'stop':
        final host = petActionHost(args['host']);
        final session = args['sessionId'];
        if (host != ref.read(activeHostProvider) || session is! String) return false;
        final target = ref.read(petStateProvider).target;
        if (target != PetTarget(host!, session) || agentTarget(host, session) != null) return false;
        final chat = ref.read(chatProvider(session).notifier);
        if (!await chat.waitForSync() || !ref.mounted || ref.read(activeHostProvider) != host) return false;
        final returned = await chat.cancel();
        if (ref.mounted) {
          for (final prompt in returned) {
            ref
                .read(composeInboxProvider.notifier)
                .push(ComposeRequest(text: prompt.text, attachments: prompt.attachments));
          }
        }
        return true;
      default:
        return null;
    }
  }

  Future<Map<String, Object?>?> _target(Map args) async {
    final host = ref.read(activeHostProvider);
    final reply = args.containsKey('sessionId');
    final screenshot = args['screenshot'] == true;
    final id = args['sessionId'];
    final requested = id is String ? agentTarget(host, id) : null;
    final backend = reply ? requested?.backend : ref.read(activeAgentBackendProvider);
    // Null leaves Android's protected, unsent DSH screenshot draft in charge.
    if (screenshot && backend == null) return null;
    final agent = backend == null ? null : ref.read(agentChatProvider);
    final connection = _connection(host);
    final generation = connection?.client.mux.generation;
    final pet = agent == null ? ref.read(petStateProvider).target : null;
    final targetHost = reply ? petActionHost(args['host']) : pet?.host;
    final targetId = reply ? id : pet?.sessionId;
    final sessions = agent == null
        ? ref.read(sessionsProvider).value ?? const <SessionSummary>[]
        : const <SessionSummary>[];
    final session = targetHost == host
        ? sessions.where((s) => s.sessionId == targetId && !s.running && s.agentAvailable).firstOrNull
        : null;
    final agentReply = requested != null &&
        targetHost == host &&
        requested.backend == ref.read(activeAgentBackendProvider) &&
        requested.id == agent?.sessionId;
    if (reply && !agentReply && session == null) {
      _offer = null;
      return {'problem': appL10n.petActionTargetChanged};
    }
    final offer = _AskOffer(
      ++_next,
      host,
      connection,
      generation,
      agent?.sessionId ?? session?.sessionId,
      allowFresh: !reply,
      screenshot: screenshot,
      backend: backend,
      conversation: agent?.conversation,
    );
    _offer = offer;
    if (screenshot) await ref.read(petPrefsProvider.notifier).ready;
    if (!ref.mounted) return null;
    final voice = await _voice();
    if (!ref.mounted) return null;
    final label = snippet(connection?.label ?? hostLabel(host.kind, host.name), max: 40)!;
    String line(String title) => backend == null ? '$title · $label' : '$backend · $label · $title';
    return {
      'offer': offer.id,
      if (screenshot) ...{'screenshot': true, 'preferFresh': !ref.read(petPrefsProvider).screenshotHere},
      if (offer.allowFresh) 'fresh': {'host': host.encode(), 'line': line(appL10n.commonNewChat)},
      if (offer.sessionId != null)
        'current': {
          'host': host.encode(),
          'sessionId': offer.sessionId,
          'line': line(snippet(agent?.title ?? session?.title, max: 20) ?? appL10n.commonUntitledChat),
        },
      if (connection == null || (backend == null && generation == null)) 'problem': appL10n.commonEngineUnreachable,
      'voice': ref.read(localConnectionProvider).value?.client.mux.generation == null
          ? 'off'
          : voice == null
          ? 'missing'
          : 'ready',
    };
  }

  Future<Map<String, Object?>> _send(Map args) async {
    Map<String, Object?> problem(String text) => {'problem': text};
    final offer = _offer;
    final text = args['text'];
    final fresh = args['fresh'] == true;
    if (_sending) return problem(appL10n.petActionSending);
    if (offer == null ||
        args['offer'] != offer.id ||
        !_current(offer) ||
        petActionHost(args['host']) != offer.host ||
        (fresh && !offer.allowFresh) ||
        (!fresh && args['sessionId'] != offer.sessionId) ||
        (!fresh && offer.sessionId == null)) {
      return problem(appL10n.petActionTargetChanged);
    }
    if (offer.connection == null || (offer.backend == null && offer.generation == null)) {
      return problem(appL10n.commonEngineUnreachable);
    }
    if (text is! String || text.trim().isEmpty || text.length > 4000) return problem(appL10n.petActionSendFailed);
    final bytes = args['screenshot'];
    DraftAttachment? screenshot;
    if (offer.screenshot) {
      if (bytes is! Uint8List || bytes.length > maxImageBytes) return problem(appL10n.petActionSendFailed);
      final type = inlineImageType(bytes);
      if (type != 'image/png' && type != 'image/jpeg') return problem(appL10n.petActionSendFailed);
      screenshot = DraftAttachment(
        name: type == 'image/png' ? 'screenshot.png' : 'screenshot.jpg',
        bytes: bytes,
        mediaType: type,
      );
    } else if (bytes != null) {
      return problem(appL10n.petActionTargetChanged);
    }
    _sending = true;
    try {
      if (offer.backend != null) return await _sendAgent(offer, text, fresh, screenshot);
      final id = fresh ? offer.created ??= await ref.read(sessionsProvider.notifier).create() : offer.sessionId!;
      if (!_current(offer)) return problem(appL10n.petActionTargetChanged);
      final chat = ref.read(chatProvider(id).notifier);
      if (!await chat.waitForSync(isCurrent: () => _current(offer)) || !_current(offer)) {
        return problem(appL10n.commonEngineUnreachable);
      }
      final state = ref.read(chatProvider(id));
      if (state.running || state.openApproval != null || state.questions.isNotEmpty) {
        return problem(appL10n.petActionBusy);
      }
      final target = PetTarget(offer.host, id);
      ref.read(petAskedProvider.notifier).add(target);
      final sent = await chat.send(text);
      if (!ref.mounted) return problem(appL10n.petActionSendFailed);
      if (!sent) {
        ref.read(petAskedProvider.notifier).take(target);
        return problem(
          _current(offer)
              ? ref.read(chatProvider(id)).error ?? appL10n.petActionSendFailed
              : appL10n.petActionTargetChanged,
        );
      }
      return {'sent': true, 'sessionId': id, 'host': offer.host.encode()};
    } catch (_) {
      return problem(appL10n.petActionSendFailed);
    } finally {
      _sending = false;
    }
  }

  Future<Map<String, Object?>> _sendAgent(
    _AskOffer offer,
    String text,
    bool fresh,
    DraftAttachment? screenshot,
  ) async {
    final view = ref.read(agentChatProvider);
    if (view.backendId != offer.backend ||
        view.conversation != offer.conversation ||
        view.sessionId != offer.sessionId) {
      return {'problem': appL10n.petActionTargetChanged};
    }
    bool busy(AgentChatView state) =>
        state.opening ||
        state.loading ||
        state.running ||
        state.approvals.isNotEmpty ||
        state.questions.isNotEmpty;
    if (busy(view) || view.pending != null) return {'problem': appL10n.agentBackendBusy};

    final chat = ref.read(agentChatProvider.notifier);
    if (fresh && view.sessionId != null && offer.created == null) {
      // The bar keeps this offer on a failed launch. A manual retry belongs
      // to the blank chat we opened, even if detaching takes a while.
      final detached = chat.newChat();
      offer.conversation = ref.read(agentChatProvider).conversation;
      offer.sessionId = null;
      await detached;
    }
    bool same(AgentChatView next) =>
        _current(offer) &&
        next.backendId == offer.backend &&
        next.conversation == offer.conversation &&
        (next.sessionId == offer.sessionId || (fresh && offer.sessionId == null));
    if (!ref.mounted || !same(ref.read(agentChatProvider))) return {'problem': appL10n.petActionTargetChanged};
    final sent = await chat.askFromPet(text, (next) => same(next) && !busy(next), screenshot: screenshot);
    if (sent) return {'sent': true, 'host': offer.host.encode()};
    if (!ref.mounted || !same(ref.read(agentChatProvider))) return {'problem': appL10n.petActionTargetChanged};
    final failed = ref.read(agentChatProvider);
    // Fitting an image can fail after a fresh session was successfully opened.
    if (fresh) offer.sessionId = offer.created = failed.sessionId;
    return {'problem': failed.error ?? appL10n.petActionSendFailed};
  }

  /// Only the phone's installed SenseVoice model. A remote or cloud selection
  /// must never silently receive a recording from the floating microphone.
  Future<(DshClient, SpeechCatalog, MuxGeneration)?> _voice() async {
    final client = ref.read(localConnectionProvider).value?.client;
    final generation = client?.mux.generation;
    if (client == null || generation == null) return null;
    try {
      final catalog = await client.speechCatalog().timeout(const Duration(seconds: 4));
      if (!ref.mounted ||
          !identical(ref.read(localConnectionProvider).value?.client, client) ||
          !identical(generation, client.mux.generation)) {
        return null;
      }
      final model = catalog?.providers
          .where((p) => p.id == voiceModelProviderId && p.location == 'host-local' && p.usable)
          .firstOrNull;
      return model == null ? null : (client, catalog!, generation);
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, Object?>> _transcribe(Object? wav) async {
    final voice = await _voice();
    if (voice == null) return {'problem': appL10n.petActionVoiceMissing};
    if (wav is! Uint8List || wav.length < 9644 || wav.length > voice.$2.maxAudioBytes) {
      return {'problem': appL10n.chatVoiceNotHeard};
    }
    try {
      final result = await voice.$1.transcribe(wav, providerId: voiceModelProviderId, language: voice.$2.language);
      if (!ref.mounted ||
          !identical(ref.read(localConnectionProvider).value?.client, voice.$1) ||
          !identical(voice.$3, voice.$1.mux.generation)) {
        return {'problem': appL10n.commonEngineUnreachable};
      }
      return {'text': result.text};
    } catch (_) {
      return {'problem': appL10n.chatVoiceNotHeard};
    }
  }
}

final petOverlayActionsProvider = Provider<PetOverlayActions>((ref) => PetOverlayActions(ref));

final petOverlayActionBridgeProvider = Provider<void>((ref) {
  final channel = ref.watch(petOverlayChannelProvider);
  final actions = ref.watch(petOverlayActionsProvider);
  channel.setActionHandler(actions.handle);
  ref.onDispose(() => channel.setActionHandler(null));
});

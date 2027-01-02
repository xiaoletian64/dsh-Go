// Keeps the live activity (lib/notify/live_activity.dart) fed: the global pet
// state in words, pushed to `dsh/notify` whenever it changes.

import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart' show AttentionStatus;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import '../notify/live_activity.dart';
import '../notify/live_art.dart';
import '../pets/pet_pack.dart';
import '../pets/pet_mood.dart' show PetSignals;
import '../pets/pet_signals.dart';
import '../pets/pet_state.dart';
import 'agent_activity_state.dart';
import 'android_features.dart';
import 'app_info.dart';
import 'appearance_state.dart';
import 'hosts_state.dart';
import 'locale_state.dart';
import 'notify_state.dart';
import 'remote_attention_state.dart';

export '../notify/live_activity.dart';

/// Titles seen running or focused, so a finished conversation keeps its name.
final _liveTitlesProvider = Provider<Map<PetTarget, String>>((ref) => <PetTarget, String>{});

InboxWork _inboxWork(Ref ref, PetSignals signals, NotifyPrefs prefs) {
  final session = ref.watch(remoteAttentionSessionProvider);
  final items = session == null ? null : ref.watch(remoteAttentionItemsProvider(session)).asData?.value;
  if (items == null || items.isEmpty) return (runs: 0, waits: 0, firstIsQuestion: null);
  final host = ref.watch(activeHostProvider);
  final pending = {
    for (final p in signals.pending)
      if (p.host == host) p.sessionId,
  };
  // A Host reports each DSH child ID. The pet groups children under the
  // conversation which started them.
  final roots = {
    for (final r in signals.runs)
      if (r.host == host) r.sessionId: r.root,
  };
  String root(String id) => roots[id] ?? id;
  final running = roots.values.toSet();
  final remoteRuns = {
    for (final item in items)
      if (item.mode == 'agent' &&
          item.status == AttentionStatus.running &&
          !(item.isDshChat && (running.contains(root(item.sessionId)) || pending.contains(root(item.sessionId)))))
        item.sessionKey,
  };
  final runs = remoteRuns.length;
  var waits = 0;
  bool? firstIsQuestion;
  for (final item in items) {
    // Bots own their notifications. Only native DSH session IDs can
    // overlap the pet's signals; another backend can use the same ID.
    if (!item.waiting || item.mode != 'agent' || (item.isDshChat && pending.contains(root(item.sessionId)))) continue;
    final question = item.status == AttentionStatus.question;
    if (!(question ? prefs.question : prefs.approval)) continue;
    firstIsQuestion ??= question;
    // Count the first request together with its run, then each further
    // request separately. The Host keeps both entries until resolution.
    if (remoteRuns.remove(item.sessionKey) || (item.isDshChat && running.remove(root(item.sessionId)))) continue;
    waits++;
  }
  return (runs: runs, waits: waits, firstIsQuestion: firstIsQuestion);
}

// A terminal card is brief and belongs to an observed background turn,
// never to the last historical result restored when opening a conversation.
final _agentResultProvider = NotifierProvider<_AgentResult, AlertKind?>(_AgentResult.new);

class _AgentResult extends Notifier<AlertKind?> {
  @override
  AlertKind? build() {
    // A change to result visibility retires the old six-second card. Enabling
    // it again only shows turns that finish with the new settings.
    final (done, failed) = ref.watch(
      notifyPrefsProvider.select((p) => (p.live && p.allows(AlertKind.done), p.live && p.allows(AlertKind.failed))),
    );
    if (!done && !failed) return null;
    ref.watch(notifyPrefsProvider.select((p) => p.mutedResults));
    Timer? expiry;
    ref.onDispose(() => expiry?.cancel());
    ref.listen(agentActivityProvider, (before, after) {
      final result = agentTurnEnd(before, after);
      if (result == null && sameAgent(before, after) && after?.running == false) return;
      expiry?.cancel();
      state = ref.read(appForegroundProvider) ? null : result;
      if (state != null) expiry = Timer(const Duration(seconds: 6), () => state = null);
    });
    ref.listen(appForegroundProvider, (_, foreground) {
      if (foreground) state = null;
    });
    return null;
  }
}

LiveActivity? _agentCard(AgentActivity? agent, AlertKind? result, NotifyPrefs prefs) {
  if (agent == null) return null;
  final waiting = agent.waiting?.kind;
  final kind = waiting ?? (agent.running ? null : result);
  if (kind == null && !agent.running || kind != null && !prefs.allows(kind)) return null;
  final l = appL10n;
  final (phase, mood, chip, focus, text) = switch (kind) {
    AlertKind.approval => (
      LiveKind.waiting,
      PetStateName.notification,
      l.liveChipApproval,
      l.liveFocusChipApproval,
      l.commonWaitingApproval,
    ),
    AlertKind.question => (
      LiveKind.waiting,
      PetStateName.notification,
      l.liveChipQuestion,
      l.liveFocusChipQuestion,
      l.commonWaitingAnswer,
    ),
    AlertKind.done => (LiveKind.done, PetStateName.attention, l.liveChipDone, l.liveFocusChipDone, l.statePetDone),
    AlertKind.failed || AlertKind.stopped => (
      LiveKind.failed,
      PetStateName.error,
      l.liveChipFailed,
      l.liveFocusChipFailed,
      kind!.publicText,
    ),
    null => (LiveKind.running, PetStateName.working, l.liveChipWorking, l.liveFocusChipWorking, l.liveWorking),
  };
  final public = kind?.publicText ?? l.livePublicRunning;
  return LiveActivity(
    kind: phase,
    title: prefs.redact ? AppInfo.name : alertTitle(agent.title),
    text: prefs.redact ? public : text,
    publicText: public,
    chip: chip,
    focusChip: focus,
    mood: mood,
    target: PetTarget(agent.host, agent.id),
    since: phase == LiveKind.running && !prefs.liveChipStatus ? agent.start : null,
    hasActiveRuns: agent.running,
  );
}

/// The regular conversation and inbox keep priority for pending decisions.
final liveActivityProvider = Provider<LiveActivity?>((ref) {
  ref.watch(appLanguageProvider);
  final signals = ref.watch(petSignalsProvider);
  final titles = ref.watch(_liveTitlesProvider);
  learnLiveTitles(titles, signals.runs, focus: signals.focus);
  final prefs = ref.watch(notifyPrefsProvider);
  final pet = ref.watch(petStateProvider);
  final target = pet.target;
  final muted =
      target != null &&
      (pet.state == PetStateName.attention || pet.state == PetStateName.error) &&
      resultMuted(ref, target.host, target.sessionId);
  final android = ref.watch(operatingSystemProvider) == 'android';
  final activity = ref.watch(agentActivityProvider);
  final result = ref.watch(_agentResultProvider);
  final agent = _agentCard(
    activity,
    activity != null && result != null && resultMuted(ref, activity.host, activity.id) ? null : result,
    prefs,
  );
  final regular = liveActivityOf(
    pet: pet,
    runs: signals.runs,
    pending: signals.pending,
    focus: signals.focus,
    titles: titles,
    showDone: prefs.done && !muted,
    showFailed: prefs.failed && !muted,
    hideDetails: prefs.redact,
    inbox: _inboxWork(ref, signals, prefs),
    // The iOS and HarmonyOS channels require a routable session. Keep its
    // target and let the existing activity show the additional work.
    allowInboxCard: android,
    showStatusChip: android && prefs.liveChipStatus,
  );
  if (agent == null) return regular;
  if (agent.kind == LiveKind.waiting && regular?.target == agent.target) return agent;
  if (regular?.kind == LiveKind.waiting) return regular;
  if (agent.kind == LiveKind.waiting || agent.kind == LiveKind.running) return agent;
  return regular ?? agent;
});

/// What `dsh/notify` is told: off with notifications or the switch, else the
/// activity and the pet whose pictures it uses.
final livePushProvider = Provider<LivePush>((ref) {
  ref.watch(appLanguageProvider);
  final os = ref.watch(operatingSystemProvider);
  final prefs = ref.watch(notifyPrefsProvider);
  final enabled = prefs.enabled && prefs.live;
  final activity = enabled ? ref.watch(liveActivityProvider) : null;
  final hasActiveRuns = enabled
      ? (activity?.hasActiveRuns ?? ref.watch(petSignalsProvider.select((s) => s.runs.isNotEmpty)))
      : false;
  final target = activity?.target;
  final canStop = os == 'android'
      ? ref.watch(petStateProvider.select((s) => s.canStop && target != null && s.target == target))
      : null;
  final accentArgb = os == 'android' ? ref.watch(accentProvider).seed.toARGB32() : null;
  final locale = AppLocale.current.languageCode;
  return LivePush(
    enabled: enabled,
    hideDetails: prefs.loaded ? prefs.hideDetails : null,
    packId: ref.watch(petStateProvider.select((s) => s.packId == noPetId ? null : s.packId)),
    activity: activity,
    focusChip: activity?.focusChip,
    requestId: activity?.requestId,
    approveLabel: activity?.approveLabel,
    declineLabel: activity?.declineLabel,
    hasActiveRuns: hasActiveRuns,
    canStop: canStop,
    accentArgb: accentArgb,
    badgeCount: activity?.badgeCount,
    locale: locale,
  );
});

/// What iOS draws besides the [LivePush]: the theme's accent (light, dark),
/// locale, and whether 停止 can work, which is when the floating pet's own stop
/// can ([PetState.canStop]) and the card is about the pet's conversation.
typedef IosLive = ({LivePush push, int tint, int tintDark, bool canStop, String locale});

final iosLiveProvider = Provider<IosLive>((ref) {
  ref.watch(appLanguageProvider);
  final push = ref.watch(livePushProvider);
  final accent = ref.watch(accentProvider);
  final target = push.activity?.target;
  final canStop = ref.watch(petStateProvider.select((s) => s.canStop && target != null && s.target == target));
  return (
    push: push,
    tint: accent.seed.toARGB32(),
    tintDark: accent.seedDark.toARGB32(),
    canStop: canStop,
    locale: AppLocale.current.languageCode,
  );
});

// One still for the active pack and mood. Watching the pack also refreshes
// it after re-import. A late decode has no listeners once the run ends.
final _ohosPortrait = FutureProvider.autoDispose.family<LiveArt?, (PetPack, PetStateName)>(
  (ref, key) => liveArtOf(key.$1, key.$2, ref.watch(petAssetBundleProvider)),
);

typedef _OhosLive = ({LivePush push, LiveArt? art});

final _ohosLiveProvider = Provider.autoDispose<_OhosLive?>((ref) {
  final push = ref.watch(livePushProvider);
  final activity = push.activity, pack = push.packId;
  if (!push.enabled ||
      pack == null ||
      activity == null ||
      (activity.kind != LiveKind.running && activity.kind != LiveKind.waiting)) {
    return (push: push, art: null);
  }
  final selected = ref.watch(petPackProvider(pack));
  if (selected.hasError) return (push: push, art: null);
  if (selected.isLoading) return null;
  final art = ref.watch(_ohosPortrait((selected.requireValue, activity.mood)));
  if (art.isLoading) return null;
  return (push: push, art: art.asData?.value);
});

/// Re-offering a live notice from settings must keep its picture.
Future<void> refreshLiveActivity(ProviderContainer ref) {
  final channel = ref.read(notifyChannelProvider);
  if (ref.read(operatingSystemProvider) == 'ohos') {
    if (ref.read(_ohosLiveProvider) case (push: final push, art: final art?)) {
      return channel.liveWith(push, {'petPng': art.png, 'forceRefresh': true});
    }
  }
  return channel.refreshLive(ref.read(livePushProvider));
}

/// Watch it to keep the live activity fed (with the pet overlay's bridge, in
/// both 原生 and 网页 modes). Equal pushes are not sent twice.
final liveActivityBridgeProvider = Provider<void>((ref) {
  final os = ref.read(operatingSystemProvider);
  if (os == 'ios') {
    final sender = _IosLiveSender(ref);
    ref.listen<IosLive>(iosLiveProvider, (previous, next) {
      if (previous != next) sender.send(next);
    }, fireImmediately: true);
    return;
  }
  // Only OH owns an ordinary fallback here. Android keeps its original
  // native live-activity lifecycle and receives no extra disposal message.
  if (os == 'ohos') {
    final channel = ref.read(notifyChannelProvider);
    ref.onDispose(() => unawaited(channel.live(const LivePush(enabled: false))));
    ref.listen<_OhosLive?>(_ohosLiveProvider, (previous, next) {
      if (next == null || previous == next) return;
      final art = next.art;
      unawaited(art == null ? channel.live(next.push) : channel.liveWith(next.push, {'petPng': art.png}));
    }, fireImmediately: true);
    return;
  }
  ref.listen<LivePush>(livePushProvider, (previous, next) {
    if (previous == next) return;
    unawaited(ref.read(notifyChannelProvider).live(next));
  }, fireImmediately: true);
});

/// One push at a time, in order: the still for an older state, slow to draw,
/// can't land on a newer one. Each picture crosses the channel once.
class _IosLiveSender {
  _IosLiveSender(this.ref);

  final Ref ref;
  Future<void> _tail = Future.value();
  final _arts = <String, LiveArt>{};
  String? _sent;

  void send(IosLive live) => _tail = _tail.then((_) => _send(live)).catchError((Object _) {});

  Future<void> _send(IosLive live) async {
    if (!ref.mounted) return;
    final push = live.push;
    final activity = push.activity, packId = push.packId;
    final art = push.enabled && activity != null && packId != null ? await _art(packId, activity.mood) : null;
    if (!ref.mounted) return;
    // Drawing an earlier picture may have outlived the switch to private previews.
    if (push.hideDetails == false && ref.read(notifyPrefsProvider).redact) return;
    final l10n = appL10n;
    await ref.read(notifyChannelProvider).liveWith(push, {
      'tint': live.tint,
      'tintDark': live.tintDark,
      'canStop': live.canStop,
      'locale': live.locale,
      'hasActiveRuns': push.hasActiveRuns ?? activity?.hasActiveRuns ?? false,
      'requestId': ?activity?.requestId,
      'approveLabel': ?activity?.approveLabel,
      'declineLabel': ?activity?.declineLabel,
      'badgeCount': ?activity?.badgeCount,
      'labels': {'stop': l10n.liveStop, 'stale': l10n.liveStale},
      // Null says so: native keeps extras a push leaves out, so the last pet's
      // picture would otherwise stay on a pet that has none.
      'artKey': art?.key,
      'artPixel': art?.pixelArt ?? false,
      if (art != null && art.key != _sent) 'art': art.png,
    });
    if (art != null) _sent = art.key;
  }

  Future<LiveArt?> _art(String packId, PetStateName mood) async {
    try {
      final pack = await ref.read(petPackProvider(packId).future);
      // The pack object, not its id: a pet brought again under the same id is new.
      final key = '${identityHashCode(pack)}/${mood.name}';
      if (_arts[key] case final art?) return art;
      final art = await liveArtOf(pack, mood, ref.read(petAssetBundleProvider));
      if (art == null) return null;
      if (_arts.length >= 16) _arts.remove(_arts.keys.first);
      return _arts[key] = art;
    } on Object {
      return null;
    }
  }
}

/// What the phone offers; re-read with `ref.invalidate` when the app comes back.
final liveSystemStatusProvider = FutureProvider<LiveSystemStatus>(
  (ref) => ref.watch(notifyChannelProvider).liveStatus(fresh: true),
);

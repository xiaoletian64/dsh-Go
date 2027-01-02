// Switching an agent between its official sign-in and a channel, and what
// follows from it: the channels and the agents' detection read again, a model
// picked for new chats on the old route forgotten (its id may mean nothing on
// the new one), and when asked, the conversation on screen started again on
// the new route with its history and folder.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_backend_state.dart';
import 'agent_live_state.dart';
import 'agent_settings_state.dart';
import 'draft_store.dart' show chatDraftOwnerProvider;
import 'hosts_state.dart';
import 'model_channels_state.dart';

/// Switches [backend] to [channel], or back to its official sign-in when null.
/// [current]: the channel it is on now, for a Host from before the switch.
Future<ModelChannelUseResult> switchAgentChannel(
  WidgetRef ref, {
  required String backend,
  ModelChannel? channel,
  String? current,
}) async {
  final host = ref.read(activeHostProvider);
  final defaults = ref.read(agentHostDefaultsProvider((host: host, backend: backend)).notifier);
  final result = await ref
      .read(modelChannelActionsProvider)
      .switchChannel(backend: backend, channelId: channel?.id, current: current);
  await defaults.channelChanged(result.state.usedBy(backend) ?? channel);
  if (ref.context.mounted && ref.read(activeHostProvider) == host) {
    ref.read(agentBackendsRefreshProvider.notifier).refresh();
  }
  return result;
}

/// [backend]'s sessions alive on the Host now: asked again, as a watcher
/// elsewhere may hold a list from before.
Future<List<AgentLiveSession>> agentLiveSessionsOf(
  WidgetRef ref,
  String backend, {
  Map<String, String>? instances,
}) async {
  ref.invalidate(agentLiveProvider);
  return [
    for (final session in await ref.read(agentLiveProvider.future))
      if (session.backendId == backend &&
          (instances == null || (session.instanceId != null && instances[session.key] == session.instanceId)))
        session,
  ];
}

/// Ends [sessions] so their next turn starts on the new route; the one on
/// screen starts again at once, its history and folder kept. Null when they
/// ended, else the first failure in a line.
Future<String?> restartAgentSessions(
  WidgetRef ref,
  List<AgentLiveSession> sessions, {
  Map<String, String>? instances,
}) async {
  final owner = ref.read(chatDraftOwnerProvider);
  final client = ref.read(agentBackendsConnectionProvider)?.client;
  final view = ref.read(agentChatProvider);
  final onScreen = view.session?.key;
  bool current() =>
      ref.context.mounted &&
      ref.read(chatDraftOwnerProvider) == owner &&
      identical(ref.read(agentBackendsConnectionProvider)?.client, client) &&
      ref.read(agentChatProvider).conversation == view.conversation;
  final failure = await endAgentSessions(ref, [for (final session in sessions) session.key], instances: instances);
  if (failure != null) return failure;
  if (onScreen != null && sessions.any((session) => session.key == onScreen) && current()) {
    await _wakeOnceAsleep(ref, onScreen, current);
  }
  return null;
}

/// The Host says a session ended with a push of its own: the chat is asleep
/// only once that has arrived, and only then can it be woken.
Future<void> _wakeOnceAsleep(WidgetRef ref, String key, bool Function() current) async {
  final asleep = Completer<void>();
  final watch = ref.listenManual(agentChatProvider.select((view) => view.asleep && view.conversationKey == key), (
    _,
    now,
  ) {
    if (now && !asleep.isCompleted) asleep.complete();
  }, fireImmediately: true);
  try {
    await asleep.future.timeout(const Duration(seconds: 10));
  } on TimeoutException {
    // Left asleep: its next message starts it on the new route all the same.
    return;
  } finally {
    watch.close();
  }
  if (current() && ref.read(agentChatProvider).conversationKey == key) {
    await ref.read(agentChatProvider.notifier).wake();
  }
}

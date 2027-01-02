// The one way the App switches an agent's route from a page or a sheet: the
// switch itself, then what it means for the conversations already running.
// The gateway swaps upstream under a live session (next message, new route);
// otherwise the person picks between restarting the sessions now (history
// and folder kept) and leaving them on the old route until they end.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/agent_backend_state.dart' show agentBackendsConnectionProvider;
import '../../../state/agent_channel_switch.dart';
import '../../../state/draft_store.dart' show chatDraftOwnerProvider;
import '../../common/confirm_dialog.dart';
import '../agent_live_card.dart' show confirmEndAgentSessions;

/// Switches [backend] to [channel] (null: its official sign-in) and says how
/// it took. [current]: the channel it runs on now. False when it failed.
Future<bool> switchChannelWithNotice(
  BuildContext context,
  WidgetRef ref, {
  required String backend,
  required String agentLabel,
  ModelChannel? channel,
  String? current,
}) async {
  final host = ref.read(chatDraftOwnerProvider);
  bool sameHost() => ref.read(chatDraftOwnerProvider) == host;
  DshClient? client() => ref.read(agentBackendsConnectionProvider)?.client;
  final original = client();
  final l10n = context.l10n;
  final messenger = ScaffoldMessenger.maybeOf(context);
  void say(String text) => messenger?.showSnackBar(SnackBar(content: Text(text)));
  final ModelChannelUseResult result;
  try {
    result = await switchAgentChannel(ref, backend: backend, channel: channel, current: current);
  } on DshException catch (error) {
    if (context.mounted && sameHost()) say(l10n.agentApiKeySwitchFailed(error.message));
    return false;
  }
  if (!context.mounted || !sameHost()) return false;
  Feel.finished();
  final name = channel?.name ?? l10n.channelOfficial;
  if (result.hotSwitched) {
    say(l10n.channelSwitchedHot(name));
    return true;
  }
  final catalog = result.catalogRestartRequired;
  final hint = catalog ? l10n.channelCatalogRestartHint : l10n.channelSwitchedNewChats(name);
  List<AgentLiveSession> live;
  try {
    live = result.restartRequired
        ? await agentLiveSessionsOf(ref, backend, instances: result.restartInstances)
        : const [];
  } on Object {
    // No live list to confirm against. Keep the route change.
    live = const [];
  }
  if (!context.mounted || !sameHost()) return false;
  if (live.isEmpty) {
    say(hint);
    return true;
  }
  final restart = await showConfirm(
    context,
    title: catalog ? l10n.channelCatalogRestartTitle : l10n.channelRestartTitle,
    body: catalog ? l10n.channelCatalogRestartBody(name) : l10n.channelRestartBody(agentLabel, name),
    action: l10n.channelRestartNow,
    cancel: catalog ? l10n.commonLater : l10n.channelRestartLater,
  );
  if (!context.mounted || !sameHost()) return false;
  if (!restart) {
    say(hint);
    return true;
  }
  bool busy(AgentLiveSession session) => session.status == 'running' || session.status == 'requires-action';
  final working = live.any(busy);
  final confirmed = await confirmEndAgentSessions(context, count: live.length, working: working);
  if (!context.mounted || !sameHost()) return false;
  if (!confirmed) {
    say(hint);
    return true;
  }
  // A session key alone does not identify the process on a replacement
  // connection. Only reuse a confirmation if the new host still reports
  // every confirmed instance. Older hosts keep the new-chat route.
  final restartClient = client();
  final instances = {for (final session in live) session.key: ?session.instanceId};
  if (!identical(original, restartClient)) {
    List<AgentLiveSession> seen = const [];
    if (restartClient != null && result.restartInstances != null) {
      try {
        seen = await agentLiveSessionsOf(ref, backend, instances: instances);
      } on DshException {
        // The route has changed; a restart is optional.
      }
    }
    if (!context.mounted || !sameHost() || !identical(restartClient, client())) return false;
    if (seen.length != live.length || !working && seen.any(busy)) {
      say(hint);
      return true;
    }
  }
  final failure = await restartAgentSessions(ref, live, instances: instances);
  if (!context.mounted || !sameHost() || !identical(restartClient, client())) return false;
  say(failure == null ? l10n.channelRestarted(name) : l10n.agentLiveEndFailed(failure));
  return true;
}

import 'package:dsh_client/dsh_client.dart';

import '../notify/chat_alerts.dart';
import 'agent_backend_state.dart';
import 'hosts_state.dart';

typedef AgentActivity = ({
  HostRef host,
  String id,
  int conversation,
  String? instance,
  String title,
  DateTime? start,
  int? turn,
  int? endSeq,
  String? reason,
  bool liveEnd,
  bool running,
  bool stopping,
  ({AlertKind kind, String id})? waiting,
});

AgentActivity? agentActivityOf(AgentChatView view, {required HostRef host, required bool preferQuestion}) {
  final session = view.session;
  if (!view.connected || session == null) return null;
  final turn = view.turns.lastOrNull;
  final question = view.questions.where((q) => !q.isSignIn).firstOrNull;
  final approval = preferQuestion && question != null ? null : view.approvals.firstOrNull;
  return (
    host: host,
    id: 'ext:${session.backendId}:${session.sessionId}',
    conversation: view.conversation,
    instance: session.instanceId,
    title: view.title ?? session.backendId,
    start: turn?.start,
    turn: turn?.turn,
    endSeq: turn?.endSeq,
    reason: turn?.endReason?.kind,
    liveEnd: view.liveEnd,
    running: view.running,
    stopping: view.stopping,
    waiting: approval != null
        ? (kind: AlertKind.approval, id: approval.eventId)
        : question == null
        ? null
        : (kind: AlertKind.question, id: question.eventId),
  );
}

bool agentPetTurn(AgentChatView view) {
  final request = view.petRequestId;
  final turn = view.turns.lastOrNull;
  if (request == null || turn == null) return false;
  final user = view.items.reversed.whereType<UserChatItem>().firstOrNull;
  return user?.requestId == request && user?.seq == turn.startSeq - 1;
}

/// Only a committed reply to the overlay's own message can leave the chat.
/// A turn started elsewhere, a later user message or an empty answer must
/// never pick up a previous reply or a reasoning/tool block.
String? agentPetReply(AgentChatView view) {
  if (view.turns.lastOrNull?.endReason?.kind != 'completed' || !agentPetTurn(view)) return null;
  for (final item in view.items.reversed) {
    if (item is UserChatItem) break;
    if (item is AssistantChatItem && !item.streaming && !item.interrupted && item.text.trim().isNotEmpty) {
      return snippet(item.text, max: 200);
    }
  }
  return null;
}

/// No tool arguments, form contents, sign-in codes or inline actions cross
/// into the system notification. Answering always requires opening the chat.
ChatAlert agentAlert(AgentActivity activity, AlertKind kind, {String? petReply}) => ChatAlert(
  host: activity.host,
  sessionId: activity.id,
  title: alertTitle(activity.title),
  text: kind.publicText,
  kind: kind,
  key: kind.attention ? 'agent:${activity.waiting!.id}' : turnKey,
  endSeq: kind.attention ? null : activity.endSeq,
  reply: petReply,
);

bool sameAgent(AgentActivity? before, AgentActivity? after) =>
    before != null && after != null &&
    before.host == after.host && before.id == after.id &&
    before.conversation == after.conversation && before.instance == after.instance;

/// Only a live transition of the same attached conversation can end a turn.
/// Cold restore, disconnect and switching conversations are silent.
AlertKind? agentTurnEnd(AgentActivity? before, AgentActivity? after) {
  if (before == null || after == null || !sameAgent(before, after) || after.running || !after.liveEnd) return null;
  if (!before.running && before.turn == after.turn && before.endSeq == after.endSeq) return null;
  return switch (after.reason) {
    null => null,
    'completed' || 'max-tokens' => AlertKind.done,
    'aborted' || 'interrupted' || 'cancelled' => before.stopping ? null : AlertKind.stopped,
    _ => AlertKind.failed,
  };
}

/// Matches the same `ext:<backend>:<session>` namespace as the agent chat.
/// The opaque session ID itself can contain colons.
({String backend, String id})? agentTarget(HostRef host, String id) {
  if (host.kind == HostKind.direct || !id.startsWith('ext:')) return null;
  final match = RegExp(r'^ext:(codex|claude|pi|dsh|acp:[^:]+):(.+)$').firstMatch(id);
  return match == null ? null : (backend: match[1]!, id: match[2]!);
}

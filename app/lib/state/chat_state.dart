import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:clock/clock.dart' show clock;
import 'package:crypto/crypto.dart' show sha256;
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteHostSession, RemoteRpcException, RemoteTunnelCarrier;
import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../companion/companion_state.dart';
import '../diagnostics/app_error_log.dart';
import '../l10n/l10n.dart';
import '../remote/direct/direct_host.dart';
import '../usage/usage_stats.dart';
import 'agent_backend_state.dart' show activeAgentBackendProvider;
import 'attachments.dart';
import 'chat_error_text.dart';
import 'connection_state.dart';
import 'direct_hosts_state.dart';
import 'draft_store.dart';
import 'hosts_state.dart';
import 'models_state.dart';
import 'notify_state.dart' show appForegroundProvider, callChatProvider, chatAlertsProvider, chatOnScreenProvider, petRoomTaskEnded;
import 'run_pulse.dart';
import 'sessions_state.dart';
import 'session_detail_state.dart';
import 'talk_days_state.dart';

part 'chat_compaction.dart';

/// How a message sent while a turn is running reaches the agent.
enum SendMode {
  /// Idle session: starts a turn.
  now,

  /// Joins the running turn at its next step; the work goes on (DSH `steer`).
  steer,

  /// Waits for the running turn to finish (DSH `queue`).
  queue,

  /// Stops the running turn, then starts a new one with this message.
  interrupt,
}

/// Where the Host holds a prompt before it enters the transcript.
enum InboxSlot {
  /// `next-step`: picked up by the running turn at its next step.
  nextStep,

  /// `next-turn`: waits for the running turn to end.
  nextTurn,
}

/// `source.kind`s DSH (0.2.1-rc.4) puts in an agent inbox on its own, through
/// `agent.inject` / `steer` / `followup`: context for the model that the
/// next turn takes along. DSH Web leaves them out of the chat (it shows only
/// `user` interjections), and the transcript hides them once they land, so
/// they are not drawn while they wait either. `tool-jobs` is not one of them:
/// it has its own quiet row ([PendingPrompt.isBackgroundTask]). A source the
/// app does not know keeps the ordinary waiting bubble.
const engineNoteSources = {
  // Model context can be waiting in the inbox before it appears in the log.
  'runtime-context',
  'time-context',
  'skill-catalog',
  'plugin:openviking-memory',
  // dsh-user-approval: 「权限」 switched (ApprovalService.setPolicy).
  'user-approval',
  // dsh-plan-mode: plan mode switched on or off (form `notice`).
  'plan-mode',
  // dsh-working-directory: the working directory changed.
  'working-directory',
  // dsh-cordis-host-runner: a plugin run's outcome, or a failure after it.
  'cordis-host-runner',
  // dsh-subagent: a subagent finished (form `notice`).
  'subagent-settled',
  // dsh-subagent, agent team: a message from another agent (form `relay`);
  // `team-message` is the older team relay ([TeamMessage.fromEvent]).
  'agent-message',
  'team-message',
  // dsh-goal-round-driver: the next round toward a goal.
  'goal',
  // dsh-schedule: a reminder came due.
  'schedule',
  // dsh-user-questions: the answer to a question, shown on its card.
  'user-question-reply',
  // dsh-tool-goal, dsh-tools / dsh-spill-policy: context a tool call left
  // for the next step.
  'tool-goal',
  'ptc-mode',
};

/// Acknowledgement of a single workspace upload in a pending prompt.
typedef PromptUpload = ({String name, int index, int count, int percent});

/// A prompt the transcript has not echoed yet: sent from this device, or seen
/// waiting in the agent inbox (sent elsewhere, or before the app restarted).
///
/// DSH only writes `user/message` once the prompt leaves the Agent inbox, which
/// is immediate when idle but waits for the running turn when queued. The chat
/// shows these as optimistic bubbles until the matching [UserChatItem]
/// (same `requestId`) arrives.
class PendingPrompt {
  const PendingPrompt({
    required this.requestId,
    required this.text,
    required this.time,
    this.mode = SendMode.now,
    this.attachments = const [],
    this.upload,
    this.inboxId,
    this.slot,
    this.resendable = true,
    this.sourceKind = 'user',
    this.sourceForm,
    this.failureSeq,
  });

  final String requestId;
  final String text;
  final DateTime time;
  final SendMode mode;

  /// What was attached, shown from local bytes until DSH echoes the message.
  final List<DraftAttachment> attachments;

  /// The original send only. Updating the percentage must not rebuild chat.
  final ValueListenable<PromptUpload?>? upload;

  /// The inbox item id once the Host reports it (for `session/updateQueue`).
  final String? inboxId;

  /// Where the Host holds it now; null before the Host reports it.
  final InboxSlot? slot;

  /// Its whole content is at hand, so it can be taken out of the inbox and
  /// sent again (「立即发送」): sent from here, or plain text sent elsewhere.
  final bool resendable;

  /// Host producer metadata, independent of the message's role or text.
  /// Local optimistic prompts keep the human default; unknown Host sources
  /// retain their existing pending behavior.
  final String sourceKind;
  final String? sourceForm;

  /// A claimed submission ended without an echo or a restored inbox item.
  /// Keep its local bytes editable on older Hosts instead of losing them.
  final int? failureSeq;
  bool get failed => failureSeq != null;

  bool get isBackgroundTask => sourceKind == 'tool-jobs';

  /// Context DSH put in the inbox for the model ([engineNoteSources]), not
  /// the person's words: it never shows in the chat and is never moved.
  bool get isEngineNote => engineNoteSources.contains(sourceKind);

  /// Written by DSH, not the person: nothing may send, steer or withdraw it.
  bool get isAutomatic => isBackgroundTask || isEngineNote;

  /// Waiting for the running turn to end.
  bool get queued => slot == InboxSlot.nextTurn || (slot == null && mode == SendMode.queue);

  PendingPrompt withMode(SendMode mode) => PendingPrompt(
    requestId: requestId,
    text: text,
    time: time,
    mode: mode,
    attachments: attachments,
    inboxId: inboxId,
    slot: slot,
    resendable: resendable,
    sourceKind: sourceKind,
    sourceForm: sourceForm,
    failureSeq: failureSeq,
  );

  /// The same input under another request id: sent again, it is a new one.
  PendingPrompt withRequestId(String requestId) => PendingPrompt(
    requestId: requestId,
    text: text,
    time: time,
    mode: mode,
    attachments: attachments,
    inboxId: inboxId,
    slot: slot,
    resendable: resendable,
    sourceKind: sourceKind,
    sourceForm: sourceForm,
    failureSeq: failureSeq,
  );

  PendingPrompt failedAt(int seq, {String? editedText}) => PendingPrompt(
    requestId: requestId,
    text: editedText ?? text,
    time: time,
    mode: mode,
    attachments: attachments,
    resendable: resendable,
    sourceKind: sourceKind,
    sourceForm: sourceForm,
    failureSeq: seq,
  );

  /// Equal prompts publish as equal lists, so the chat keeps its rows (see
  /// `ChatRowsCache`) while a reply streams with messages waiting.
  @override
  bool operator ==(Object other) =>
      other is PendingPrompt &&
      other.requestId == requestId &&
      other.text == text &&
      other.time == time &&
      other.mode == mode &&
      _sameAttachments(other.attachments, attachments) &&
      other.inboxId == inboxId &&
      other.slot == slot &&
      other.resendable == resendable &&
      other.sourceKind == sourceKind &&
      other.sourceForm == sourceForm &&
      other.failureSeq == failureSeq;

  @override
  int get hashCode =>
      Object.hash(requestId, text, time, mode, inboxId, slot, resendable, sourceKind, sourceForm, failureSeq);

  static bool _sameAttachments(List<DraftAttachment> a, List<DraftAttachment> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  PendingPrompt placed(String? inboxId, InboxSlot? slot, {MessageSource? source}) => PendingPrompt(
    requestId: requestId,
    text: text,
    time: time,
    mode: mode,
    attachments: attachments,
    inboxId: inboxId,
    slot: slot,
    resendable: resendable,
    sourceKind: source?.kind ?? sourceKind,
    sourceForm: source == null
        ? sourceForm
        : switch (source.raw['form']) {
            final String form => form,
            _ => null,
          },
  );
}

/// One slash command run in this session: the durable `command/run` +
/// `command/done` pair, or a local execution still waiting for them.
class CommandNotice {
  const CommandNotice({
    required this.id,
    required this.name,
    this.args,
    this.seq,
    this.done = false,
    this.success = true,
    this.text,
    this.compactSummary,
  });

  /// DSH `commandId`, or `local-N` until the Host answers.
  final String id;

  /// Registered command name without the slash (`compact`).
  final String name;

  /// Verbatim input after the name (may start with whitespace).
  final String? args;

  /// Seq of `command/run`; null while only known locally.
  final int? seq;
  final bool done;
  final bool success;

  /// The handler's result text (English from DSH's built-in commands).
  final String? text;

  /// Plain text of the compaction event that names this command.
  final String? compactSummary;

  String get key => 'cmd$id';

  /// `/name args` as typed.
  String get line {
    final rest = args?.trim() ?? '';
    return rest.isEmpty ? '/$name' : '/$name $rest';
  }

  CommandNotice copyWith({String? name, String? args, int? seq, bool? done, bool? success, String? text, String? compactSummary}) =>
      CommandNotice(
        id: id,
        name: name ?? this.name,
        args: args ?? this.args,
        seq: seq ?? this.seq,
        done: done ?? this.done,
        success: success ?? this.success,
        text: text ?? this.text,
        compactSummary: compactSummary ?? this.compactSummary,
      );
}

/// The card, composer and voice call must agree on which questions accept a
/// typed answer. Approval prompts can only be answered by selecting an option.
extension QuestionInput on UserQuestionRequest {
  bool isScheduleAuthorization(int i) =>
      raw['purpose'] == 'schedule-authorization' && questions[i].id.startsWith('dsh-go-schedule-authorization-');

  bool acceptsCustomAnswer(int i) {
    if (isScheduleAuthorization(i) || questions[i].intent?['kind'] == 'approval') return false;
    // An ACP form may mix fixed choices with fields that allow a written answer.
    final fields = raw['questions'];
    final field = fields is List ? fields.elementAtOrNull(i) : null;
    return field is! Map || field['hideCustomInput'] != true;
  }
}

/// Render state for one session's conversation.
class ChatState {
  const ChatState({
    this.items = const [],
    this.running = false,
    this.streamLost = false,
    this.syncing = false,
    this.syncProgress,
    this.passiveHistory = false,
    this.resyncing = false,
    this.stopping = false,
    this.title,
    this.approvals = const [],
    this.questions = const [],
    this.hasMoreHistory = false,
    this.loading = true,
    this.loadingOlder = false,
    this.error,
    this.errorDetail,
    this.writerHeldRequestId,
    this.rejectedModelRequestId,
    this.syncError,
    this.defaultModelSaveFailed = false,
    this.notice,
    this.connection,
    this.model,
    this.pending = const [],
    this.autoApprove = false,
    this.autoAnswered = const {},
    this.commands = const [],
    this.turns = const [],
    this.todos,
    this.goal,
    this.conversationContinuation,
    this.clockSkew = Duration.zero,
  });

  final List<ChatItem> items;
  final bool running;

  /// The live stream ended with an error; what is shown stays until the next
  /// snapshot.
  final bool streamLost;

  /// Retained content is readable, but a current complete follow snapshot
  /// has not yet been applied. This is independent of mux connectivity.
  final bool syncing;
  final SessionSyncEvent? syncProgress;
  final bool resyncing;
  bool get controlReady => !syncing && !streamLost;

  /// An idle history without an agent preset may belong to a headless runner.
  /// It can still receive a prompt, but browsing must not claim its writer.
  final bool passiveHistory;

  /// Stop was asked for and the turn has not ended yet.
  final bool stopping;
  final String? title;
  final List<ApprovalRequest> approvals;
  final List<UserQuestionRequest> questions;
  final bool hasMoreHistory;
  final bool loading;
  final bool loadingOlder;
  final String? error;

  /// The raw error behind [error], folded under its banner for a person to
  /// read or copy into a report; null when the wording says it all.
  final String? errorDetail;

  /// Only an explicit writer refusal on a direct send can offer a draft retry.
  final String? writerHeldRequestId;

  /// Direct model refusal, before there is a turn with a retry/switch action.
  final String? rejectedModelRequestId;

  /// The current history follow failure, separate from action errors.
  final String? syncError;

  /// The session model changed, but remembering it for new chats failed.
  /// Independent of transient send/sync errors; only explicit dismissal or a
  /// later saved/skipped acknowledgement clears it.
  final bool defaultModelSaveFailed;

  /// Something worth knowing that isn't a failure (e.g. images went as files
  /// because the model reads text only). Shown like [error], in info colours.
  final String? notice;
  final DshConnectionState? connection;

  /// Model the next request uses, from the session projection or a newer
  /// `model/selection` event. Null until the session reports one.
  final ModelSelection? model;

  /// Prompts sent from here and not yet echoed by the transcript.
  final List<PendingPrompt> pending;

  /// "本对话都允许": this client answers every approval of the session with
  /// allow-once as soon as it arrives. In memory only (reset on app restart).
  final bool autoApprove;

  /// Approval event ids this client has auto-allowed and that are still
  /// pending on the Host; the UI hides their cards (the call simply runs).
  final Set<String> autoAnswered;

  /// Slash commands of this session, durable ones in seq order, then local.
  final List<CommandNotice> commands;

  /// Where each loaded turn's time went (see [traceTurns]); the last one is
  /// open while a turn runs.
  final List<TurnTrace> turns;

  /// The session's todo list (the `todos` projection: the latest
  /// `todo/write`, cleared when the next turn starts), null when it has none.
  final List<TodoItem>? todos;

  /// The session's long-term goal (the `goal` projection), null when it has
  /// none.
  final GoalProjection? goal;

  /// Live Host eligibility for continuing a failed turn; absent while syncing.
  final int? conversationContinuation;

  /// Device clock minus Host clock, estimated from live events (zero on the
  /// on-device engine). Live timers subtract it from `DateTime.now()`.
  final Duration clockSkew;

  /// The running turn's trace; null when idle.
  TurnTrace? get runningTurn {
    final last = turns.isEmpty ? null : turns.last;
    return running && last != null && last.running ? last : null;
  }

  /// The first approval waiting on the person (auto-allowed ones run).
  ApprovalRequest? get openApproval => approvals.where((a) => !autoAnswered.contains(a.eventId)).firstOrNull;

  /// A single open question that can be answered in the composer or by voice.
  UserQuestionRequest? get singleQuestion => switch (questions) {
    [final request] when request.questions.length == 1 && request.acceptsCustomAnswer(0) => request,
    _ => null,
  };

  ChatState copyWith({
    bool? streamLost,
    bool? syncing,
    SessionSyncEvent? syncProgress,
    bool clearSyncProgress = false,
    bool? resyncing,
    bool? stopping,
    bool? loading,
    bool? loadingOlder,
    String? error,
    String? errorDetail,
    String? writerHeldRequestId,
    String? rejectedModelRequestId,
    bool clearError = false,
    String? syncError,
    bool clearSyncError = false,
    bool? defaultModelSaveFailed,
    String? notice,
    bool clearNotice = false,
    ModelSelection? model,
    bool clearModel = false,
    List<PendingPrompt>? pending,
    bool? autoApprove,
    Set<String>? autoAnswered,
    List<CommandNotice>? commands,
    int? conversationContinuation,
    bool clearConversationContinuation = false,
  }) => ChatState(
    items: items,
    running: running,
    streamLost: streamLost ?? this.streamLost,
    syncing: syncing ?? this.syncing,
    syncProgress: clearSyncProgress ? null : (syncProgress ?? this.syncProgress),
    passiveHistory: passiveHistory,
    resyncing: resyncing ?? this.resyncing,
    stopping: stopping ?? this.stopping,
    title: title,
    approvals: approvals,
    questions: questions,
    hasMoreHistory: hasMoreHistory,
    loading: loading ?? this.loading,
    loadingOlder: loadingOlder ?? this.loadingOlder,
    error: clearError ? null : (error ?? this.error),
    // A new error brings its own detail, or none.
    errorDetail: clearError ? null : (error != null ? errorDetail : this.errorDetail),
    writerHeldRequestId: clearError ? null : (error != null ? writerHeldRequestId : this.writerHeldRequestId),
    rejectedModelRequestId: clearError ? null : (error != null ? rejectedModelRequestId : this.rejectedModelRequestId),
    syncError: clearSyncError ? null : (syncError ?? this.syncError),
    defaultModelSaveFailed: defaultModelSaveFailed ?? this.defaultModelSaveFailed,
    notice: clearNotice ? null : (notice ?? this.notice),
    connection: connection,
    model: clearModel ? null : (model ?? this.model),
    pending: pending ?? this.pending,
    autoApprove: autoApprove ?? this.autoApprove,
    autoAnswered: autoAnswered ?? this.autoAnswered,
    commands: commands ?? this.commands,
    turns: turns,
    todos: todos,
    goal: goal,
    conversationContinuation: clearConversationContinuation
        ? null
        : (conversationContinuation ?? this.conversationContinuation),
    clockSkew: clockSkew,
  );
}

typedef _QuestionReply = ({ToolCallEvent call, UserQuestionRequest request, List<QuestionAnswer> answers});

enum _QuestionReceipt { saved, different, expired }

enum _WatchEnd { retryable, stopped }

enum _PromptHold { unknown, openingTimeout, retired }

/// Folds `DshClient.watch(sessionId)` into [ChatState] through [ChatTranscript].
class ChatController extends Notifier<ChatState> {
  final _interactions = <Object, bool Function()>{};

  /// Only conversation screens own interaction leases. Acquiring or regaining
  /// one never replaces the data follow or retires a first message's wait.
  void Function() beginInteraction(bool Function() allowed) {
    final token = Object();
    _interactions[token] = allowed;
    _activateInteraction();
    return () => _interactions.remove(token);
  }

  void _activateInteraction() {
    final client = _client;
    final epoch = _followEpoch;
    if (client == null || epoch == null || !_activationAllowed) return;
    final listener = _listenOwner;
    unawaited(
      client.activateSessionForInteraction(
        sessionId,
        epoch: epoch,
        allowed: () =>
            ref.mounted && identical(listener, _listenOwner) && identical(client, _client) && _activationAllowed,
      ),
    );
  }

  bool get _activationAllowed =>
      _synchronized && !state.passiveHistory && _interactions.values.any((allowed) => allowed());

  ChatController(this.sessionId);

  final String sessionId;
  late ChatTranscript _transcript = ChatTranscript();
  Map<String, ApprovalRequest>? _approvalsMap;
  List<ApprovalRequest> _approvalsList = const [];
  Map<String, UserQuestionRequest>? _questionsMap;
  List<UserQuestionRequest> _questionsList = const [];
  int? _usageTurn;
  String? _usageAttempt;
  void Function(UsageOutcome, {UsageOperation? actual})? _usageTurnEnd;
  void Function(UsageOutcome, {UsageOperation? actual})? _usageFirstText;
  StreamSubscription<DshEvent>? _sub;
  StreamSubscription<DshConnectionState>? _states;
  Timer? _flush;
  Timer? _stopTimeout;
  Timer? _echoCheck;
  Timer? _gapCheck;
  void Function()? _checkSshFollow;
  _ChatOperation? _stoppingOperation;
  bool _dirty = false;
  // Keep the displayed choice optimistic while the Host can still update
  // the model we should restore on failure (including from another device).
  ModelSelection? _model;
  ModelSelection? _hostModel;
  Object? _modelChange;
  bool _defaultModelSaveFailed = false;
  int? _conversationContinuation;
  Object? _historyRead;
  List<PendingPrompt> _pending = const [];

  /// When this device first saw each inbox item it did not send: a waiting
  /// prompt keeps one time across publishes (and so stays equal).
  final _inboxSeen = <String, DateTime>{};

  /// Prompts removed elsewhere or consumed by a finished turn: dropped at
  /// the next publish unless they are back by then (「改为插话」 removes,
  /// then adds).
  final _withdrawn = <String>{};

  /// Observed inbox claims, keyed by request identity and durable sequence.
  /// A pre-step hook may consume input without writing a user/message echo.
  final _claimedAt = <String, ({int seq, bool canceled})>{};
  final _retryingFailed = <String>{};

  /// Sends still waiting for the Host to answer the prompt RPC. A prompt
  /// here may well have landed; anything else with no inbox slot after a
  /// fresh baseline did not.
  final _delivering = <String>{};
  // Only the ordinary chat composer opts in. A room reply or an observation
  // in this same session has no such marker. Record its durable echo sequence.
  final _roomTasks = <String, int?>{};
  void followRoomTask(String requestId) => _roomTasks.putIfAbsent(requestId, () => null);

  /// Our prompts taken out of the inbox to be sent again ([_takeOut]): their
  /// bubbles stay, as 「发送中」, until they are back.
  final _moving = <String, _ChatOperation>{};
  var _stopAttempt = 0;
  Object _listenOwner = Object();
  Object _syncScope = Object();
  SessionFollowEpoch? _followEpoch;
  MuxGeneration? _snapshotGeneration;
  SessionSnapshotEvent? _followSnapshot;
  bool _synchronized = false;
  _WatchEnd? _watchEnd;
  Completer<bool> _syncReady = Completer<bool>();
  Future<bool>? _resyncFuture;
  bool _recentFirst = false;
  Object? _resyncOwner;
  bool _autoApprove = false;
  Set<String> _autoAnswered = const {};
  ({HostRef host, (String, String?, String?)? ssh, DirectHost? direct})? _approvalHost;
  Object _approvalScope = Object();
  var _answering = <String>{};
  final _previousQuestion = Expando<UserQuestionRequest>();
  final _submittedAnswers = <int, ({PendingPrompt draft, _QuestionReply reply})>{};
  final _earlyAnswers = <({UserQuestionRequest request, int turn, List<QuestionAnswer> answers})>[];
  // Edited or dismissed copies lose this association with the original reply.
  final _timedCopies = Expando<_QuestionReply>();
  // Locally retained drafts can reuse a request id. A failed Host submission
  // was already claimed and must receive a new one when explicitly resent.
  final _retainedDrafts = Expando<bool>();
  late CommandLog _commands = CommandLog();
  _RemoteCompaction? _compaction;
  var _localCommands = 0;
  String? _localCommand;

  /// Retained for retry, even when an opening timeout sent no bytes.
  /// Retrying its draft reuses the request id, which DSH dedups; on iOS a
  /// replacement attachment is a new submission even with the same name.
  ({String content, String requestId, _PromptHold cause})? _unsettled;

  /// Device minus Host clock; null until a live event was seen (and always
  /// null on the on-device engine, which shares the clock).
  Duration? _skew;
  bool _sameClock = false;

  static DshClient? _liveClient(AsyncValue<HostConnection?> connection) {
    final conn = connection.value;
    // While a changed SSH or direct host connects, Riverpod can retain the previous
    // client. Do not replay its pending cards or answer through it.
    if ((conn?.kind == HostKind.ssh || conn?.kind == HostKind.direct) &&
        (connection.isLoading || connection.hasError)) {
      return null;
    }
    return conn != null && conn.hasDsh ? conn.client : null;
  }

  DshClient? get _client => _liveClient(ref.read(activeConnectionProvider));

  bool get _canControl =>
      _synchronized && (_followEpoch?.isCurrent ?? true) && identical(_snapshotGeneration, _client?.mux.generation);

  // A Notifier survives dependency rebuilds. The captured Ref expires even
  // after A → B → A; the mux identity also changes when one client reconnects.
  // A later stop supersedes an earlier stop even within the same generation.
  bool _currentOperation(_ChatOperation operation) =>
      operation.ref.mounted &&
      identical(_client, operation.client) &&
      identical(operation.generation, operation.client.mux.generation) &&
      identical(operation.syncScope, _syncScope) &&
      _canControl &&
      (operation.stopAttempt == null || operation.stopAttempt == _stopAttempt);

  void _requireCurrent(_ChatOperation operation) {
    if (!_currentOperation(operation)) throw const _ObsoleteChatOperation();
  }

  bool _isMoving(String requestId) {
    final operation = _moving[requestId];
    return operation != null && _currentOperation(operation);
  }

  void _finishMoving(_ChatOperation operation, String requestId) {
    if (identical(_moving[requestId], operation)) _moving.remove(requestId);
  }

  /// The loaded durable log and the session header (deliverables, artifacts:
  /// see `artifacts.dart`). [ChatState.turns] changes whenever the log does.
  /// The Host's current follow window, before it is merged with retained UI history.
  SessionSnapshotEvent? get followSnapshot => _canControl ? _followSnapshot : null;

  /// Only events delivered after this baseline. A rewind can leave newer rows in the UI.
  Iterable<SessionLogEvent> get eventsAfterFollowSnapshot {
    final snapshot = followSnapshot;
    if (snapshot == null) return const [];
    return _transcript.eventsFrom(snapshot.cursor + 1).takeWhile((event) => event.seq <= _transcript.cursor);
  }

  Iterable<SessionLogEvent> get events => _transcript.events;
  SessionHeader? get header => _transcript.header;

  /// The last snapshot's projections (permission preset, plan mode: see
  /// `session_modes.dart`); later log events override them.
  SessionProjections get projections => _transcript.projections;

  @override
  ChatState build() {
    // Session ids and consent belong to one selected Host. A dependency
    // rebuild may reuse this Notifier for an identically named session there.
    // Reconnecting to the same Host keeps the existing conversation consent.
    final host = ref.watch(activeHostProvider);
    // Editing a saved SSH entry keeps its id. Follow the same connection
    // identity as the link, plus its trusted key, independently of its label.
    final ssh = host.kind == HostKind.ssh
        ? ref.watch(
            hostsProvider.select((hosts) {
              final config = hosts.sshById(host.id);
              return config == null ? null : (config.connectionKey, config.hostKeyType, config.hostKeyFingerprint);
            }),
          )
        : null;
    // A fresh direct sign-in replaces that saved entry, even at the same
    // URL. A network reconnect keeps it, just as it does for the Host link.
    final direct = host.kind == HostKind.direct ? ref.watch(directHostProvider(host.id)) : null;
    final target = (host: host, ssh: ssh, direct: direct);
    if (_approvalHost != target) {
      // A copied session can share its ID and sequence numbers with the old
      // Host. Never merge those logs or offer its prompts for retry here.
      _transcript = ChatTranscript();
      _lookupKey = null;
      _followSnapshot = null;
      _recentFirst = false;
      _commands = CommandLog();
      _model = _hostModel = null;
      _skew = null;
      _pending = const [];
      _unsettled = null;
      _inboxSeen.clear();
      _withdrawn.clear();
      _claimedAt.clear();
      _retryingFailed.clear();
      _approvalHost = target;
      _defaultModelSaveFailed = false;
      _approvalScope = Object();
      _answering = <String>{};
      _submittedAnswers.clear();
      _earlyAnswers.clear();
      _autoApprove = false;
      _autoAnswered = const {};
    }
    // Async continuations from the previous build no longer own these marks.
    _modelChange = null;
    _conversationContinuation = null;
    _historyRead = null;
    _moving.clear();
    _delivering.clear();
    _synchronized = false;
    _syncScope = Object();
    _resyncFuture = null;
    _resyncOwner = null;
    // Kept a minute after the last screen leaves (a quick switch back reuses
    // it), and as long as a turn, an unechoed prompt or auto-approve still
    // needs the stream.
    final link = ref.keepAlive();
    Timer? release;
    void releaseLater() {
      release?.cancel();
      release = Timer(const Duration(seconds: 60), () {
        if (_transcript.running || _pending.isNotEmpty || _autoApprove) {
          releaseLater();
        } else {
          link.close();
        }
      });
    }

    ref.onCancel(releaseLater);
    ref.onResume(() => release?.cancel());
    final client = ref.watch(activeConnectionProvider.select(_liveClient));
    ref.onDispose(() {
      // Invalidation runs before a lazy rebuild replaces the still-mounted Ref.
      _roomTasks.clear();
      _modelChange = null;
      _listenOwner = Object();
      _finishUsageTurn(UsageOutcome.unknown);
      _followEpoch?.retire();
      if (!_syncReady.isCompleted) _syncReady.complete(false);
      release?.cancel();
      _flush?.cancel();
      _flush = null;
      _stopTimeout?.cancel();
      _awayTimer?.cancel();
      _echoCheck?.cancel();
      _gapCheck?.cancel();
      unawaited(_sub?.cancel());
      unawaited(_states?.cancel());
    });
    // Not connected is a screen state (the composer explains it), not an
    // error. What was loaded stays until a new snapshot replaces it.
    _compaction = null;
    _commands.removeWhere((_, command) => command is CompactNotice);
    if (client == null) return _retained(loading: false);
    if (client.carrier case final RemoteTunnelCarrier carrier) {
      _compaction = _RemoteCompaction(ref, carrier, sessionId, (notice) {
        _commands[notice.id] = notice;
        state = state.copyWith(commands: _commandList());
      });
    }
    final continuation = sessionPanelsProvider(sessionId).select((panels) => panels.conversationContinuation);
    final continuationOwner = ref;
    ref.listen(continuation, (_, ending) {
      if (!continuationOwner.mounted || !identical(client, _client)) return;
      _conversationContinuation = ending;
      state = state.copyWith(
        conversationContinuation: _canControl ? ending : null,
        clearConversationContinuation: !_canControl || ending == null,
      );
    });
    _conversationContinuation = ref.read(continuation);
    // An external agent can leave the native session ID in place on this host.
    final owner = ref;
    bool selected() =>
        owner.read(currentSessionProvider) == sessionId &&
        (!owner.exists(activeAgentBackendProvider) || owner.read(activeAgentBackendProvider) == null);
    _sameClock = ref.read(activeConnectionProvider).value!.isLocal;
    if (_sameClock) {
      _quiet = false;
      // A scheduled turn can finish while both local streams are silent.
      // On return, give queued events time to catch up before reading the cursor.
      bool visible() => owner.read(appForegroundProvider) && owner.read(chatOnScreenProvider) && selected();
      void onReturn(bool? _, bool shown) {
        if (shown && _canControl && _gapCheck?.isActive != true && visible()) {
          _checkQuietFollow(_ChatOperation(owner, client, _syncScope), visible);
        }
      }

      ref.listen(appForegroundProvider, onReturn);
      ref.listen(chatOnScreenProvider, onReturn);
      // Picking a cached conversation from the sidebar keeps the same route.
      ref.listen(currentSessionProvider.select((id) => id == sessionId), onReturn);
    } else {
      final host = ref.read(activeHostProvider);
      bool liveNeeded() {
        if (ref.read(appForegroundProvider)) return true;
        final call = ref.read(callChatProvider);
        return call != null && call.host == host && call.sessionId == sessionId;
      }

      _onScreen(liveNeeded(), building: true);
      ref.listen(appForegroundProvider, (_, _) => _onScreen(liveNeeded()));
      ref.listen(callChatProvider, (_, _) => _onScreen(liveNeeded()));
    }
    if (host.kind == HostKind.ssh) {
      // SSH may answer a keepalive while this forwarded WebSocket is stuck.
      // Give the selected follow the same grace as the foreground SSH ping.
      // Any new attempt, chunk or snapshot makes this check obsolete.
      Timer? stalled;
      void arm() {
        final waiting = _syncReady, generation = client.mux.generation;
        stalled?.cancel();
        stalled = Timer(const Duration(seconds: 5), () {
          if (!waiting.isCompleted &&
              identical(generation, client.mux.generation) &&
              state.syncProgress?.transfer == null &&
              selected()) {
            client.mux.reconnect();
          }
        });
      }

      // Shrinking an oversized window or adopting a child route opens a
      // different follow without changing the retry count or mux generation.
      listenSelf((previous, next) {
        if (stalled?.isActive != true || identical(previous?.syncProgress, next.syncProgress)) return;
        final progress = next.syncProgress;
        if (progress == null || progress.transfer != null) {
          stalled?.cancel();
        } else if (progress.epoch.generation != null && progress.epoch.isCurrent) {
          arm();
        }
      });
      void checkFollow() {
        if (!owner.mounted || _sub == null || _canControl || !selected()) return;
        if (_watchEnd == _WatchEnd.retryable && client.mux.state == DshConnectionState.connected) {
          _relisten();
        }
        if (_watchEnd != null || state.syncProgress?.transfer != null || client.mux.generation == null) return;
        if (stalled?.isActive != true) arm();
      }

      _checkSshFollow = checkFollow;
      final kicks = ref.read(networkKicksProvider).listen((_) => checkFollow());
      ref.onDispose(() {
        _checkSshFollow = null;
        stalled?.cancel();
        unawaited(kicks.cancel());
      });
    }
    // Even a local session can exhaust its retries while the mux stays
    // connected in the background. No new generation will wake that watch.
    ref.listen(appForegroundProvider, (_, foreground) {
      if (foreground && _watchEnd == _WatchEnd.retryable && client.mux.state == DshConnectionState.connected) {
        _relisten();
      }
    });
    // Token speed and compaction for the activity pill (see run_pulse.dart).
    final pulse = ref.watch(runPulseProvider(sessionId));
    _listen(client, pulse, building: true);
    // The stream gives up after a long outage: follow again once reconnected.
    final buildOwner = ref;
    _states = client.mux.states.listen((connection) {
      if (!buildOwner.mounted || !identical(client, _client)) return;
      if (connection != DshConnectionState.connected) {
        _markSyncing();
        _compaction?.disconnected();
      }
      final stopping = _stoppingOperation;
      if (stopping != null && !_currentOperation(stopping)) _endStopping();
      if (connection == DshConnectionState.connected && _watchEnd != null) {
        _listen(client, pulse);
      }
    });
    return _retained(loading: _transcript.items.isEmpty);
  }

  /// How long the app may be out of sight before a running conversation on a
  /// remote host stops streaming tokens ([_quiet]).
  static const quietAfter = Duration(seconds: 30);
  Timer? _awayTimer;
  bool _awayLong = false;

  /// Remote hosts relay every streamed token as a frame of its own. While
  /// the app has been out of sight for [quietAfter], a running conversation
  /// follows without them (durable events, approvals and turn ends still
  /// arrive); back on screen it takes them up again from a fresh snapshot.
  bool _quiet = false;

  void _onScreen(bool onScreen, {bool building = false}) {
    _awayTimer?.cancel();
    _awayLong = false;
    if (!onScreen) {
      _awayTimer = Timer(quietAfter, () {
        _awayLong = true;
        _quietIfRunning();
      });
    } else if (_quiet) {
      _quiet = false;
      if (!building && _watchEnd == null) _relisten();
    }
  }

  void _quietIfRunning() {
    // The retained transcript can still say "running" while its replacement
    // snapshot is downloading. Recheck after the snapshot instead of restarting it.
    if (!_awayLong || _quiet || !ref.mounted || !_synchronized || !_transcript.running) return;
    _quiet = true;
    _relisten();
  }

  void _relisten() {
    final client = _client;
    if (client != null && _sub != null) _listen(client, ref.read(runPulseProvider(sessionId)));
  }

  /// The loaded conversation without its live parts (running, approvals,
  /// questions), across a new or a lost connection.
  ChatState _retained({required bool loading}) => ChatState(
    items: _transcript.items,
    title: _transcript.title,
    turns: _transcript.turns,
    todos: _transcript.todos,
    goal: _transcript.goal,
    conversationContinuation: null,
    hasMoreHistory: _transcript.hasMoreHistory,
    loading: loading,
    syncing: true,
    commands: _commandList(),
    model: _model,
    defaultModelSaveFailed: _defaultModelSaveFailed,
    pending: _placePending(),
    autoApprove: _autoApprove,
    autoAnswered: _autoAnswered,
    clockSkew: _skew ?? Duration.zero,
  );

  void _markSyncing({SessionSyncEvent? progress, bool building = false}) {
    _finishUsageTurn(UsageOutcome.unknown);
    _followEpoch?.retire();
    _followEpoch = progress?.epoch;
    _syncScope = Object();
    _historyRead = null;
    _synchronized = false;
    if (_syncReady.isCompleted) _syncReady = Completer<bool>();
    _stopTimeout?.cancel();
    _echoCheck?.cancel();
    _gapCheck?.cancel();
    _stoppingOperation = null;
    if (!building) {
      state = state.copyWith(
        syncing: true,
        stopping: false,
        loadingOlder: false,
        syncProgress: progress,
        clearSyncProgress: progress == null,
        clearSyncError: progress != null,
        clearConversationContinuation: true,
      );
    }
  }

  /// A first prompt may arrive immediately after session/create. Wait for the
  /// real baseline with one bounded future; keep the caller's draft meanwhile.
  /// An interrupt is never queued this way (it would target an unseen turn).
  /// A retired page request must not publish a timeout notice for a newer one.
  Future<bool> waitForSync({bool Function()? isCurrent}) async {
    if (isCurrent?.call() == false) return false;
    if (_canControl) return true;
    final owner = ref;
    final client = _client;
    final listener = _listenOwner;
    if (client == null) return false;
    final ready = await _syncReady.future.timeout(const Duration(seconds: 10), onTimeout: () => false);
    if (!owner.mounted ||
        !identical(client, _client) ||
        !identical(listener, _listenOwner) ||
        isCurrent?.call() == false) {
      return false;
    }
    if (ready && _canControl) return true;
    state = state.copyWith(notice: appL10n.stateChatSyncRequired);
    return false;
  }

  /// A smaller first snapshot never replaces readable history or a partial download.
  bool get canLoadRecent =>
      !_recentFirst && _followSnapshot == null && state.items.isEmpty && state.syncProgress?.transfer == null;

  /// Reopens the actual follow, even when the mux itself never disconnected.
  /// Deduplicated and bounded; only an applied fresh snapshot is success.
  /// Only an explicit retry of the still-stalled progress may discard
  /// already received chunks. A new chunk retires the old retry action.
  Future<bool> resync({SessionSyncEvent? stalled, bool recentFirst = false}) {
    if (recentFirst && !canLoadRecent) return Future.value(false);
    if (stalled != null && !identical(state.syncProgress, stalled)) return Future.value(false);
    if (_resyncFuture case final existing?) return existing;
    if (stalled == null && state.syncProgress?.transfer != null) return waitForSync();
    final client = _client;
    if (client == null) return Future.value(false);
    final owner = ref;
    // The mux may still look connected after a resume. Probe its underlying
    // SSH/relay link or wake a pending reconnect without dropping a live link.
    ref.read(hostLinkProvider(ref.read(activeHostProvider)))?.kick();
    final attempt = _resyncOwner = Object();
    // Keep this choice across transfer retries until the first snapshot lands.
    if (recentFirst) _recentFirst = true;
    state = state.copyWith(
      resyncing: true,
      syncing: true,
      streamLost: false,
      clearError: state.error == state.syncError,
      clearSyncError: true,
    );
    _listen(client, ref.read(runPulseProvider(sessionId)));
    final listener = _listenOwner;
    // A replacement may already be waiting for its ready frame. Let the
    // fresh watch join it instead of dropping a second socket mid-handshake.
    final mux = client.mux;
    if (mux.waitingToRetry || mux.state == DshConnectionState.unauthorized) {
      mux.reconnect();
    } else if (!recentFirst) {
      // An explicit retry must also recover when the network change went unnoticed.
      _checkSshFollow?.call();
    }
    final ready = _syncReady.future;
    return _resyncFuture = (() async {
      try {
        // The UI deadline makes retry available again. A slow transfer or a
        // retrying watch can still deliver its snapshot on this connection.
        return await ready.timeout(const Duration(seconds: 10), onTimeout: () => false) &&
            owner.mounted &&
            identical(client, _client) &&
            identical(listener, _listenOwner) &&
            _canControl;
      } finally {
        if (identical(_resyncOwner, attempt)) {
          _resyncOwner = null;
          _resyncFuture = null;
          if (owner.mounted && identical(client, _client)) state = state.copyWith(resyncing: false);
        }
      }
    })();
  }

  void _retireHostRequests() {
    for (final id in [..._transcript.pendingApprovals.keys, ..._transcript.pendingQuestions.keys]) {
      _transcript.apply(HostRequestCancelledEvent(id));
    }
  }

  /// Stop downloading this snapshot, not the Host turn or other streams.
  void cancelSync(SessionFollowEpoch epoch) {
    if (!identical(epoch, _followEpoch) || state.syncProgress?.transfer == null) return;
    _listenOwner = Object();
    unawaited(_sub?.cancel());
    _sub = null;
    _markSyncing();
    if (!_syncReady.isCompleted) _syncReady.complete(false);
    state = state.copyWith(streamLost: true, loading: false, syncError: appL10n.stateChatSyncCancelled);
  }

  void _listen(DshClient client, RunPulse pulse, {bool building = false}) {
    final owner = ref;
    final listener = _listenOwner = Object();
    _watchEnd = null;
    bool current() => owner.mounted && identical(listener, _listenOwner) && identical(client, _client);
    if (!_syncReady.isCompleted) _syncReady.complete(false);
    _syncReady = Completer<bool>();
    _markSyncing(building: building);
    unawaited(_sub?.cancel());
    // A new watch replays its own mux's pending requests. It cannot retract
    // cards forwarded only by the previous watch and settled while it was away.
    // Retire local cards before replay; consent and in-flight answers stay intact.
    // Replacing a client on the same Host can replay a card while its submission
    // is still in flight. A host change has already cleared the transcript.
    final previous = building ? Map.of(_transcript.pendingQuestions) : <String, UserQuestionRequest>{};
    _retireHostRequests();
    // A replacement client may already be ready. Its broadcast state stream
    // will not replay that transition over the old client's closed status.
    _transcript.apply(ConnectionStateEvent(client.mux.state));
    const defaults = WatchOptions();
    _sub = client
        .watch(
          sessionId,
          options: WatchOptions(
            assistantStream: !_quiet,
            turnWindow: _recentFirst ? const TurnWindow(1, 1) : defaults.turnWindow,
            maxMessages: _recentFirst ? 50 : defaults.maxMessages,
            includeSyncEvents: true,
            activate: true,
            activationAllowed: () {
              if (!current()) return false;
              return _activationAllowed;
            },
          ),
        )
        .listen(
          (event) {
            if (!current()) return;
            if (event is SessionErrorEvent) {
              // Remote hosts have no local engine log in the diagnostics ZIP.
              appErrorLog.record(AppErrorSource.session, event.message, StackTrace.empty);
            }
            if (event is SessionSyncEvent) {
              if (event.transfer == null) {
                _markSyncing(progress: event);
              } else if (identical(_followEpoch, event.epoch) && event.epoch.isCurrent && !_synchronized) {
                state = state.copyWith(syncProgress: event);
              }
              return;
            }
            if (event is ConnectionStateEvent && event.state != DshConnectionState.connected) {
              _markSyncing();
            }
            if (event is SessionSnapshotEvent) {
              if (!identical(event.followEpoch, _followEpoch) || !(event.followEpoch?.isCurrent ?? true)) return;
              // Recheck at delivery, not only when watch() emitted the frame.
              // A queued old snapshot cannot adopt a newer (or null) mux.
              if (event.followEpoch case final epoch?) {
                final generation = client.mux.generation;
                if (generation == null || !identical(epoch.generation, generation)) return;
              }
              previous.clear();
            } else if (event is UserQuestionRequestedEvent) {
              final live = event.request;
              final old = previous.remove(live.eventId);
              if (old != null && !identical(live, old) && live.sameForm(old) && jsonEquals(live.raw, old.raw)) {
                _previousQuestion[live] = _questionForCard(old);
              }
            } else if (event is HostRequestCancelledEvent) {
              previous.remove(event.eventId);
            }
            _trackClock(event);
            pulse.observe(event, skew: _sameClock ? Duration.zero : _skew);
            _trackModel(event);
            _trackCommands(event);
            _observeUsageTurn(event);
            _countTokens(event);
            final reconcile =
                (event is InboxSplicedEvent && event.seq > _transcript.cursor) ||
                (event is SessionSnapshotEvent && event.isResync);
            final before = reconcile ? _inboxIds() : const <String>{};
            if (event is SessionSnapshotEvent) _trackSnapshotClaims(event.events);
            // The Host can announce a plugin's turn on the status stream
            // while the local follow is silent. There is no send echo to check.
            if (_gapCheck != null && event is SessionLogEvent && event.seq > _transcript.cursor) {
              _gapCheck?.cancel();
              _gapCheck = null;
            } else if (_sameClock &&
                event is SessionStatusEvent &&
                _canControl &&
                event.running != _transcript.running) {
              _checkQuietFollow(_ChatOperation(owner, client, _syncScope));
            }
            final changed = _transcript.apply(event);
            if (_awayLong && !_quiet && _transcript.running) scheduleMicrotask(_quietIfRunning);
            if (reconcile) {
              final removed = before.difference(_inboxIds());
              if (event is InboxSplicedEvent) {
                for (final prompt in _pending) {
                  if (removed.contains(prompt.requestId)) _trackRemoval(prompt.requestId, event);
                }
              }
              // A restored claim is waiting again, not a failed submission.
              // The recovery splice can arrive before or after turn/end.
              final inbox = {for (final q in _transcript.inbox) ?q.requestId: q};
              _claimedAt.removeWhere((id, _) => inbox.containsKey(id));
              _withdrawn.removeAll(inbox.keys);
              final restored = event is InboxSplicedEvent
                  ? {for (final message in event.inserted) ?message.source.requestId}
                  : inbox.keys.toSet();
              _pending = List.unmodifiable([
                for (final prompt in _pending)
                  if (prompt.failed && restored.contains(prompt.requestId))
                    // Keep local prompts unplaced: _placePending derives the
                    // current inbox slot, or hides it while a move is in flight.
                    prompt.placed(null, null)
                  else
                    prompt,
              ]);
            }
            // A plugin may deliberately consume input without a user echo.
            // Only failed/cancelled claims need the older-Host recovery card.
            final endings = switch (event) {
              final TurnEndedEvent end => [end],
              SessionSnapshotEvent(:final events) =>
                events.whereType<TurnEndedEvent>().toList()..sort((a, b) => a.seq.compareTo(b.seq)),
              _ => <TurnEndedEvent>[],
            };
            for (final end in endings) {
              _settleClaims(end);
            }
            if (event is UserMessageEvent) {
              _dropEchoed([event]);
            } else if (event is SessionSnapshotEvent) {
              _dropEchoed(event.events);
            }
            if (_roomTasks.isNotEmpty && endings.isNotEmpty) _settleRoomTasks(endings);
            // The stopped turn is over, even when what waited in the inbox
            // starts the next one at once (running never reads false).
            if (event is TurnEndedEvent && state.stopping) _endStopping();
            _trackApprovals(event);
            if (event is SessionSnapshotEvent) {
              // A replacement transcript may have the same sequence bounds.
              _lookupKey = null;
              _snapshotGeneration = client.mux.generation;
              _followSnapshot = event;
              _recentFirst = false;
              _synchronized = true;
              // One publication: no ready state containing the old inbox.
              _publish(freshSnapshot: true);
              if (!_syncReady.isCompleted) _syncReady.complete(true);
              _activateInteraction();
            } else if (changed) {
              _schedule();
            }
          },
          onError: (Object e, StackTrace stack) {
            if (!current()) return;
            _watchEnd = WatchOptions.isTransientError(e) ? _WatchEnd.retryable : _WatchEnd.stopped;
            _markSyncing();
            if (!_syncReady.isCompleted) _syncReady.complete(false);
            if (e is DshRemoteException && e.code == 'session/not-found') {
              if (ref.read(currentSessionProvider) != sessionId) return;
              // create can succeed before the first follow fails. The first
              // message has already moved out of the shared new-chat slot.
              final unsent =
                  _followSnapshot == null &&
                  ref.exists(draftStoreProvider) &&
                  ref.read(draftStoreProvider).drafts.containsKey(ref.read(chatDraftOwnerProvider).keyFor(sessionId));
              if (!unsent) {
                ref.read(currentSessionProvider.notifier).select(null);
                return;
              }
            }
            appErrorLog.record(AppErrorSource.session, e, stack);
            final message = chatErrorText(e, action: appL10n.stateChatSyncInterrupted);
            state = state.copyWith(error: message, syncError: message, streamLost: true, loading: false);
          },
          onDone: () {
            if (!current()) return;
            _watchEnd ??= _WatchEnd.stopped;
            _markSyncing();
            if (!_syncReady.isCompleted) _syncReady.complete(false);
            state = state.copyWith(streamLost: true, loading: false);
          },
        );
  }

  Set<String> _inboxIds() => {for (final q in _transcript.inbox) ?q.requestId};

  // Some Hosts cancel the next-step claim while aborting a turn. Hide the
  // removed steer like any withdrawal, but keep our bytes until the turn
  // ends. A confirmed local withdrawal or a user echo drops them earlier.
  void _trackRemoval(String id, InboxSplicedEvent event) {
    if (event.canceled && (event.target != 'next-step' || _isMoving(id))) {
      _claimedAt.remove(id);
      _withdrawn.add(id);
    } else {
      _claimedAt[id] = (seq: event.seq, canceled: event.canceled);
    }
  }

  /// Replay only unseen queue mutations: a claim and its end can both happen
  /// during disconnection, leaving no inbox diff in the replacement snapshot.
  void _trackSnapshotClaims(List<SessionLogEvent> events) {
    if (_pending.isEmpty) return;
    final ours = {for (final prompt in _pending) prompt.requestId};
    final positions = <String, ({String target, int index})>{};
    final counts = <String, int>{};
    for (final prompt in _transcript.inbox) {
      final target = prompt.steering ? 'next-step' : 'next-turn';
      final index = counts[target] ?? 0;
      counts[target] = index + 1;
      if (ours.contains(prompt.requestId)) positions[prompt.requestId!] = (target: target, index: index);
    }
    final unseen = events.where((event) => event.seq > _transcript.cursor).toList()
      ..sort((a, b) => a.seq.compareTo(b.seq));
    for (final event in unseen.whereType<InboxSplicedEvent>()) {
      final end = event.start + event.removedCount;
      for (final entry in positions.entries.toList()) {
        final position = entry.value;
        if (position.target != event.target || position.index < event.start) continue;
        if (position.index < end) {
          positions.remove(entry.key);
          _trackRemoval(entry.key, event);
        } else {
          positions[entry.key] = (
            target: event.target,
            index: position.index + event.inserted.length - event.removedCount,
          );
        }
      }
      for (var i = 0; i < event.inserted.length; i++) {
        final id = event.inserted[i].source.requestId;
        if (id == null || !ours.contains(id)) continue;
        positions[id] = (target: event.target, index: event.start + i);
        _claimedAt.remove(id);
        _withdrawn.remove(id);
      }
    }
  }

  void _settleClaims(TurnEndedEvent end) {
    final recover = const {'error', 'aborted', 'interrupted'}.contains(end.reason.kind);
    final inbox = _inboxIds();
    final settled = <String>{};
    _claimedAt.removeWhere((id, claim) {
      if (claim.seq >= end.seq || inbox.contains(id)) return false;
      settled.add(id);
      return true;
    });
    if (recover) {
      _withdrawn.removeAll(settled);
      _pending = List.unmodifiable([
        for (final prompt in _pending) settled.contains(prompt.requestId) ? prompt.failedAt(end.seq) : prompt,
      ]);
    } else {
      _withdrawn.addAll(settled);
    }
  }

  /// Estimates [ChatState.clockSkew] from live durable events: arrival time
  /// minus Host time is skew plus delivery delay, so the smallest sample is
  /// the best estimate. Snapshot history and replays only ever overestimate
  /// and lose to live samples; anything over an hour is ignored as replay.
  void _trackClock(DshEvent event) {
    if (_sameClock || event is! SessionLogEvent) return;
    final sample = DateTime.now().difference(event.time);
    if (sample.abs() > const Duration(hours: 1)) return;
    final skew = _skew;
    if (skew == null || sample < skew) _skew = sample;
  }

  /// Auto-allows new approvals in auto mode; forgets answered ones once the
  /// Host withdraws them. Redeliveries (same eventId after a reconnect) are
  /// answered once.
  void _trackApprovals(DshEvent event) {
    switch (event) {
      case ApprovalRequestedEvent(:final request) when _autoApprove:
        unawaited(_autoAllow(request));
      case HostRequestCancelledEvent(:final eventId) when _autoAnswered.contains(eventId):
        _autoAnswered = Set.unmodifiable({..._autoAnswered}..remove(eventId));
      default:
        break;
    }
  }

  Future<void> _autoAllow(ApprovalRequest request) async {
    final client = _client;
    if (client == null || _autoAnswered.contains(request.eventId)) return;
    // Same-host reconnects retain the pending answer; another host retires it.
    final scope = _approvalScope;
    _autoAnswered = Set.unmodifiable({..._autoAnswered, request.eventId});
    state = state.copyWith(autoAnswered: _autoAnswered);
    try {
      await client.respondApproval(request, ApprovalDecision.allowOnce);
    } catch (e) {
      if (!ref.mounted || !identical(scope, _approvalScope)) return;
      // Put the card back so the person can answer it by hand.
      _autoAnswered = Set.unmodifiable({..._autoAnswered}..remove(request.eventId));
      final failure = chatError(e, action: appL10n.stateChatAutoApproveFailed);
      state = state.copyWith(autoAnswered: _autoAnswered, error: failure.text, errorDetail: failure.detail);
    }
  }

  bool _currentApproval(ApprovalRequest request) {
    if (!identical(_transcript.pendingApprovals[request.eventId], request)) return false;
    // The mux can already have delivered a cancellation/replacement while
    // this watch still has the old frame queued.
    final mux = _client?.mux;
    if (mux == null) return false;
    if (mux.generation == null) return true;
    final delivery = mux.pendingRequest(request.eventId);
    return delivery is ApprovalRequestedEvent && identical(delivery.request, request);
  }

  /// "本对话都允许": allows [request] (and anything else pending) once, then
  /// keeps allowing every new approval of this conversation.
  Future<void> allowAll(ApprovalRequest request) async {
    if (!_currentApproval(request)) return;
    setAutoApprove(true);
  }

  /// Turns auto-approve on (answering what is already pending) or off.
  void setAutoApprove(bool enabled) {
    _autoApprove = enabled;
    state = state.copyWith(autoApprove: enabled);
    if (!enabled) return;
    for (final pending in _transcript.pendingApprovals.values) {
      unawaited(_autoAllow(pending));
    }
  }

  void _trackCommands(DshEvent event) {
    switch (event) {
      case SessionSnapshotEvent(:final events, :final isResync):
        if (!isResync) _commands.removeWhere((_, c) => c.seq != null);
        events.forEach(_applyCommandEvent);
      case SessionLogEvent():
        if (event is UserMessageEvent && event.isHumanPrompt) _retireLocalCommand();
        _applyCommandEvent(event);
      default:
        break;
    }
  }

  void _applyCommandEvent(SessionLogEvent event) => _commands.apply(event);

  List<CommandNotice> _commandList() => _commands.view;

  // Without a host id there will never be a log position for this error.
  // Show it at the bottom only until the next interaction. Commands with
  // host ids keep their history, even if their replies arrive out of order.
  void _retireLocalCommand() {
    if (_localCommand case final id?) {
      _commands.remove(id);
      _localCommand = null;
    }
  }

  /// Only a bare `/compact` on an opted-in Remote Host bypasses
  /// `commands/execute`; either path reports inline as a [CommandNotice].
  Future<bool> runCommand(String line) async {
    final owner = ref;
    final client = _client;
    final trimmed = line.trim();
    if (client == null || !trimmed.startsWith('/')) return false;
    _retireLocalCommand();
    state = state.copyWith(clearError: true, commands: _commandList());
    final compaction = _compaction;
    if (trimmed == '/compact' && compaction != null) {
      final session = compaction.carrier.session;
      if (session == null || session.isClosed) {
        state = state.copyWith(error: appL10n.chatConnectToSend);
        return false;
      }
      if (compaction.supported) return compaction.run(start: true);
    }
    final space = trimmed.indexOf(RegExp(r'\s'));
    final name = trimmed.substring(1, space < 0 ? trimmed.length : space);
    final args = space < 0 ? null : trimmed.substring(space);
    final localId = 'local-${_localCommands++}';
    _localCommand = localId;
    // DSH logs command/run before executing, with its own commandId. The
    // execute response only returns that id after completion, so an optimistic
    // local row cannot be safely paired with a concurrent durable event.
    try {
      final result = await client.executeCommand(sessionId, trimmed);
      if (!owner.mounted) return false;
      final id = result.commandId;
      if (id == null) {
        // Invalid syntax or an unknown name: DSH logs nothing.
        if (_localCommand != localId) return false;
        _commands[localId] = CommandNotice(
          id: localId,
          name: name,
          args: args,
          done: true,
          success: false,
          text: result.text ?? appL10n.stateCommandMissing,
        );
      } else {
        if (_localCommand == localId) _localCommand = null;
        final durable = _commands[id];
        _commands[id] = CommandNotice(
          id: id,
          name: durable?.name ?? name,
          args: durable?.args ?? args,
          seq: durable?.seq,
          done: true,
          success: result.success,
          text: result.text ?? durable?.text,
          compactSummary: durable?.compactSummary,
        );
      }
      state = state.copyWith(commands: _commandList());
      return result.success;
    } catch (e) {
      if (!owner.mounted || _localCommand != localId) return false;
      _commands[localId] = CommandNotice(
        id: localId,
        name: name,
        args: args,
        done: true,
        success: false,
        text: chatErrorText(e, action: appL10n.stateCommandFailed),
      );
      state = state.copyWith(commands: _commandList());
      return false;
    }
  }

  void _trackModel(DshEvent event) {
    final ModelSelection? received;
    switch (event) {
      case ModelSelectedEvent(:final selection?) when event.seq > _transcript.cursor:
        received = selection;
      case SessionSnapshotEvent(:final events, :final projections, :final isResync):
        // The Host's next request can change on another device without a
        // model/selection entry in this window. Only a newer log entry wins.
        final projected = projections.nextModel;
        final latest = events.reversed.whereType<ModelSelectedEvent>().where((e) => e.selection != null).firstOrNull;
        final useLog = latest != null && (projected == null || latest.seq > projections.asOfSeq);
        final seq = useLog ? latest.seq : projections.asOfSeq;
        if (isResync && _hostModel != null && seq < _transcript.cursor) return;
        received = useLog ? latest.selection : projected;
      default:
        return;
    }
    if (received == null) return;
    _hostModel = received;
    if (_modelChange == null) _model = received;
  }

  /// Coalesces streaming updates to roughly one rebuild per frame.
  void _schedule() {
    _dirty = true;
    _flush ??= Timer(const Duration(milliseconds: 32), () {
      _flush = null;
      if (_dirty) _publish();
    });
  }

  // Only defer on explicit Host evidence. Older snapshots omit the preset
  // projection, and a new, blank session still needs its normal activation.
  bool get _unassignedHistory =>
      header?.origin != 'subagent' &&
      header?.agentPreset == null &&
      projections.blank == false &&
      projections.has('agentPreset') &&
      projections.values['agentPreset'] == null;

  void _publish({bool freshSnapshot = false}) {
    _dirty = false;
    _moving.removeWhere((_, operation) => !_currentOperation(operation));
    final items = _transcript.items;
    // An RPC acknowledgement isn't a saved tool result. Keep a local editable
    // copy only when this very call closed without one (#4163). A later turn
    // can reuse a provider call ID, so the key includes the tool/call sequence.
    _earlyAnswers.removeWhere((early) {
      final calls = events.whereType<ToolCallEvent>().where(
        (e) => e.turn == early.turn && e.callId == early.request.waitCallId,
      );
      if (calls.isEmpty) {
        final latest = _transcript.turns.lastOrNull;
        return latest == null || !latest.running || latest.turn != early.turn;
      }
      final call = calls.singleOrNull;
      if (call != null && call.name == 'ask_user_question' && _sameQuestions(call, early.request)) {
        _rememberAnswer(early.request, call, early.answers);
      }
      return true;
    });
    _submittedAnswers.removeWhere((seq, answer) {
      final tool = items.reversed.whereType<ToolChatItem>().where((item) => item.callSeq == seq).firstOrNull;
      if (tool?.status == ToolStatus.running) return false;
      final reply = answer.reply;
      final request = reply.request;
      final receipt = _questionReceipt(reply, tool);
      if (receipt != null) {
        // The gateway only sends cancellation to the other clients. A lost
        // HTTP reply must not leave this card intercepting the next prompt.
        final mux = _client?.mux;
        final delivery = mux?.pendingRequest(request.eventId);
        if (delivery is UserQuestionRequestedEvent && identical(delivery.request, request)) {
          mux!.resolvePendingRequest(request.eventId);
        }
      }
      final expired = receipt == _QuestionReceipt.expired;
      if (tool?.failure?.code == 'TOOL_OUTCOME_UNKNOWN' || expired || receipt == _QuestionReceipt.different) {
        final timed =
            receipt != _QuestionReceipt.different &&
                request.timed &&
                request.waitCallId == reply.call.callId &&
                _sameQuestions(reply.call, request)
            ? reply
            : null;
        if (timed != null && _continuedAnswerSaved(timed, legacy: expired)) return true;
        final copy = answer.draft.failedAt(_transcript.cursor);
        if (timed != null) _timedCopies[copy] = timed;
        _pending = List.unmodifiable([..._pending, copy]);
      }
      return true;
    });
    final running = _transcript.running;
    if (!running) {
      _stopTimeout?.cancel();
      _stoppingOperation = null;
    }
    if (_withdrawn.isNotEmpty) {
      final inbox = _inboxIds();
      _pending = List.unmodifiable(
        _pending.where(
          (p) => p.failed || !_withdrawn.contains(p.requestId) || inbox.contains(p.requestId) || _isMoving(p.requestId),
        ),
      );
      // A moving prompt's mark waits: if it never comes back, it goes then.
      _withdrawn.retainAll(_moving.keys.where(_isMoving));
    }
    if (_claimedAt.isNotEmpty) {
      final pendingIds = _pending.map((prompt) => prompt.requestId).toSet();
      _claimedAt.removeWhere((requestId, _) => !pendingIds.contains(requestId));
    }
    // A fresh baseline that carries the inbox is the Host saying what it
    // holds. A prompt that is neither there nor echoed, and is not waiting on
    // its own prompt answer, did not make it: stop showing it as on its way.
    // A claimed one left the inbox for the agent; its turn end settles it.
    if (freshSnapshot && _pending.isNotEmpty && _transcript.projections.has('inbox')) {
      final inbox = _inboxIds();
      _pending = List.unmodifiable([
        for (final prompt in _pending)
          if (!prompt.failed &&
              !_delivering.contains(prompt.requestId) &&
              !_isMoving(prompt.requestId) &&
              !inbox.contains(prompt.requestId) &&
              !_claimedAt.containsKey(prompt.requestId))
            prompt.failedAt(_transcript.cursor)
          else
            prompt,
      ]);
    }
    final pending = _placePending();
    if (_echoCheck?.isActive == true && !pending.any(_awaitingEcho)) _echoCheck?.cancel();
    state = ChatState(
      items: items,
      running: running,
      streamLost: freshSnapshot ? false : state.streamLost,
      syncing: !_canControl,
      syncProgress: freshSnapshot ? null : state.syncProgress,
      passiveHistory:
          (freshSnapshot ? _unassignedHistory : state.passiveHistory) &&
          !running &&
          _transcript.inbox.isEmpty &&
          _transcript.pendingApprovals.isEmpty &&
          _transcript.pendingQuestions.isEmpty &&
          _transcript.goal == null,
      resyncing: state.resyncing,
      stopping: running && state.stopping,
      title: _transcript.title,
      approvals: _pendingApprovalsList(),
      questions: _pendingQuestionsList(),
      hasMoreHistory: _transcript.hasMoreHistory,
      loading: false,
      loadingOlder: state.loadingOlder,
      error: freshSnapshot ? null : state.error,
      errorDetail: freshSnapshot ? null : state.errorDetail,
      writerHeldRequestId: freshSnapshot ? null : state.writerHeldRequestId,
      rejectedModelRequestId: freshSnapshot ? null : state.rejectedModelRequestId,
      syncError: freshSnapshot ? null : state.syncError,
      defaultModelSaveFailed: _defaultModelSaveFailed,
      notice: freshSnapshot ? null : state.notice,
      connection: _transcript.connectionState,
      model: _model,
      pending: pending,
      autoApprove: _autoApprove,
      autoAnswered: _autoAnswered,
      commands: _commandList(),
      turns: _transcript.turns,
      todos: _transcript.todos,
      goal: _transcript.goal,
      conversationContinuation: _canControl ? _conversationContinuation : null,
      clockSkew: _skew ?? Duration.zero,
    );
  }

  List<ApprovalRequest> _pendingApprovalsList() {
    final map = _transcript.pendingApprovals;
    if (identical(map, _approvalsMap)) return _approvalsList;
    _approvalsMap = map;
    return _approvalsList = map.isEmpty ? const [] : List<ApprovalRequest>.unmodifiable(map.values);
  }

  // The form's PageStorage draft belongs to the first delivery. On replay
  // keep its identity across client replacements, but never restore a consent
  // selection this way. _submitQuestion still uses the live mux delivery.
  UserQuestionRequest _questionForCard(UserQuestionRequest live) {
    final previous = _previousQuestion[live];
    if (previous == null) return live;
    for (var i = 0; i < live.questions.length; i++) {
      if (!live.acceptsCustomAnswer(i)) return live;
    }
    return previous;
  }

  List<UserQuestionRequest> _pendingQuestionsList() {
    final map = _transcript.pendingQuestions;
    if (identical(map, _questionsMap)) return _questionsList;
    _questionsMap = map;
    return _questionsList = map.isEmpty
        ? const []
        : List<UserQuestionRequest>.unmodifiable(map.values.map(_questionForCard));
  }

  /// Our pending prompts with their inbox slot, plus prompts waiting in the
  /// inbox that this device didn't send (another client, or before a restart).
  /// What DSH put there itself for the model ([PendingPrompt.isEngineNote])
  /// is left out: it is not anyone's message waiting to be sent, and nothing
  /// here may move it.
  List<PendingPrompt> _placePending() {
    final inbox = _transcript.inbox;
    final inboxIds = {for (final q in inbox) q.id};
    _inboxSeen.removeWhere((id, _) => !inboxIds.contains(id));
    if (inbox.isEmpty && _moving.isEmpty && _claimedAt.isEmpty) return _pending;
    final byRequest = {for (final q in inbox) ?q.requestId: q};
    final ours = {for (final p in _pending) p.requestId};
    InboxSlot slotOf(QueuedPrompt q) => q.steering ? InboxSlot.nextStep : InboxSlot.nextTurn;
    final placed = [
      for (final p in _pending)
        if (_isMoving(p.requestId))
          p.withMode(SendMode.now)
        else if (byRequest[p.requestId] case final q?)
          p.placed(q.id, slotOf(q), source: q.message.source)
        else if (p.failed || _claimedAt[p.requestId]?.canceled != true)
          p,
      for (final q in inbox)
        if (!ours.contains(q.requestId))
          PendingPrompt(
            requestId: q.requestId ?? q.id,
            text: q.text,
            time: _inboxSeen.putIfAbsent(q.id, DateTime.now),
            mode: q.steering ? SendMode.steer : SendMode.queue,
            inboxId: q.id,
            slot: slotOf(q),
            // Attachments sent elsewhere have no bytes here to send again.
            resendable: q.message.source.isHuman && q.message.parts.every((p) => p is TextPart),
            sourceKind: q.message.source.kind,
            sourceForm: switch (q.message.source.raw['form']) {
              final String form => form,
              _ => null,
            },
          ),
    ];
    return List.unmodifiable(placed.where((p) => !p.isEngineNote));
  }

  /// What waits in the inbox, in the order the agent takes it: every
  /// interjection with the first queued prompt, then the rest of the queue
  /// one turn each.
  List<PendingPrompt> _waiting() {
    final placed = {for (final p in _placePending()) ?p.inboxId: p};
    return [for (final q in _transcript.inbox) ?placed[q.id]];
  }

  // An older queued prompt may start immediately after the previous turn.
  // Match the confirmed user message to its own turn, including on resync.
  void _settleRoomTasks(List<TurnEndedEvent> endings) {
    _roomTasks.removeWhere((id, seq) => seq == null && !_pending.any((p) => p.requestId == id && !p.failed));
    for (final end in endings) {
      if (!_roomTasks.values.any((seq) => seq != null && seq < end.seq)) continue;
      final turn = _transcript.turns.reversed.where((t) => t.endSeq == end.seq).firstOrNull;
      var matched = false;
      _roomTasks.removeWhere((id, seq) {
        if (seq == null) return false;
        if (seq >= end.seq) return false;
        if (turn != null && seq > turn.startSeq) matched = true;
        return true;
      });
      if (matched) petRoomTaskEnded(ref, sessionId, end);
      if (_roomTasks.isEmpty) break;
    }
  }

  /// Reconcile newly received echoes, not a bounded tail of rendered history.
  void _dropEchoed(Iterable<SessionLogEvent> events) {
    if (_pending.isEmpty) return;
    final echoed = <String>{};
    final replies = <String>{};
    for (final event in events.whereType<UserMessageEvent>()) {
      if (event.isHumanPrompt && event.requestId != null) {
        final id = event.requestId!;
        echoed.add(id);
        if (_roomTasks.containsKey(id) && !event.message.source.raw.containsKey('principal')) {
          _roomTasks[id] = event.seq;
        }
      }
      final source = event.message.source;
      if (source.kind == 'user-question-reply' && source.raw['callId'] is String) {
        replies.add(source.raw['callId'] as String);
      }
    }
    if (echoed.isEmpty && replies.isEmpty) return;
    final rest = _pending.where((p) {
      if (echoed.contains(p.requestId)) return false;
      final timed = _timedCopies[p];
      return timed == null || !replies.contains(timed.call.callId) || !_continuedAnswerSaved(timed);
    }).toList();
    if (rest.length != _pending.length) _pending = List.unmodifiable(rest);
  }

  /// Sends [text] with [attachments]; resolves to `false` when it could not be
  /// delivered. Files are staged for a receipt or referenced by their
  /// uploaded workspace path; images go inline.
  ///
  /// While a turn runs, [mode] picks how the message reaches the agent; when
  /// idle every mode just starts a turn.
  ///
  /// [verbatim] sends [text] exactly as given (trimmed only to decide it is
  /// empty): the pending bubble, the retry key and the prompt all carry it.
  /// [beforeDeliver] runs once this send has chosen its request id (a retry of
  /// an unsettled send keeps the old one) and before anything goes out, for a
  /// side channel keyed by that id (伙伴小屋's context). Its failure fails the
  /// send like any other; false drops the send quietly.
  Future<bool> send(
    String text, {
    List<DraftAttachment> attachments = const [],
    SendMode mode = SendMode.now,
    bool verbatim = false,
    String? originalRequestId,
    Future<bool> Function(String requestId)? beforeDeliver,
    bool Function()? deliveryAllowed,
  }) async {
    final client = _client;
    final trimmed = text.trim();
    if (client == null || (trimmed.isEmpty && attachments.isEmpty)) {
      return false;
    }
    final body = verbatim ? text : trimmed;
    if (!_canControl && (mode == SendMode.interrupt || !await waitForSync())) return false;
    if (!ref.mounted || !identical(client, _client) || !_canControl) return false;
    final operation = _ChatOperation(ref, client, _syncScope);
    final host = ref.read(activeHostProvider);
    final hostScope = _approvalScope;
    final content = _contentKey(body, attachments);
    final retrying = originalRequestId != null || _unsettled?.content == content;
    final requestId = originalRequestId ?? (retrying ? _unsettled!.requestId : _requestId());
    final wasUnknown = promptOutcomeUnknown(requestId);
    _unsettled = null;
    // Retired on the same Host: the text comes back. A send that may have landed (or a retry of
    // one) keeps its request id for the next try, so the Host takes it once.
    bool retire({bool uncertain = false}) {
      if ((uncertain || retrying) && ref.mounted && identical(_client, operation.client)) {
        _unsettled = (
          content: content,
          requestId: requestId,
          cause: uncertain || wasUnknown ? _PromptHold.unknown : _PromptHold.retired,
        );
      }
      return _retireSend(requestId);
    }

    final running = state.running;
    final effective = running ? (mode == SendMode.now ? SendMode.steer : mode) : SendMode.now;
    if (attachments.isNotEmpty && client.supportsWorkspaceUpload) {
      operation.upload = ValueNotifier<PromptUpload?>(null);
    }
    _pending = List.unmodifiable([
      ..._pending,
      PendingPrompt(
        requestId: requestId,
        text: body,
        time: DateTime.now(),
        mode: effective,
        attachments: List.unmodifiable(attachments),
        upload: operation.upload,
      ),
    ]);
    _delivering.add(requestId);
    // A retried request can already be in the log; the Host will not echo it twice.
    if (retrying) _dropEchoed(_transcript.events);
    _retireLocalCommand();
    state = state.copyWith(
      pending: _placePending(),
      commands: _commandList(),
      // A lost stream keeps saying so.
      clearError: !state.streamLost,
      clearNotice: true,
    );
    try {
      if (beforeDeliver != null) {
        final go = await beforeDeliver(requestId);
        if (!_currentOperation(operation)) return retire();
        if (!go) {
          // The caller let it go (伙伴小屋 left this conversation meanwhile):
          // nothing went out, so nothing waits and nothing failed.
          _pending = List.unmodifiable(_pending.where((p) => p.requestId != requestId));
          state = state.copyWith(pending: _placePending());
          return false;
        }
      }
      // A prompt ID covers a repeated prompt, but not an upload or a
      // cancel. The Host may already be answering this request.
      bool settledRetry() {
        if (!retrying || (attachments.isEmpty && effective != SendMode.interrupt)) return false;
        if (_inboxIds().contains(requestId)) _retireSend(requestId);
        if (_pending.any((p) => p.requestId == requestId)) return false;
        _sent(host);
        return true;
      }

      if (settledRetry()) return true;
      final receipts = await _stageFiles(operation, attachments);
      if (!_currentOperation(operation)) return retire();
      var promptMode = effective == SendMode.steer ? PromptMode.steer : PromptMode.queue;
      String? stopFailed;
      // Interrupt stops first, then sends: DSH keeps the inbox across a stop
      // but only starts the next turn for a prompt that arrives after it (one
      // queued before the stop would wait for whatever is sent next). After
      // the turn has ended, too: an accepted cancel returns while the turn is
      // still winding down, and if it hands an unread interjection back to
      // the inbox it drops the wake of a prompt that came in meanwhile (#1762).
      if (effective == SendMode.interrupt) {
        if (settledRetry()) return true;
        final stopped = await _stop(operation);
        // Retirement is not a failed cancel: it must never fall back to steer.
        if (!_currentOperation(operation)) return retire();
        if (stopped) {
          final idle = await _waitForIdleAfterStop(operation);
          if (!_currentOperation(operation)) return retire();
          if (!idle) {
            _endStopping(appL10n.stateChatStopFailed);
            return retire();
          }
        } else {
          // The turn goes on: the message joins it instead.
          promptMode = PromptMode.steer;
          stopFailed = appL10n.stateChatStopSteered;
          _pending = List.unmodifiable([
            for (final p in _pending) p.requestId == requestId ? p.withMode(SendMode.steer) : p,
          ]);
          state = state.copyWith(pending: _placePending());
        }
      }
      if (settledRetry()) return true;
      final notice = await _deliver(
        operation,
        body,
        attachments,
        receipts,
        requestId: requestId,
        mode: promptMode,
        deliveryAllowed: deliveryAllowed,
      );
      _sent(host);
      if (ref.mounted && ref.exists(chatAlertsProvider)) {
        ref.read(chatAlertsProvider.notifier).markPromptActivity(host, sessionId);
      }
      // A replacement watch can already have published its snapshot before
      // this acknowledgement. Check for a silent echo on that same client.
      if (!_currentOperation(operation)) {
        if (operation.ref.mounted && identical(client, _client) && _canControl) {
          _checkEcho(_ChatOperation(ref, client, _syncScope), requestId);
        }
        return true;
      }
      _checkEcho(operation, requestId);
      state = state.copyWith(error: stopFailed, notice: notice);
      return true;
    } catch (e) {
      // The echo or durable inbox/claim/end feedback proves acceptance (also when a preparation
      // failure never writes a user/message echo, and across a reconnect of the same Host).
      if (ref.mounted &&
          identical(hostScope, _approvalScope) &&
          identical(_client, operation.client) &&
          (!_pending.any((p) => p.requestId == requestId) ||
              _pending.any((p) => p.requestId == requestId && p.failed) ||
              _claimedAt.containsKey(requestId) ||
              _withdrawn.contains(requestId) ||
              _inboxIds().contains(requestId))) {
        _sent(host);
        return true;
      }
      final unknown = _outcomeUnknown(e, attachments);
      if (!_currentOperation(operation)) return retire(uncertain: unknown);
      _recordSendFailure(operation, e, unknown: unknown);
      // An opening timeout sent no bytes on this attempt. Retain the
      // id as well, since an earlier retry may already have reached the Host.
      if (unknown || e is DshTransportException && e.timeoutStage == DshHttpTimeoutStage.opening) {
        _unsettled = (
          content: content,
          requestId: requestId,
          cause: unknown || wasUnknown ? _PromptHold.unknown : _PromptHold.openingTimeout,
        );
      }
      _pending = List.unmodifiable(_pending.where((p) => p.requestId != requestId));
      final failure = _sendFailure(e);
      state = state.copyWith(
        pending: _placePending(),
        error: failure.text,
        errorDetail: failure.detail,
        writerHeldRequestId: e is DshRemoteException && e.code == 'session/writer-held' ? requestId : null,
        rejectedModelRequestId: switch (e) {
          DshRemoteException(code: 'session/model-unavailable' || 'session/provider-models-unavailable') => requestId,
          _ => null,
        },
      );
      if (ref.exists(chatAlertsProvider)) {
        ref
            .read(chatAlertsProvider.notifier)
            .reportSendFailure(
              host: ref.read(activeHostProvider),
              sessionId: sessionId,
              title: state.title,
              text: failure.text,
              detail: failure.detail,
            );
      }
      return false;
    } finally {
      _delivering.remove(requestId);
      if (_roomTasks.isNotEmpty && _roomTasks[requestId] == null && !_pending.any((p) => p.requestId == requestId)) {
        _roomTasks.remove(requestId);
      }
    }
  }

  /// Has the Host run again, in place and with no new message, the failed
  /// turn it offered as [ChatState.conversationContinuation]. False when it
  /// refused; the turn stays as it was and the error says why. A second press
  /// while the first is on its way does nothing.
  Future<bool> continueFailedTurn() async {
    final client = _client;
    if (client == null || state.conversationContinuation == null || _continuing) return false;
    _continuing = true;
    try {
      await client.continueConversation(sessionId);
      return true;
    } catch (e) {
      if (ref.mounted && identical(client, _client)) {
        _showError(chatError(e, action: appL10n.stateSendFailed));
      }
      return false;
    } finally {
      _continuing = false;
    }
  }

  bool _continuing = false;

  /// The composer has moved on since this send failed. Keep the original
  /// message editable without merging it into the next draft or sending it.
  void keepFailedDraft(String text, List<DraftAttachment> attachments) {
    final body = text.trim();
    final retry = _unsettled?.content == _contentKey(body, attachments) ? _unsettled : null;
    final prompt = PendingPrompt(
      requestId: retry?.requestId ?? _requestId(),
      text: body,
      time: DateTime.now(),
      attachments: List.unmodifiable(attachments),
      failureSeq: _transcript.cursor,
    );
    _retainedDrafts[prompt] = true;
    if (retry != null) _unsettled = null;
    _pending = List.unmodifiable([..._pending, prompt]);
    state = state.copyWith(pending: _placePending());
  }

  /// Only discard the retained local copy, never an inbox entry restored
  /// by the Host while the confirmation was open.
  void discardFailed(PendingPrompt prompt) {
    if (!prompt.failed || _inboxIds().contains(prompt.requestId)) return;
    final kept = _pending.where((p) => !identical(p, prompt));
    _pending = List.unmodifiable(kept);
    state = state.copyWith(pending: _placePending());
  }

  /// Explicit recovery for an older Host that lost a claimed input. It never
  /// writes into the composer, and rechecks identity after the editor/sync wait.
  Future<bool> retryFailed(PendingPrompt prompt, String text) async {
    if (!_retryingFailed.add(prompt.requestId)) return false;
    try {
      final client = _client;
      if (client == null) return false;
      final operation = _ChatOperation(ref, client, _syncScope);
      if (!await waitForSync() || !_currentOperation(operation)) return false;
      final current = _pending.where((p) => p.requestId == prompt.requestId).firstOrNull;
      if (current == null ||
          !current.failed ||
          current.failureSeq != prompt.failureSeq ||
          _inboxIds().contains(prompt.requestId) ||
          _transcript.items.whereType<UserChatItem>().any((item) => item.requestId == prompt.requestId)) {
        return false;
      }
      final edited = text.trim();
      if (edited.isEmpty && current.attachments.isEmpty) return false;
      if (_retainedDrafts[current] == true) {
        // A changed message needs its own key. Move that key to the failed
        // copy too so a late echo still settles it after intervening sends.
        final owner = _approvalScope;
        _pending = List.unmodifiable(_pending.where((p) => !identical(p, current)));
        final ok = await send(
          edited,
          attachments: current.attachments,
          originalRequestId: edited == current.text ? current.requestId : null,
        );
        if (!ok && ref.mounted && identical(owner, _approvalScope)) {
          keepFailedDraft(edited, current.attachments);
        }
        return ok;
      }
      _pending = List.unmodifiable([
        for (final p in _pending) p.requestId == current.requestId ? p.failedAt(p.failureSeq!, editedText: edited) : p,
      ]);
      state = state.copyWith(pending: _placePending());
      final ok = await send(edited, attachments: current.attachments);
      if (!_currentOperation(operation)) return false;
      if (ok) {
        _pending = List.unmodifiable(_pending.where((p) => p.requestId != current.requestId));
        _publish();
      }
      return ok;
    } finally {
      _retryingFailed.remove(prompt.requestId);
    }
  }

  /// The watch this send was started against is gone (a new follow, another
  /// Host, a later stop): its answer can no longer be matched to the bubble.
  /// The optimistic bubble goes with it instead of waiting forever — a Host
  /// that did take the prompt still echoes it, and a send that never went out
  /// leaves its text to the screen (「没发出去」 hands it back to the composer).
  bool _retireSend(String requestId) {
    if (!ref.mounted) return false;
    if (_pending.any((p) => p.requestId == requestId)) {
      _pending = List.unmodifiable(_pending.where((p) => p.requestId != requestId));
      state = state.copyWith(pending: _placePending());
    }
    return false;
  }

  /// Prompts taken out of the inbox will not be put back (this app stopped
  /// owning that conversation first): their bubbles go, and the screen puts
  /// their text back, instead of leaving them waiting forever.
  List<PendingPrompt> _retireTaken(List<PendingPrompt> prompts) {
    if (prompts.isEmpty || !ref.mounted) return const [];
    final gone = {for (final prompt in prompts) prompt.requestId};
    _pending = List.unmodifiable(_pending.where((p) => !gone.contains(p.requestId)));
    state = state.copyWith(pending: _placePending());
    return List.unmodifiable(prompts);
  }

  bool _awaitingEcho(PendingPrompt prompt) =>
      !prompt.failed && prompt.inboxId == null && !_claimedAt.containsKey(prompt.requestId);

  // A prompt can be accepted over RPC while a suspended follow
  // stays silent. Check once, and reopen only if the Host log moved ahead.
  void _checkEcho(_ChatOperation operation, String id) {
    if (_echoCheck?.isActive == true) return;
    if (!_pending.any((p) => p.requestId == id && _awaitingEcho(p)) || _inboxIds().contains(id)) return;
    // One read covers the session. A later send must not postpone the first
    // check or cancel it just because the later message already arrived.
    bool missing() {
      final inbox = _inboxIds();
      return _pending.any(
        (p) => _awaitingEcho(p) && !_delivering.contains(p.requestId) && !inbox.contains(p.requestId),
      );
    }

    _echoCheck = Timer(const Duration(seconds: 10), () => _repairGap(operation, missing));
  }

  void _checkQuietFollow(_ChatOperation operation, [bool Function()? visible]) {
    final cursor = _transcript.cursor;
    _gapCheck?.cancel();
    _gapCheck = Timer(
      const Duration(seconds: 2),
      () => _repairGap(operation, () => _transcript.cursor == cursor && (visible?.call() ?? true)),
    );
  }

  Future<void> _repairGap(_ChatOperation operation, bool Function() missing) async {
    if (!_currentOperation(operation) || !missing()) return;
    final SessionProjections? live;
    try {
      live = await operation.client.projections(sessionId);
    } on DshException {
      return; // A failed read cannot establish a gap.
    }
    if (_currentOperation(operation) && missing() && live != null && live.asOfSeq > _transcript.cursor) {
      _relisten();
    }
  }

  /// A message went out: one more turn in the usage statistics (only how
  /// many), and in today's square of 过去一年的对话 — unless it was to her in
  /// the companion room, which counts her lines itself.
  void _sent(HostRef host) {
    if (!ref.mounted) return;
    ref.read(usageStatsProvider.notifier).count(UsageCount.turns);
    if (!ref.read(companionSessionFilterProvider)(host, sessionId)) {
      ref.read(talkDaysProvider.notifier).count();
    }
  }

  void _finishUsageTurn(UsageOutcome outcome) {
    _usageTurnEnd?.call(outcome);
    _usageFirstText?.call(UsageOutcome.unknown);
    _usageTurnEnd = null;
    _usageFirstText = null;
    _usageTurn = null;
    _usageAttempt = null;
  }

  void _observeUsageTurn(DshEvent event) {
    if (event is SessionLogEvent && event.seq <= _transcript.cursor) return;
    switch (event) {
      case TurnStartedEvent(:final turn):
        if (_usageTurn == turn) return;
        _finishUsageTurn(UsageOutcome.unknown);
        final stats = ref.read(usageStatsProvider.notifier);
        _usageTurnEnd = stats.beginOperation(_sameClock ? UsageOperation.chatTurnLocal : UsageOperation.chatTurnRemote);
        if (_usageTurnEnd == null) return;
        _usageTurn = turn;
        _usageFirstText = stats.beginOperation(
          _sameClock ? UsageOperation.chatFirstTextLocal : UsageOperation.chatFirstTextRemote,
        );
      case AssistantStreamStarted(:final turn, :final attemptId) when turn == _usageTurn:
        _usageAttempt = attemptId;
      case AssistantChunkEvent(attemptId: final id, chunk: TextDeltaChunk(:final text))
          when id == _usageAttempt && text.trim().isNotEmpty:
        _usageFirstText?.call(UsageOutcome.ready);
        _usageFirstText = null;
      case TurnEndedEvent(:final turn, :final reason) when turn == _usageTurn:
        _finishUsageTurn(switch (reason.kind) {
          'completed' => UsageOutcome.ready,
          'aborted' => UsageOutcome.cancelled,
          'error' || 'blocked' || 'max-tokens' => UsageOutcome.failed,
          _ => UsageOutcome.unknown,
        });
      default:
        break;
    }
  }

  /// A model call finished on the host: the tokens its provider reported go
  /// to the usage statistics. Only a new log record (after the cursor, before
  /// [Transcript.apply] moves it), never a snapshot's history, so a
  /// reconnect replays nothing twice. A call that reported no usage adds
  /// nothing.
  void _countTokens(DshEvent event) {
    if (event is! SessionLogEvent || event.seq <= _transcript.cursor || !ref.mounted) return;
    if (event is! AssistantMessageEvent && event is! AssistantAttemptEvent) return;
    final stats = ref.read(usageStatsProvider.notifier);
    if (stats.observesChatLogUsage) {
      final partial = event is! AssistantMessageEvent || event.interrupted;
      final raw = event.data['usage'];
      final usage = raw is Map<String, Object?>
          ? raw
          : partial
          ? _attemptUsage(event.data['stream'])
          : null;
      final reported = usage?['reported'];
      stats.chatLogUsage(reported is Map<String, Object?> ? reported : usage, partial: partial, local: _sameClock);
    }
    if (event is! AssistantMessageEvent) return;
    final usage = event.usage;
    if (usage == null) return;
    stats.tokens(usage.inputTokens + (usage.cacheReadTokens ?? 0) + (usage.cacheWriteTokens ?? 0), usage.outputTokens);
  }

  // Keep field presence: UsageChunk normalizes missing fields to zero for rendering.
  Map<String, Object?>? _attemptUsage(Object? stream) {
    if (stream is! List) return null;
    for (final record in stream.reversed) {
      if (record is! Map || record['type'] != 'chunk') continue;
      final frame = record['chunk'];
      if (frame is Map && frame['type'] == 'usage' && frame['usage'] is Map<String, Object?>) {
        return frame['usage'] as Map<String, Object?>;
      }
    }
    return null;
  }

  /// Retry the same text and attachment selections. Picking again is a new
  /// intent even if the name matches; encoding preserves text boundaries.
  static String _contentKey(String text, List<DraftAttachment> attachments) => jsonEncode([
    text,
    [for (final a in attachments) a.id],
  ]);

  /// Stage receipts or publish to the workspace when staging is unavailable.
  /// Images stay inline unless [images] is set.
  Future<({List<String> receipts, List<String> paths})> _stageFiles(
    _ChatOperation operation,
    List<DraftAttachment> attachments, {
    bool images = false,
  }) async {
    final receipts = <String>[];
    final paths = <String>[];
    final client = operation.client;
    final files = attachments.where((a) => a.isImage == images).toList(growable: false);
    for (final (index, attachment) in files.indexed) {
      _requireCurrent(operation);
      try {
        final receipt = await client.tryStagePromptFile(sessionId, attachment.bytes, name: attachment.name);
        if (receipt != null) {
          receipts.add(receipt.receiptId);
        } else {
          _requireCurrent(operation);
          final upload = operation.upload;
          final file = await client.uploadWorkspaceFile(
            sessionId,
            attachment.bytes,
            name: attachment.name,
            onProgress: upload == null || attachment.size == 0
                ? null
                : (bytes) {
                    if (!_currentOperation(operation)) return;
                    upload.value = (
                      name: attachment.name,
                      index: index + 1,
                      count: files.length,
                      percent: bytes * 100 ~/ attachment.size,
                    );
                  },
          );
          paths.add(file.path);
        }
      } catch (e) {
        throw _UploadFailed(e);
      } finally {
        operation.upload?.value = null;
      }
      _requireCurrent(operation);
    }
    return (receipts: receipts, paths: paths);
  }

  /// `session/prompt` with the images of [attachments] inline and [staged]
  /// for its uploaded files. A model that reads text only (V4 Pro) refuses
  /// images at admission, recording nothing: the same request goes again
  /// with them staged as files, so the message still lands and tools can
  /// open them, and the returned notice says so. Remote workspace uploads
  /// supply paths instead of receipt IDs.
  Future<String?> _deliver(
    _ChatOperation operation,
    String text,
    List<DraftAttachment> attachments,
    ({List<String> receipts, List<String> paths}) staged, {
    required String requestId,
    required PromptMode mode,
    bool Function()? deliveryAllowed,
  }) async {
    final client = operation.client;
    final images = [
      for (final a in attachments)
        if (a.isImage) PromptImage.fromBytes(a.bytes, mediaType: a.mediaType!, name: a.name),
    ];
    Future<void> prompt(List<PromptImage> images, ({List<String> receipts, List<String> paths}) files) {
      _requireCurrent(operation);
      if (deliveryAllowed != null && !deliveryAllowed()) {
        throw const DshClosedException('Prepared phone route source changed');
      }
      final paths = files.paths.map((path) => '- ${jsonEncode(path)}').join('\n');
      final content = paths.isEmpty
          ? text
          : [if (text.isNotEmpty) text, '${appL10n.stateWorkspaceFilesHint}\n$paths'].join('\n\n');
      return client.prompt(
        sessionId,
        content,
        images: images,
        fileReceiptIds: files.receipts,
        requestId: requestId,
        mode: mode,
        // No clientTimeZone: DSH needs an IANA name, which Dart can't provide; the
        // local process already runs with TZ set from the device (RuntimeController).
      );
    }

    try {
      await prompt(images, staged);
      return null;
    } on DshRemoteException catch (e) {
      if (images.isEmpty || !_imagesRefused(e) || !client.supportsFileUpload) {
        rethrow;
      }
      _requireCurrent(operation);
      final uploaded = await _stageFiles(operation, attachments, images: true);
      await prompt(const [], (
        receipts: [...staged.receipts, ...uploaded.receipts],
        paths: [...staged.paths, ...uploaded.paths],
      ));
      return appL10n.stateChatTextOnlyModel;
    }
  }

  static bool _imagesRefused(Object e) =>
      e is DshRemoteException && e.details['reason'] == 'MODEL_DOES_NOT_SUPPORT_IMAGES';

  /// The banner for a send that did not go through.
  static ChatError _sendFailure(Object e) => switch (e) {
    _UploadFailed(:final cause) => chatError(cause, action: appL10n.stateAttachmentUploadFailed),
    DshTransportException(timeoutStage: DshHttpTimeoutStage.headers || DshHttpTimeoutStage.body) => (
      text: appL10n.stateChatSendUnconfirmed,
      detail: e.toString(),
    ),
    // Older Remote Hosts may not support workspace uploads either.
    _ when _imagesRefused(e) => (text: appL10n.stateChatImageModelRequired, detail: null),
    _ => chatError(e, action: appL10n.stateSendFailed),
  };

  /// A current send without observed acceptance reaches this diagnostic.
  /// Keep content and arbitrary remote error text out of the process log.
  void _recordSendFailure(_ChatOperation operation, Object error, {required bool unknown}) {
    final cause = error is _UploadFailed ? error.cause : error;
    final stage = error is _UploadFailed ? 'attachment_upload' : 'prompt';
    final connection = ref.read(activeConnectionProvider).value;
    final host = connection != null && identical(connection.client, operation.client)
        ? connection.kind.name
        : 'unknown';
    appErrorLog.record(
      AppErrorSource.session,
      'chat_send_failure stage=$stage host=$host category=${chatFailureCategory(cause)} '
      'outcome_unknown=$unknown${chatFailureCode(cause)}',
      StackTrace.empty,
    );
  }

  /// A prompt response can overflow after dispatch. An upload overflow,
  /// however, cannot mean that the prompt was submitted.
  static bool _outcomeUnknown(Object error, List<DraftAttachment> attachments) {
    if (error is DshRemoteException && error.code == 'RESPONSE_TOO_LARGE') return attachments.isNotEmpty;
    final cause = error is _UploadFailed ? error.cause : error;
    return cause is DshCarrierLostException ||
        cause is DshTransportException && cause.timeoutStage != DshHttpTimeoutStage.opening;
  }

  void dismissNotice() => state = state.copyWith(clearNotice: true);

  /// 「正在停止」 until the turn ends; a turn still going after 10 s gets its
  /// stop key back.
  void _beginStopping(_ChatOperation operation) {
    operation.stopAttempt = ++_stopAttempt;
    _stoppingOperation = operation;
    state = state.copyWith(stopping: true);
    _stopTimeout?.cancel();
    _stopTimeout = Timer(const Duration(seconds: 10), () {
      // The timeout only releases this attempt's button. It does not make a
      // late reply current again after the user has started another stop.
      if (operation.ref.mounted && identical(_client, operation.client) && operation.stopAttempt == _stopAttempt) {
        _stoppingOperation = null;
        state = state.copyWith(stopping: false);
      }
    });
  }

  /// 「正在停止」 is over: the turn ended, or the stop failed ([error]).
  void _endStopping([String? error]) {
    _stopTimeout?.cancel();
    _stoppingOperation = null;
    state = state.copyWith(stopping: false, error: error);
  }

  /// `session/cancel` behind 「正在停止」; false, with the stop key back and
  /// [failure] in the banner, when it did not go through.
  Future<bool> _stop(_ChatOperation operation, {String? failure}) async {
    if (!_currentOperation(operation)) return false;
    _beginStopping(operation);
    try {
      await operation.client.cancel(sessionId);
      return _currentOperation(operation);
    } catch (_) {
      if (_currentOperation(operation)) _endStopping(failure);
      return false;
    }
  }

  /// A different turn may have started before cancel reached the Host. Wait
  /// for idle, not just the first turn/end or the stop button being released.
  Future<bool> _waitForIdleAfterStop(_ChatOperation operation) async {
    if (!_currentOperation(operation)) return false;
    if (!_transcript.running) return true;
    final idle = Completer<bool>();
    void done(bool result) {
      if (!idle.isCompleted) idle.complete(result);
    }

    final unlisten = listenSelf((_, next) {
      if (!_currentOperation(operation)) {
        done(false);
      } else if (!next.running) {
        done(true);
      }
    });
    final undispose = operation.ref.onDispose(() => done(false));
    try {
      return await idle.future.timeout(const Duration(seconds: 10), onTimeout: () => false);
    } finally {
      unlisten();
      undispose();
    }
  }

  /// Stop just this sent prompt. Its HTTP/RPC can be in flight before its
  /// echo or inbox slot arrives. Keep this follow alive until we can identify
  /// its own slot or running turn, even if the original room has closed.
  void Function() stopPrompt(String requestId) {
    final owner = ref;
    final client = _client;
    if (client == null) return () {};
    final lease = owner.keepAlive();
    late final Timer deadline;
    var closed = false;
    var scheduled = false;
    String? lastSlot;
    late final void Function() unlisten;
    late final void Function() undispose;
    void close({bool disposing = false}) {
      if (closed) return;
      closed = true;
      deadline.cancel();
      unlisten();
      // Removing this callback while Riverpod is iterating the disposal
      // listeners would skip other pending stops and leave their timers alive.
      if (!disposing) undispose();
      lease.close();
    }

    void check() {
      scheduled = false;
      if (closed) return;
      if (!owner.mounted || !identical(client, _client)) {
        close();
        return;
      }
      if (!state.controlReady) return;
      final echo = events
          .whereType<UserMessageEvent>()
          .where((e) => e.isHumanPrompt && !e.message.source.raw.containsKey('principal') && e.requestId == requestId)
          .firstOrNull;
      if (echo != null) {
        final turn = state.turns.reversed
            .where((t) => t.startSeq <= echo.seq && (t.endSeq == null || echo.seq <= t.endSeq!))
            .firstOrNull;
        if (turn == null) return;
        if (turn.running && state.runningTurn?.turn == turn.turn && !state.stopping) {
          unawaited(_stop(_ChatOperation(owner, client, _syncScope), failure: appL10n.stateChatStopFailed));
        }
        close();
        return;
      }
      final pending = state.pending.where((p) => p.requestId == requestId).firstOrNull;
      if (pending?.failed == true) {
        close();
        return;
      }
      if (pending != null && pending.inboxId != null && pending.inboxId != lastSlot) {
        lastSlot = pending.inboxId;
        unawaited(
          withdrawQueued(pending).then((ok) {
            if (ok) close(); // A concurrent claim will instead arrive as an echo.
          }),
        );
      }
    }

    unlisten = listenSelf((_, _) {
      if (!scheduled && !closed) {
        scheduled = true;
        scheduleMicrotask(check);
      }
    });
    undispose = owner.onDispose(() => close(disposing: true));
    // Same grace period as a closed chat screen. A lost, superseded HTTP
    // delivery may never acquire a durable identity on this host.
    deadline = Timer(const Duration(seconds: 60), close);
    check();
    return close;
  }

  /// A false send with this identity may still receive a durable echo.
  bool awaitingPromptOutcome(String requestId) => _unsettled?.requestId == requestId;

  /// An opening timeout cannot resolve an earlier send of this same prompt.
  bool promptOutcomeUnknown(String requestId) =>
      awaitingPromptOutcome(requestId) && _unsettled!.cause == _PromptHold.unknown;

  bool promptOpeningTimedOut(String requestId) =>
      awaitingPromptOutcome(requestId) && _unsettled!.cause == _PromptHold.openingTimeout;

  /// The stop key. What waits in the inbox then goes right away, as if the
  /// turn had ended: DSH keeps the inbox across a stop but starts no turn
  /// for it, so the last waiting prompt is taken out and put back, which
  /// wakes it with the order unchanged. Resolves to what could not be put
  /// back (the screen returns it to the composer).
  Future<List<PendingPrompt>> cancel() async {
    final client = _client;
    if (client == null || !_canControl || !state.running || state.stopping) return const [];
    // A sent prompt can receive its inbox slot while cancel is in flight. A new
    // prompt queued after the tap must not be restarted by this acknowledgement.
    final atStop = {for (final p in state.pending) p.requestId};
    final operation = _ChatOperation(ref, client, _syncScope);
    if (!await _stop(operation, failure: appL10n.stateChatStopFailed) || !_currentOperation(operation)) {
      return const [];
    }
    // A cancel acknowledgement can arrive before the Host has stopped.
    // A prompt put back during that window would not wake the next turn.
    final last = _waiting().lastOrNull;
    if (last == null || !last.resendable || !atStop.contains(last.requestId)) return const [];
    if (!await _waitForIdleAfterStop(operation)) return const [];
    if (!_currentOperation(operation) || _transcript.running || _waiting().lastOrNull?.inboxId != last.inboxId) {
      return const [];
    }
    if (!await _takeOut(operation, last)) return const [];
    if (!_currentOperation(operation)) return _retireTaken([last]);
    return _putBack(operation, [last]);
  }

  /// 「立即发送」: stops the running turn so [prompt] goes right away, in its
  /// place among what else waits (「发送」 does the same for a prompt left
  /// waiting with no turn running). It is taken out of the inbox first: gone
  /// already means the agent has read it, and nothing is stopped. After the
  /// old turn ends it goes back, which starts the next turn. If the stop
  /// fails, the removed prompt stays visible for retry. Prompts queued
  /// behind it go back after it, or they would overtake it. Resolves to what
  /// could not be put back (the screen returns it to the composer).
  Future<List<PendingPrompt>> sendNow(PendingPrompt prompt) async {
    final client = _client;
    if (client == null || !_canControl || prompt.isAutomatic || prompt.inboxId == null || !prompt.resendable) {
      return const [];
    }
    final operation = _ChatOperation(ref, client, _syncScope);
    final hostScope = _approvalScope;
    final behind = [
      for (final p in _waiting().skipWhile((p) => p.requestId != prompt.requestId).skip(1))
        if (p.slot == InboxSlot.nextTurn && p.resendable) p,
    ];
    if (!await _takeOut(operation, prompt)) return const [];
    if (!_currentOperation(operation)) return _retireTaken([prompt]);
    if (_transcript.running) {
      final accepted = await _stop(operation);
      final idle = accepted && await _waitForIdleAfterStop(operation);
      if (!idle || !_currentOperation(operation)) {
        // Keep the removed prompt on the same Host even if its follow changed.
        // A replacement Host must never get the old Host's text or attachments.
        if (ref.mounted && identical(hostScope, _approvalScope)) {
          _finishMoving(operation, prompt.requestId);
          final existing = _pending.where((p) => p.requestId == prompt.requestId).firstOrNull;
          if (existing != null) {
            _pending = List.unmodifiable([
              for (final p in _pending) identical(p, existing) ? p.failedAt(_transcript.cursor) : p,
            ]);
          } else if (!_inboxIds().contains(prompt.requestId) &&
              !_transcript.items.whereType<UserChatItem>().any((item) => item.requestId == prompt.requestId)) {
            // A fresh follow can have already removed the local optimistic copy.
            _pending = List.unmodifiable([..._pending, prompt.failedAt(_transcript.cursor)]);
          }
          state = state.copyWith(pending: _placePending(), error: appL10n.stateChatStopFailed);
        }
        return const [];
      }
    }
    final moved = [prompt];
    for (final p in behind) {
      if (!_currentOperation(operation)) return _retireTaken(moved);
      if (await _takeOut(operation, p)) moved.add(p);
    }
    if (!_currentOperation(operation)) return _retireTaken(moved);
    return _putBack(operation, moved);
  }

  /// Takes [prompt] out of the inbox to send it again ([_putBack]); its
  /// bubble stays, as one of ours if it was sent elsewhere. False when it
  /// was gone already (read by the agent, or withdrawn elsewhere) or the
  /// call failed.
  Future<bool> _takeOut(_ChatOperation operation, PendingPrompt prompt) async {
    if (prompt.isAutomatic || !_currentOperation(operation)) return false;
    if (!_pending.any((p) => p.requestId == prompt.requestId)) {
      _pending = List.unmodifiable([
        ..._pending,
        PendingPrompt(
          requestId: prompt.requestId,
          text: prompt.text,
          time: prompt.time,
          mode: prompt.mode,
          sourceKind: prompt.sourceKind,
          sourceForm: prompt.sourceForm,
        ),
      ]);
      // The selected queue card can outlive its echo arriving from the Host.
      _dropEchoed(_transcript.events);
    }
    _moving[prompt.requestId] = operation;
    state = state.copyWith(pending: _placePending());
    try {
      await operation.client.updateQueue(sessionId, prompt.inboxId!, remove: true);
      return _currentOperation(operation);
    } catch (e) {
      if (!_currentOperation(operation)) return false;
      _finishMoving(operation, prompt.requestId);
      if (e is! DshRemoteException || e.code != 'session/queue-item-not-found') {
        _showError(chatError(e, action: appL10n.stateSendFailed));
      }
      _publish();
      return false;
    }
  }

  /// Sends [prompts] again, in order, after [_takeOut]: each under a new
  /// request id (the Host keeps every id it took, even once the input left
  /// its queue, and would only acknowledge the old one again), its bubble
  /// following it; files staged anew (taking a prompt out retired their
  /// receipts), an interjection as one again. The first to arrive after a
  /// stop starts the next turn. The composer can restore one failed prompt;
  /// later prompts must not overtake it or disappear with it.
  Future<List<PendingPrompt>> _putBack(_ChatOperation operation, List<PendingPrompt> prompts) async {
    final lost = <PendingPrompt>[];
    Object? failure;
    for (final taken in prompts) {
      if (!_currentOperation(operation)) return _retireTaken([...lost, taken]);
      if (failure != null) {
        _finishMoving(operation, taken.requestId);
        _pending = List.unmodifiable([
          for (final p in _pending) p.requestId == taken.requestId ? p.failedAt(_transcript.cursor) : p,
        ]);
        continue;
      }
      // A retry after an unclear answer keeps this id ([_unsettled]).
      final prompt = _reissue(taken);
      try {
        await _deliver(
          operation,
          prompt.text,
          prompt.attachments,
          await _stageFiles(operation, prompt.attachments),
          requestId: prompt.requestId,
          mode: prompt.slot == InboxSlot.nextStep ? PromptMode.steer : PromptMode.queue,
        );
        if (!_currentOperation(operation)) return const [];
        // Back in the inbox: taking it out does not withdraw it.
        _withdrawn.remove(prompt.requestId);
        _checkEcho(operation, prompt.requestId);
      } catch (e) {
        if (!_currentOperation(operation)) return const [];
        // Its echo already came: it got there.
        if (!_pending.any((p) => p.requestId == prompt.requestId)) continue;
        lost.add(prompt);
        failure = e;
        if (_outcomeUnknown(e, prompt.attachments)) {
          _unsettled = (
            content: _contentKey(prompt.text, prompt.attachments),
            requestId: prompt.requestId,
            cause: _PromptHold.unknown,
          );
        }
      } finally {
        if (_currentOperation(operation)) _finishMoving(operation, prompt.requestId);
      }
    }
    // Never return a retired Host's content into the replacement composer.
    if (!_currentOperation(operation)) return const [];
    if (failure != null) {
      final gone = {for (final p in lost) p.requestId};
      _pending = List.unmodifiable(_pending.where((p) => !gone.contains(p.requestId)));
      _showError(_sendFailure(failure));
    }
    _publish();
    return lost;
  }

  /// [prompt]'s bubble and move under a new request id, for [_putBack].
  PendingPrompt _reissue(PendingPrompt prompt) {
    final id = _requestId();
    _pending = List.unmodifiable([for (final p in _pending) p.requestId == prompt.requestId ? p.withRequestId(id) : p]);
    if (_moving.remove(prompt.requestId) case final operation?) _moving[id] = operation;
    return prompt.withRequestId(id);
  }

  /// Moves a queued prompt into the running turn (`session/updateQueue` steer).
  Future<bool> steerQueued(PendingPrompt prompt) async {
    final id = prompt.inboxId;
    final client = _client;
    if (prompt.isAutomatic || id == null || client == null || !_canControl) return false;
    final operation = _ChatOperation(ref, client, _syncScope);
    try {
      await client.updateQueue(sessionId, id, steer: true);
      return _currentOperation(operation);
    } on DshRemoteException catch (e) {
      if (!_currentOperation(operation)) return false;
      _showError(
        e.code == 'session/steer-unavailable'
            ? (text: appL10n.stateChatTurnEnded, detail: null)
            : chatError(e, action: appL10n.stateChatSteerFailed),
      );
      return false;
    } catch (e) {
      if (!_currentOperation(operation)) return false;
      _showError(chatError(e, action: appL10n.stateChatSteerFailed));
      return false;
    }
  }

  /// Takes a prompt back out of the inbox before the agent reads it; the
  /// caller puts its text and attachments back into the composer.
  Future<bool> withdrawQueued(PendingPrompt prompt) async {
    final id = prompt.inboxId;
    final client = _client;
    if (prompt.isAutomatic || id == null || client == null || !_canControl) return false;
    final operation = _ChatOperation(ref, client, _syncScope);
    try {
      await client.updateQueue(sessionId, id, remove: true);
    } on DshRemoteException catch (e) {
      if (!_currentOperation(operation)) return false;
      _showError(
        e.code == 'session/queue-item-not-found'
            ? (text: appL10n.stateChatUndoTooLate, detail: null)
            : chatError(e, action: appL10n.stateChatUndoFailed),
      );
      return false;
    } catch (e) {
      if (!_currentOperation(operation)) return false;
      _showError(chatError(e, action: appL10n.stateChatUndoFailed));
      return false;
    }
    if (!_currentOperation(operation)) return false;
    _pending = List.unmodifiable(_pending.where((p) => p.requestId != prompt.requestId));
    _publish();
    return true;
  }

  Future<void> respond(ApprovalRequest request, ApprovalDecision decision) async {
    if (!_currentApproval(request)) return;
    final scope = _approvalScope;
    try {
      await _client?.respondApproval(request, decision);
    } catch (e) {
      if (!ref.mounted || !identical(scope, _approvalScope)) return;
      _showError(chatError(e, action: appL10n.stateChatApprovalFailed));
    }
  }

  // Legacy requests have no wait.callId. Only associate them with a unique
  // dispatched ask whose ordered question IDs and wording match exactly.
  ToolCallEvent? _questionCall(UserQuestionRequest request) {
    final call = _transcript.items
        .whereType<ToolChatItem>()
        .where(
          (item) =>
              item.name == 'ask_user_question' &&
              item.status == ToolStatus.running &&
              item.callSeq != null &&
              (request.waitCallId == null || item.callId == request.waitCallId),
        )
        .singleOrNull;
    if (call == null) return null;
    final event = _transcript.eventsFrom(call.callSeq!).firstOrNull;
    if (event is! ToolCallEvent || event.seq != call.callSeq) return null;
    return request.waitCallId != null || _sameQuestions(event, request) ? event : null;
  }

  bool _sameQuestions(ToolCallEvent event, UserQuestionRequest request) {
    final raw = event.decodedArguments?['questions'];
    if (raw is! List || raw.length != request.questions.length) return false;
    for (final (i, q) in request.questions.indexed) {
      final actual = raw[i];
      if (actual is! Map || actual['id'] != q.id || actual['question'] != q.question) return false;
      final options = UserQuestion.fromJson(actual).options;
      if (options.length != q.options.length) return false;
      for (final (index, option) in options.indexed) {
        if (option.label != q.options[index].label) return false;
      }
    }
    return true;
  }

  // The request stream can overtake session/follow. Only wait for an
  // undispatched call identified by the Host within the submitting turn.
  int? _earlyQuestionTurn(UserQuestionRequest request) {
    final id = request.waitCallId;
    if (id == null) return null;
    final turn = _transcript.turns.lastOrNull;
    if (turn == null || !turn.running) return null;
    if (events.whereType<ToolCallEvent>().any((e) => e.turn == turn.turn && e.callId == id)) return null;
    return turn.turn;
  }

  void _rememberAnswer(UserQuestionRequest request, ToolCallEvent call, List<QuestionAnswer> answers) {
    final labels = {for (final q in request.questions) q.id: q.question};
    final text = [
      for (final answer in answers) ...[if (answers.length > 1) ?labels[answer.id], ...answer.selected, ?answer.custom],
    ].join('\n');
    _submittedAnswers[call.seq] = (
      draft: PendingPrompt(requestId: 'question:${request.eventId}:${call.seq}', text: text, time: DateTime.now()),
      reply: (call: call, request: request, answers: answers),
    );
  }

  bool _sameQuestionCall(ToolCallEvent call) {
    final original = _transcript.eventsFrom(call.seq).firstOrNull;
    return original is ToolCallEvent &&
        original.seq == call.seq &&
        original.turn == call.turn &&
        original.callId == call.callId &&
        original.name == call.name &&
        original.arguments == call.arguments;
  }

  // A continued reply settles the question only on admission to the log.
  // A reply on another device can carry a different choice or custom text.
  bool _continuedAnswerSaved(_QuestionReply answer, {bool legacy = false}) {
    final call = answer.call;
    if (!_sameQuestionCall(call)) return false;
    for (final event in _transcript.eventsFrom(call.seq + 1)) {
      if (event is ToolCallEvent && event.callId == call.callId) break;
      if (event is! UserMessageEvent) continue;
      final message = event.message;
      final source = message.source;
      if (source.kind != 'user-question-reply' || source.raw['callId'] != call.callId) continue;
      if (source.raw['outcome'] != 'answered') return false;
      // Older snapshots can omit content. Preserve the old pre-publication
      // rule for a timeout, but never erase an existing copy on metadata alone.
      if (!message.raw.containsKey('content')) return legacy;
      try {
        final receipt = jsonDecode(message.text);
        return receipt is Map &&
            receipt['kind'] == 'answer_to_pending_question' &&
            receipt['tool'] == call.name &&
            receipt['callId'] == call.callId &&
            jsonEquals(receipt['questions'], answer.request.raw['questions'] ?? call.decodedArguments?['questions']) &&
            jsonEquals(receipt['answers'], [for (final item in answer.answers) item.toJson()]);
      } on FormatException {
        return false;
      }
    }
    return false;
  }

  // The Host acknowledges stale submissions too. Its original tool result
  // identifies which reply won, or whether the foreground wait timed out.
  _QuestionReceipt? _questionReceipt(_QuestionReply reply, ToolChatItem? tool) {
    final call = reply.call;
    if (tool == null ||
        tool.status != ToolStatus.succeeded ||
        tool.callId != call.callId ||
        !_sameQuestionCall(call) ||
        !_sameQuestions(call, reply.request)) {
      return null;
    }
    for (final event in _transcript.eventsFrom(call.seq + 1)) {
      if (event is ToolCallEvent && event.callId == call.callId) break;
      if (event is! ToolResultEvent || event.isSurfaceReplacement || event.callSeq != call.seq) continue;
      if (event.turn != call.turn || event.callId != call.callId || event.isError) return null;
      try {
        final value = jsonDecode(event.message.text);
        if (value is! Map) return null;
        if (value['pending'] == true) {
          return reply.request.timed && value['callId'] == call.callId && !value.containsKey('answers')
              ? _QuestionReceipt.expired
              : null;
        }
        final saved = value['answers'];
        if (saved is! List || saved.length != reply.answers.length) return null;
        final local = {for (final answer in reply.answers) answer.id: answer};
        var different = false;
        for (final item in saved) {
          if (item is! Map) return null;
          final answer = local.remove(item['id']);
          final selected = item['selected'];
          final custom = item['custom'];
          if (answer == null ||
              selected is! List ||
              selected.any((s) => s is! String) ||
              (custom != null && custom is! String)) {
            return null;
          }
          if (answer.custom != custom ||
              selected.length != answer.selected.length ||
              !selected.toSet().containsAll(answer.selected)) {
            different = true;
          }
        }
        return different ? _QuestionReceipt.different : _QuestionReceipt.saved;
      } on FormatException {
        return null;
      }
    }
    return null;
  }

  Future<bool> answer(UserQuestionRequest request, List<QuestionAnswer> answers) => _submitQuestion(request, answers);

  /// Keep the card until the Host/client cancellation event removes it.
  Future<bool> rejectQuestion(UserQuestionRequest request) => _submitQuestion(request, null);

  // The card, composer and voice call can all target the same waterfall.
  // Only one reply can win. Leave any competing text in its own draft.
  Future<bool> _submitQuestion(UserQuestionRequest request, List<QuestionAnswer>? answers) async {
    final client = _client;
    final answering = _answering;
    if (client == null || !answering.add(request.eventId)) return false;
    final live = _transcript.pendingQuestions[request.eventId];
    // Only an identity actually retained by the visible form may answer its
    // replacement. A consent card is always freshly bound to this client.
    if (live != null && identical(_questionForCard(live), request)) request = live;
    final scope = _approvalScope;
    try {
      if (answers == null) {
        await client.rejectQuestion(
          request,
          code: 'ASK_CANCELLED',
          message: 'The user declined to answer this question.',
        );
        return true;
      }
      final call = _questionCall(request);
      final turn = call == null ? _earlyQuestionTurn(request) : null;
      void trackAnswer() {
        if ((call == null && turn == null) || !ref.mounted || !identical(scope, _approvalScope)) return;
        if (call != null) {
          _rememberAnswer(request, call, answers);
        } else {
          _earlyAnswers.add((request: request, turn: turn!, answers: answers));
        }
        _schedule(); // The tool result may already have arrived before the RPC reply.
      }

      try {
        await client.answerQuestion(request, answers);
      } catch (error) {
        // A lost response and a lost tool result are independent. The durable
        // log still decides whether there is anything to offer for recovery.
        if (_outcomeUnknown(error, const [])) trackAnswer();
        rethrow;
      }
      trackAnswer();
      return true;
    } catch (e) {
      if (ref.mounted && identical(scope, _approvalScope)) {
        _showError(chatError(e, action: appL10n.stateChatAnswerFailed));
      }
      return false;
    } finally {
      answering.remove(request.eventId);
    }
  }

  /// Switches the model for this session (takes effect on the next request).
  Future<bool> setModel(ModelSelection selection) async {
    final owner = ref;
    if (!owner.mounted) return false;
    final client = _client;
    if (client == null) return false;
    final generation = client.mux.generation;
    final attempt = Object();
    _modelChange = attempt;
    final refused = state.rejectedModelRequestId;
    // Model selection is valid before the first follow snapshot. Its owner
    // is the build/client/mux and latest choice, not the send/stop sync gate.
    bool current() =>
        owner.mounted &&
        identical(ref, owner) &&
        identical(_client, client) &&
        identical(client.mux.generation, generation) &&
        identical(_modelChange, attempt);
    _model = selection;
    state = state.copyWith(model: selection);
    try {
      if (!current()) return false;
      final result = await client.setModelResult(
        sessionId,
        provider: selection.provider,
        model: selection.model,
        reasoningEffort: selection.reasoningEffort,
      );
      if (!current()) return false;
      _model = _hostModel = result.selected;
      switch (result.defaultSave?.status) {
        case ModelDefaultSaveStatus.failed:
          _defaultModelSaveFailed = true;
        case ModelDefaultSaveStatus.saved || ModelDefaultSaveStatus.skipped:
          _defaultModelSaveFailed = false;
        case ModelDefaultSaveStatus.unknown || null:
          break;
      }
      state = state.copyWith(
        model: result.selected,
        defaultModelSaveFailed: _defaultModelSaveFailed,
        clearError: refused != null && state.rejectedModelRequestId == refused,
      );
      // Old hosts do not acknowledge persistence; a fresh catalog is still
      // useful, but is never presented as proof that the default was saved.
      ref.invalidate(modelCatalogProvider);
      return current();
    } catch (e) {
      if (!current()) return false;
      _model = _hostModel;
      final failure = chatError(e, action: appL10n.stateChatModelSwitchFailed);
      state = state.copyWith(
        model: _model,
        clearModel: _model == null,
        error: failure.text,
        errorDetail: failure.detail,
      );
      return false;
    } finally {
      if (identical(_modelChange, attempt)) _modelChange = null;
    }
  }

  Future<void> loadOlder() async {
    final client = _client;
    final oldest = _transcript.oldestSeq;
    if (client == null || oldest == null || !_transcript.hasMoreHistory || state.loadingOlder) {
      return;
    }
    final owner = ref;
    final generation = client.mux.generation;
    final request = _historyRead = Object();
    bool current() =>
        owner.mounted &&
        identical(_historyRead, request) &&
        identical(_client, client) &&
        identical(client.mux.generation, generation);
    state = state.copyWith(loadingOlder: true);
    try {
      // Same window as the official web client: back to a turn start (at
      // least 50 messages, two turns), so the oldest loaded turn keeps its
      // `turn/start` (footnote, fold); 500 caps one giant turn.
      final page = await HistoryWindow(turnWindow: const TurnWindow(50, 2))
          .read(client, sessionId, throughSeq: _transcript.newestSeq ?? oldest, beforeSeq: oldest, current: current);
      if (!current()) return;
      _transcript.prependHistory(page);
      _dropEchoed(page.events);
      // A done event may have arrived before its run was loaded. Fold the
      // merged log in seq order so paging cannot resurrect a finished command.
      _transcript.events.forEach(_applyCommandEvent);
      _historyRead = null;
      state = state.copyWith(loadingOlder: false);
      _publish();
    } catch (e) {
      if (!current()) return;
      _historyRead = null;
      final failure = chatError(e, action: appL10n.stateChatHistoryFailed);
      state = state.copyWith(loadingOlder: false, error: failure.text, errorDetail: failure.detail);
    }
  }

  void dismissError() => state = state.copyWith(clearError: true);

  void dismissDefaultModelSaveWarning() {
    _defaultModelSaveFailed = false;
    state = state.copyWith(defaultModelSaveFailed: false);
  }

  // ---------------------------------------------------------------------------
  // Message actions. DSH 0.2.1 cannot edit, regenerate or rewind a session in
  // place (the log is append-only); branching is `session/fork` at an exact
  // event prefix, and the fork opens as a new conversation.

  /// Shows [message] in the error banner (failures of message actions that
  /// live outside this controller, e.g. feedback).
  void reportError(String message) => state = state.copyWith(error: message);

  /// The banner for a failed action, with its raw error folded under it.
  void _showError(ChatError failure) => state = state.copyWith(error: failure.text, errorDetail: failure.detail);

  /// Per-message lookups over the loaded log, valid until it changes.
  (int?, int?)? _lookupKey;
  final Map<int, int?> _branchPoints = {};
  final Map<int, String?> _replyIds = {};
  final Map<int, String?> _userIds = {};

  void _checkLookups() {
    final key = (_transcript.oldestSeq, _transcript.newestSeq);
    if (key == _lookupKey) return;
    _lookupKey = key;
    _branchPoints.clear();
    _replyIds.clear();
    _userIds.clear();
  }

  /// Where "从这里分叉" cuts for [item]: the `turn/end` of the turn it
  /// closes; null when it is not the last thing of a finished turn (the
  /// official web client's rule).
  int? branchPointAfter(AssistantChatItem item) {
    final seq = item.seq;
    if (seq == null || item.streaming) return null;
    _checkLookups();
    return _branchPoints.putIfAbsent(seq, () => forkPointAfterReply(_transcript.eventsFrom(seq), seq));
  }

  /// DSH `message.id` of the durable reply [item] (the feedback target).
  String? replyMessageId(AssistantChatItem item) {
    final seq = item.seq;
    if (seq == null || item.streaming) return null;
    _checkLookups();
    return _replyIds.putIfAbsent(seq, () {
      for (final event in _transcript.eventsFrom(seq)) {
        if (event.seq == seq) {
          final id = event is AssistantMessageEvent ? event.message.id : '';
          return id.isEmpty ? null : id;
        }
        if (event.seq > seq) break;
      }
      return null;
    });
  }

  /// DSH `message.id` of the durable user prompt [item].
  String? userMessageId(UserChatItem item) {
    final seq = item.seq;
    _checkLookups();
    return _userIds.putIfAbsent(seq, () {
      for (final event in _transcript.eventsFrom(seq)) {
        if (event.seq == seq) {
          final id = event is UserMessageEvent ? event.message.id : '';
          return id.isEmpty ? null : id;
        }
        if (event.seq > seq) break;
      }
      return null;
    });
  }

  /// An exact stored prefix can end in an open turn: DSH closes only the
  /// fork's copy. Streaming deltas are not log events and stay on the source.
  bool get canBranchCurrent =>
      _canControl &&
      !state.loading &&
      state.items.isNotEmpty &&
      header?.origin != 'subagent' &&
      header?.origin != 'side' &&
      _transcript.newestSeq != null;

  Future<ForkOutcome?> branchCurrent() async {
    if (!canBranchCurrent) return null;
    return _forkAt(_transcript.newestSeq!);
  }

  /// "从这里分叉": a new conversation with everything through [item]'s turn.
  /// Null on failure (the reason is in [ChatState.error]).
  Future<ForkOutcome?> branchAfter(AssistantChatItem item) async {
    final cut = branchPointAfter(item);
    if (cut == null) {
      state = state.copyWith(error: appL10n.stateChatBranchLastReply);
      return null;
    }
    return _forkAt(cut);
  }

  /// "编辑后重发": a new conversation with everything before [item], so the
  /// prompt can be rewritten and sent again there (「重新回答」 sends it
  /// again as it was). Null on failure; [action] names what failed in the
  /// error banner.
  Future<ForkOutcome?> forkBeforePrompt(UserChatItem item, {String? action, bool bumpTitle = false}) async {
    final client = _client;
    if (client == null) return null;
    final operation = _ChatOperation(ref, client, _syncScope);
    if (!_currentOperation(operation)) return null;
    var cut = forkPointBeforePrompt(_transcript.events, item.seq);
    if (cut == null && item.seq > 0) {
      // The prompt opens the loaded window: read what came right before it.
      try {
        cut = await client.readForkPointBeforePrompt(sessionId, item.seq, current: () => _currentOperation(operation));
        if (!_currentOperation(operation)) return null;
      } catch (e) {
        if (!_currentOperation(operation)) return null;
        _showError(chatError(e, action: appL10n.stateChatEarlierHistoryFailed));
        return null;
      }
    }
    if (cut == null) {
      state = state.copyWith(error: appL10n.stateChatNoEarlierHistory);
      return null;
    }
    return _forkAt(cut, action: action, operation: operation, bumpTitle: bumpTitle);
  }

  // The reply menu and the composer can request the same branch. A later
  // intentional fork is independent, as are versions made by editing a prompt.
  final _branching = <(Object, MuxGeneration?, int)>{};

  Future<ForkOutcome?> _forkAt(int cut, {String? action, _ChatOperation? operation, bool bumpTitle = true}) async {
    final client = operation?.client ?? _client;
    if (client == null) return null;
    final owner = operation ?? _ChatOperation(ref, client, _syncScope);
    if (!_currentOperation(owner)) return null;
    final branch = (owner.syncScope, owner.generation, cut);
    if (bumpTitle && !_branching.add(branch)) return null;
    try {
      final titles = bumpTitle && ref.exists(sessionsProvider)
          ? ref.read(sessionsProvider.notifier).allSessions.map((row) => row.title).whereType<String>()
          : const <String>[];
      final outcome = await client.forkAt(
        sessionId,
        cut,
        sourceTitle: state.title,
        bumpTitle: bumpTitle,
        existingTitles: titles,
      );
      return _currentOperation(owner) ? outcome : null;
    } catch (e) {
      if (!_currentOperation(owner)) return null;
      _showError(chatError(e, action: action ?? appL10n.stateChatBranchFailed));
    } finally {
      if (bumpTitle) _branching.remove(branch);
    }
    return null;
  }
}

/// Slash commands of one session by id: folds the log-only `command/run` /
/// `command/done` pairs and holds local failures without a durable id. The
/// sorted [view] is rebuilt only after a change (the chat list compares its
/// inputs by identity).
class CommandLog {
  final _byId = <String, CommandNotice>{};
  List<CommandNotice>? _view;

  CommandNotice? operator [](String id) => _byId[id];

  void operator []=(String id, CommandNotice notice) {
    _byId[id] = notice;
    _view = null;
  }

  void remove(String id) {
    if (_byId.remove(id) != null) _view = null;
  }

  void removeWhere(bool Function(String id, CommandNotice notice) test) {
    final before = _byId.length;
    _byId.removeWhere(test);
    if (_byId.length != before) _view = null;
  }

  /// Folds one durable event; other event types are ignored.
  void apply(SessionLogEvent event) {
    if (event.type == 'compaction/summary') {
      final command = _byId[event.data['sourceCommandId']];
      final blocks = event.data['summary'];
      if (command == null || command.name != 'compact' || blocks is! List) return;
      final summary = [
        for (final block in blocks)
          if (block case {'type': 'text', 'text': final String text}) text,
      ].join('\n').trim();
      if (summary.isNotEmpty) this[command.id] = command.copyWith(compactSummary: summary);
      return;
    }
    final id = event.data['commandId'];
    if (id is! String) return;
    switch (event.type) {
      case 'command/run':
        final name = event.data['name'];
        final args = event.data['args'];
        final existing = _byId[id];
        this[id] = existing == null
            ? CommandNotice(
                id: id,
                name: name is String ? name : '',
                args: args is String ? args : null,
                seq: event.seq,
              )
            : existing.copyWith(name: name is String ? name : null, args: args is String ? args : null, seq: event.seq);
      case 'command/done':
        final existing = _byId[id];
        if (existing == null) return; // its run is outside the loaded window
        final text = event.data['text'];
        this[id] = existing.copyWith(
          done: true,
          success: event.data['kind'] == 'success',
          text: text is String ? text : null,
        );
    }
  }

  // A Remote operation id is not a command id. Keep a separate result on
  // older Hosts and during cancellation, even when the text is identical.
  bool _alreadyReported(CommandNotice notice) {
    if (notice case CompactNotice(done: true, commandId: final id?)) {
      final row = _byId[id];
      return row != null && row.seq != null && row.name == 'compact' && row.done && row.success == notice.success;
    }
    return false;
  }

  /// Durable commands in seq order, then local ones in insertion order.
  List<CommandNotice> get view {
    if (_view case final view?) return view;
    if (_byId.isEmpty) return _view = const [];
    final durable = [
      for (final c in _byId.values)
        if (c.seq != null) c,
    ]..sort((a, b) => a.seq!.compareTo(b.seq!));
    return _view = List.unmodifiable([
      ...durable,
      for (final c in _byId.values)
        if (c.seq == null && !_alreadyReported(c)) c,
    ]);
  }
}

/// Ownership of one asynchronous send/stop/fork transaction. A superseded stop
/// cannot remove or replay an inbox belonging to its successor.
class _ChatOperation {
  _ChatOperation(this.ref, this.client, this.syncScope) : generation = client.mux.generation;

  final Ref ref;
  final DshClient client;
  final MuxGeneration? generation;
  final Object syncScope;
  ValueNotifier<PromptUpload?>? upload;
  int? stopAttempt;
}

class _ObsoleteChatOperation implements Exception {
  const _ObsoleteChatOperation();
}

/// A file of the prompt could not be staged.
class _UploadFailed implements Exception {
  const _UploadFailed(this.cause);
  final Object cause;
}

final _random = Random.secure();

/// RFC 4122 v4 id for `session/prompt` (lets the echo be matched to the
/// optimistic bubble; retries with the same id are idempotent on DSH).
String _requestId() {
  final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-'
      '${hex.substring(16, 20)}-${hex.substring(20)}';
}

final chatProvider = NotifierProvider.autoDispose.family<ChatController, ChatState, String>(ChatController.new);

/// Read the Host's remaining budget once. Consuming just the first frame
/// cancels the attachment and hands expiration back to the Host. A suspended
/// phone must neither hold the wait open nor reject a question on a timer.
final questionWaitProvider = FutureProvider.autoDispose.family<({DateTime since, Duration budget})?, UserQuestionRequest>(
  (ref, request) async {
    final call = request.waitCallId;
    if (!request.timed || call == null) return null;
    final client = ref.watch(activeConnectionProvider.select(ChatController._liveClient));
    if (client == null || !ref.watch(chatProvider(request.sessionId).select((s) => s.questions.contains(request)))) {
      return null;
    }
    final attachment = client.claimQuestionWait(request.sessionId, call);
    ref.onDispose(attachment.cancel);
    await for (final frame in attachment.items) {
      if (frame case {'remainingMs': final num ms}) {
        return (since: clock.now(), budget: Duration(milliseconds: ms.ceil()));
      }
      break;
    }
    return null;
  },
  retry: (_, _) => null,
);

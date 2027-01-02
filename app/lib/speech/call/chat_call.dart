// A call with a conversation of the main chat: what the person says is sent
// as a message, as if typed (an open question takes it as its answer, like the
// composer does); the reply is every assistant step of the turn that follows,
// read in order (「我查一下」 before a tool call is said too).

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/chat_state.dart';
import '../../state/hosts_state.dart';
import '../../state/notify_state.dart';
import '../speech_settings.dart';
import 'voice_call.dart';

class ChatCallConversation implements CallConversation {
  /// [session] gives the conversation's id, creating it for a new chat.
  /// [isCurrent] ties a borrowed conversation to the connection and preset
  /// the person chose, even when a reconnect keeps the same host ID.
  ChatCallConversation(this._container, this._session, {String? existingSession, this.isCurrent})
    : _host = _container.read(activeHostProvider) {
    // An existing turn may already need approval when the call opens.
    if (existingSession != null) _follow(existingSession);
  }

  final ProviderContainer _container;
  final HostRef _host;
  final bool Function()? isCurrent;
  final Future<String?> Function() _session;
  final _replies = StreamController<CallReply>.broadcast();
  ProviderSubscription<ChatState>? _sub;
  String? _id;
  bool _disposed = false;

  /// Snapshot boundary for question replies and hosts without request echoes.
  Set<String> _before = const {};
  int _utterance = 0;
  int? _tracking;
  String? _requestId;
  bool _queued = false;
  bool _sawRunning = false;
  String _last = '';
  Timer? _idle;

  @override
  Stream<CallReply> get replies => _replies.stream;

  // An in-app host switch can reuse a session id while the minimized call is closing.
  bool get _ownsChat => !_disposed && _container.read(activeHostProvider) == _host && (isCurrent?.call() ?? true);

  @override
  bool get waiting {
    final id = sessionId;
    if (id == null) return false;
    final s = _container.read(chatProvider(id));
    return s.openApproval != null || s.questions.isNotEmpty;
  }

  /// The conversation the call is in, once it has one.
  String? get sessionId => _ownsChat ? _id : null;

  void _follow(String id) {
    if (_id == id && _sub != null) return;
    _sub?.close();
    _id = id;
    _sub = _container.listen<ChatState>(chatProvider(id), (_, next) => _changed(next));
    // Its replies are heard here: no banner for them while the call is up.
    _container.read(callChatProvider.notifier).set((host: _host, sessionId: id));
  }

  @override
  Future<bool> send(String text) async {
    if (!_ownsChat) return false;
    // A new utterance owns the reply, even if opening its chat or syncing takes time.
    final turn = ++_utterance;
    bool current() => _ownsChat && _utterance == turn;
    _idle?.cancel();
    _idle = null;
    _tracking = null;
    _requestId = null;
    _queued = false;
    final id = await _session();
    // The call ended while its conversation was made: nothing to follow.
    if (id == null || !current()) return false;
    _follow(id);
    final chat = _container.read(chatProvider(id).notifier);
    var state = _container.read(chatProvider(id));
    if (!state.controlReady && !await chat.waitForSync(isCurrent: current)) return false;
    // Hung up while the conversation caught up: it is not sent.
    if (!current()) return false;
    state = _container.read(chatProvider(id));
    _before = {for (final item in state.items) item.key};
    _sawRunning = state.running;
    _tracking = turn;
    _last = '';
    final bool ok;
    if (state.singleQuestion case final request? when state.openApproval == null) {
      ok = await chat.answer(request, [QuestionAnswer(request.questions.single.id, custom: text)]);
    } else {
      // With interruption disabled, only our own echo starts the next reply.
      _queued = state.running && !_container.read(callSettingsProvider).bargeIn;
      if (_queued) {
        _sawRunning = false;
        _tracking = null;
      }
      ok = await chat.send(
        text,
        mode: _queued ? SendMode.queue : SendMode.now,
        deliveryAllowed: isCurrent == null ? null : current,
        beforeDeliver: (requestId) async {
          if (!current()) return false;
          _requestId = requestId;
          _tracking = turn;
          return true;
        },
      );
    }
    if (_tracking != turn || !_ownsChat) return ok;
    if (!ok) {
      _tracking = null;
      return false;
    }
    _watchStart(_container.read(chatProvider(id)));
    return true;
  }

  // Time spent behind an active turn does not count against a queued request.
  void _watchStart(ChatState state) {
    if (_sawRunning || (_queued && state.running)) {
      _idle?.cancel();
      _idle = null;
    } else {
      _idle ??= Timer(const Duration(seconds: 90), _done);
    }
  }

  void _changed(ChatState state) {
    // A partial follow snapshot is not evidence that the turn has finished.
    if (_tracking == null || !state.controlReady || !_ownsChat) return;
    final id = _requestId;
    final index = id == null ? -1 : state.items.lastIndexWhere((item) => item is UserChatItem && item.requestId == id);
    if (_queued && index < 0) {
      _watchStart(state);
      return;
    }
    // Paging can prepend previously unseen assistant rows. Even without
    // an echo, those rows precede the last item visible when we spoke.
    final after = index >= 0 ? index : state.items.lastIndexWhere((item) => _before.contains(item.key));
    Iterable<ChatItem> items = state.items.skip(after + 1);
    var turnDone = false;
    if (index >= 0) {
      // A reconnect can deliver this turn and a later one together. A user
      // interjection can still belong to this turn; only the log bounds it.
      final seq = (state.items[index] as UserChatItem).seq;
      final at = state.turns.lastIndexWhere((turn) => turn.startSeq <= seq);
      final end = at < 0 ? null : state.turns[at].endSeq;
      final boundary = end != null && end > seq ? end : state.turns.elementAtOrNull(at + 1)?.startSeq;
      if (boundary != null) {
        turnDone = true;
        items = items.whereType<AssistantChatItem>().where((item) => item.seq != null && item.seq! < boundary);
      }
      if (items.any((item) => item is AssistantChatItem)) _sawRunning = true;
      _watchStart(state);
    }
    if (state.running) _sawRunning = true;
    if (_sawRunning) _idle?.cancel();
    final steps = [
      for (final item in items)
        if (item is AssistantChatItem && !_before.contains(item.key) && item.text.trim().isNotEmpty) item.text.trim(),
    ];
    final text = steps.join('\n');
    final ended = turnDone || (_sawRunning && !state.running);
    if (text != _last && (text.length >= _last.length || ended)) {
      _last = text;
      if (!_replies.isClosed) _replies.add(CallReply(text, done: false));
    }
    if (ended) _done();
  }

  void _done() {
    if (_tracking == null) return;
    _tracking = null;
    _idle?.cancel();
    if (_ownsChat && !_replies.isClosed) _replies.add(CallReply(_last, done: true));
  }

  @override
  Future<void> interrupt() async {
    _utterance++;
    final id = sessionId;
    _tracking = null;
    _idle?.cancel();
    if (id == null) return;
    if (_container.read(chatProvider(id)).running) await _container.read(chatProvider(id).notifier).cancel();
  }

  @override
  void dispose() {
    _disposed = true;
    _tracking = null;
    _idle?.cancel();
    _sub?.close();
    _sub = null;
    if (_id case final id?) {
      final active = _container.read(callChatProvider);
      if (active?.host == _host && active?.sessionId == id) {
        _container.read(callChatProvider.notifier).set(null);
      }
    }
    unawaited(_replies.close());
  }
}

// 语音通话 in her room: what the person says goes to her the way a typed line
// does (the room's own send, in either mode, with everything she knows), and
// her reply comes back without its marks, as the words she says.

import 'dart:async';

import '../speech/call/voice_call.dart';

class CompanionCallConversation implements CallConversation {
  /// [_send] sends a line the way the room's composer does; [_stop] stops her reply.
  CompanionCallConversation(this._send, this._stop, {this.session, this.waitingForOwner, this.fullMode});

  final String? Function()? session;
  final bool Function()? waitingForOwner;
  final bool Function()? fullMode;
  String? get sessionId => _replies.isClosed ? null : session?.call();

  final Future<bool> Function(String text) _send;
  final Future<void> Function() _stop;
  final _replies = StreamController<CallReply>.broadcast();
  Object? _tracking;
  String _last = '';
  Timer? _idle;

  @override
  Stream<CallReply> get replies => _replies.stream;

  @override
  bool get waiting => !_replies.isClosed && (waitingForOwner?.call() ?? false);

  @override
  Future<bool> send(String text) async {
    if (_replies.isClosed) return false;
    _idle?.cancel();
    final turn = _tracking = Object();
    _last = '';
    final ok = await _send(text);
    // Her answer may finish or a new utterance may arrive before the send returns.
    if (_tracking != turn) return ok;
    if (!ok) {
      _tracking = null;
      return false;
    }
    // A line that never gets an answer (it failed in the room): stop waiting.
    _idle = Timer(const Duration(seconds: 90), () {
      if (_tracking == turn && _last.isEmpty) done();
    });
    return true;
  }

  /// Her reply so far, as the room reads it.
  void reply(String words, {required bool running}) {
    if (_tracking == null) return;
    if (words != _last && (words.length >= _last.length || fullMode?.call() == true)) {
      _last = words;
      if (!_replies.isClosed) _replies.add(CallReply(words, done: false));
    }
    if (!running && (words.isNotEmpty || fullMode?.call() == true)) done();
  }

  /// The turn is over (finished or failed).
  void done() {
    if (_tracking == null) return;
    _tracking = null;
    _idle?.cancel();
    if (!_replies.isClosed) _replies.add(CallReply(_last, done: true));
  }

  @override
  Future<void> interrupt() async {
    if (_replies.isClosed) return;
    _tracking = null;
    _idle?.cancel();
    await _stop();
  }

  @override
  void dispose() {
    _tracking = null;
    _idle?.cancel();
    unawaited(_replies.close());
  }
}

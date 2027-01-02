// 语音通话: talking with a conversation, hands free. The microphone is cut into
// utterances on the phone (speech/call capture: echo cancellation, a speech
// gate, 300 ms kept before each start); each utterance is recognized whole
// (DeepSeek's recognizer by default) and sent as an ordinary message; the reply
// is read aloud while it is still being written.
//
// Speaking over the reply (插话打断, on by default) goes in two steps, as voice
// agents do it: she steps back at once (quieter), and what was said decides —
// agreement (嗯、对、好的) and noise let her carry on, 停 / 等一下 stop her, and
// anything else, or talking on past [VoiceCallController.confirmAfter] (1.6 s), is the
// person taking the turn: she stops, the turn behind her too, and the next
// message tells the model where she was cut off.
//
// The controller knows nothing of widgets or of where messages go: a
// [CallConversation] sends and reports the reply, a [VoiceCloud] recognizes,
// [voice] makes a fresh [SpeechOut] for each reply.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../diagnostics/diagnostics_channel.dart';
import '../speech_audio.dart';
import '../speech_out.dart';
import '../voice_cloud.dart';
import 'turn_words.dart';

enum CallPhase {
  /// Getting the microphone.
  starting,

  /// Waiting for the person to speak.
  listening,

  /// The person is speaking.
  hearing,

  /// Recognizing what was said, then waiting for the reply's first words.
  thinking,

  /// The reply is being read aloud.
  speaking,

  ended,
}

enum CallEnd { hungUp, permission, microphone, noRecognizer, background, failed, idle }

/// Keep call_ended codes 0–6 stable. These all present as a normal hang-up.
enum CallHangUp {
  manual(0),
  notification(10),
  taskRemoved(11),
  hostChanged(12),
  pageClosed(13);

  const CallHangUp(this.code);
  final int code;
}

/// The reply to what was last sent, so far.
class CallReply {
  const CallReply(this.text, {required this.done});

  /// Latest visible reply. A durable message can replace a streaming draft.
  final String text;

  /// The turn ended.
  final bool done;
}

/// Where a call's messages go and its replies come from.
abstract class CallConversation {
  /// Sends what the person said; false when it could not go.
  Future<bool> send(String text);

  /// The reply to the last [send], as it grows.
  Stream<CallReply> get replies;

  /// Stops the turn under way (the person spoke over it).
  Future<void> interrupt();

  /// Waiting on the person (an approval, a question): the call page shows it.
  bool get waiting;

  void dispose();
}

/// The person's choices for a call: speaking over her stops her; the
/// loudspeaker or the earpiece; [spokenHint] goes before the first message.
typedef CallChoices = ({bool bargeIn, bool speaker, String? spokenHint, CallPause pause, bool volumeGate});

/// One exchange of the call as it reads: what the person said, and her reply
/// as far as it is known (all of it, or, [cut], as far as she got).
@immutable
class CallTurn {
  const CallTurn(this.you, {this.her = '', this.cut = false});

  final String you;
  final String her;
  final bool cut;
}

class VoiceCallController extends ChangeNotifier {
  VoiceCallController({
    required this.audio,
    required this.conversation,
    required this.recognizer,
    required this.voice,
    required this.choices,
    this.permission,
    this.cutNote,
    this.verbatimInput,
    this.thinkingCue,
    this.keepInBackground,
    this.callTitle,
    this.confirmAfter = const Duration(milliseconds: 1600),
    this.cueAfter = const Duration(milliseconds: 1200),
  });

  /// Talking over her this long takes the turn unless the live words match playback.
  final Duration confirmAfter;

  /// No reply yet this long after the person finished: the thinking cue, once a turn.
  final Duration cueAfter;

  /// The line telling the model where the person cut its reply off ([heard]:
  /// the end of what they heard, '' when they cut in before a word).
  final String Function(String heard)? cutNote;

  /// The conversation carries its call context separately from the user's
  /// utterance. Do not attribute the app hint or a cut-off reply to them.
  final bool Function()? verbatimInput;

  /// Plays the soft "still thinking" sound.
  final Future<void> Function()? thinkingCue;

  /// Whether the call should stay alive when the app moves to the background.
  final Future<bool> Function()? keepInBackground;

  /// Conversation title shown in the ongoing call notification when supported.
  final String? callTitle;

  final SpeechAudio audio;
  final CallConversation conversation;

  /// The recognizer for this call; null when none can be had (the call ends).
  final Future<VoiceCloud?> Function() recognizer;

  /// A voice for one reply.
  final SpeechOut Function() voice;

  /// The saved choices, read as the call starts (they may still be loading
  /// when the page opens).
  final Future<CallChoices> Function() choices;
  bool _bargeIn = true;
  CallPause _pause = CallPause.normal;

  /// Put before the call's first message: asks for short spoken answers.
  String? _spokenHint;

  /// Asks for the microphone (the system dialog); false when refused.
  final Future<bool> Function()? permission;

  /// The microphone is being asked for: the dialog may pause the app.
  bool get asking => _asking;
  bool _asking = false;

  CallPhase _phase = CallPhase.starting;
  CallEnd? _ended;
  bool _muted = false;
  bool _micSilenced = false;
  bool _speaker = true;
  bool _backgroundWanted = false;
  bool _backgroundActive = false;
  bool? _nativeBackground;
  bool _inBackground = false;
  int _backgroundRequest = 0;
  int _syncedBackgroundRequest = -1;
  bool? _speakerPreference;
  int _speakerRequest = 0;
  Object? _speakerError;
  Completer<void>? _initialSpeaker;
  double _micLevel = 0;
  double _voiceLevel = 0;
  String _heard = '';
  String _reply = '';
  Object? _error;
  bool _errorListening = true;
  bool _hinted = false;

  /// The person began speaking over her: she is quieter until it is known what they said.
  bool _over = false;
  // Unlike _over this survives a hard cut, but only for this mic utterance.
  bool _overSpeaker = false;
  String _liveEcho = '';
  bool _ignoreOverlap = false;
  String get _playedOver => _overSpeaker ? _out?.heard ?? _cutAt ?? _said : '';
  Timer? _overTimer;
  Timer? _idleTimer;
  int _idleMinutes = 0;

  /// Since the person began talking over her (for [_overTimer]'s deadline).
  final _overFor = Stopwatch();

  /// What the person had heard of a reply they cut off, for their next message.
  String? _cutAt;

  /// The person's words as the phone hears them while they speak (live captions,
  /// when the streaming recognizer is there); the message still goes from [recognizer].
  String _live = '';

  /// What she has said of the reply so far, while her voice carries it.
  String _said = '';
  bool _voiced = false;
  Timer? _cueTimer;
  bool _cued = false;

  VoiceCloud? _cloud;
  StreamSubscription<SpeechAudioEvent>? _audioSub;
  StreamSubscription<CallReply>? _replySub;
  SpeechOut? _out;
  StreamSubscription<SpeechOutEvent>? _outSub;
  bool _replyDone = true;
  int _turn = 0;
  int _recognizing = 0;
  bool _transcribing = false;

  /// Skip suppresses speech through this recognition, including a reply still in flight.
  int _hushed = 0;
  bool _disposed = false;

  final _turns = <CallTurn>[];

  /// The call so far, oldest first.
  List<CallTurn> get turns => List.unmodifiable(_turns);

  CallPhase get phase => _phase;
  CallEnd? get ended => _ended;
  bool get muted => _muted;
  bool get micSilenced => _micSilenced;
  bool get speaker => _speaker;
  bool get backgroundActive => _backgroundActive;
  double get micLevel => _micSilenced ? 0 : _micLevel;
  double get voiceLevel => _voiceLevel;

  /// What the person is saying now (live), else what they said last (recognized).
  String get heard => (_phase == CallPhase.hearing || _over) && _live.isNotEmpty ? _live : _heard;

  /// Words heard live by the phone's own recognizer. Over her voice, a few real
  /// words (not agreement) are enough: the person is taking the turn.
  void live(String text) {
    if (_phase == CallPhase.ended) return;
    final echo = matchesPlayback(text, _playedOver) || matchesPlayback(text, _liveEcho);
    if (_over && echo) {
      // Playback can progress past this exact tail before cloud recognition
      // arrives. Keep the match for this utterance only.
      _liveEcho = text;
      _overTimer?.cancel();
    }
    _live = echo ? '' : text.trim();
    if (_over && _live.runes.length >= 4 && overWords(_live) == OverWords.speech) _cutIn();
    notifyListeners();
  }

  /// The reply being read (so far).
  String get reply => _reply;

  /// The reply as far as she has said it (nothing yet while her voice gets
  /// ready); all of it when there is no voice.
  String get caption => _voiced || _out != null ? _said : _reply;

  /// The thinking cue may still play: nothing of the reply has a voice yet.
  bool get cueStill => _phase == CallPhase.thinking && _out == null;

  /// The last thing that went wrong without ending the call (recognition,
  /// sending, the voice); cleared when the next turn starts.
  Object? get error => _error;

  /// Whether [error] came from speech recognition rather than TTS / playback output.
  bool get errorListening => _errorListening;

  Future<VoiceCloud?> _resolveRecognizer() async {
    try {
      return await recognizer();
    } on Exception {
      // A failed credential or model lookup leaves no selected recognizer.
      return null;
    }
  }

  /// Hold the next utterance until the latest choice resolves. Never send it
  /// to a provider the caller has just switched away from.
  Future<void> refreshRecognizer() async {
    if (_phase == CallPhase.ended) return;
    final mine = ++_refreshing;
    // Still starting: start() looks again with the new setting.
    if (_cloud == null) return;
    _changingRecognizer ??= Completer<void>();
    final next = await _resolveRecognizer();
    if (mine != _refreshing || _phase == CallPhase.ended) return;
    if (next == null) {
      _end(CallEnd.noRecognizer);
      return;
    }
    _cloud = next;
    _changingRecognizer?.complete();
    _changingRecognizer = null;
  }

  int _refreshing = 0;
  Completer<void>? _changingRecognizer;

  Future<void> start() async {
    unawaited(const DiagnosticsChannel().recordVoiceStage('call_started'));
    // A minimized call can outlive the character that owned its microphone.
    _replySub = conversation.replies.listen(_onReply, onDone: () => hangUp(CallHangUp.pageClosed));
    _audioSub = audio.events.listen(_onAudio);
    final chosen = await choices();
    if (_disposed || _phase == CallPhase.ended) return;
    if (keepInBackground case final askBg? when _backgroundRequest == 0) {
      final keep = await askBg();
      if (_disposed || _phase == CallPhase.ended) return;
      if (_backgroundRequest == 0) _backgroundWanted = keep;
    }
    _bargeIn = chosen.bargeIn;
    _pause = chosen.pause;
    if (!audio.requiresSpeakerAck) _speaker = _speakerPreference ?? chosen.speaker;
    _spokenHint = chosen.spokenHint;
    notifyListeners();
    VoiceCloud? cloud;
    int mine;
    do {
      // Changed while this looked (refreshRecognizer during start): look again.
      mine = ++_refreshing;
      cloud = await _resolveRecognizer();
      if (_disposed || _phase == CallPhase.ended) return;
    } while (mine != _refreshing);
    if (cloud == null) {
      _end(CallEnd.noRecognizer);
      return;
    }
    _cloud = cloud;
    final ask = permission;
    if (ask != null) {
      _asking = true;
      final granted = await ask().catchError((Object _) => false);
      _asking = false;
      if (_disposed || _phase == CallPhase.ended) return;
      if (!granted) {
        _end(CallEnd.permission);
        return;
      }
    }
    unawaited(const DiagnosticsChannel().recordVoiceStage('preparing'));
    _nativeBackground = null;
    final startBgRequest = _backgroundRequest;
    final startedBackground = _backgroundWanted;
    final started = audio.requiresSpeakerAck
        ? await audio.startCallMuted(
            bargeIn: _bargeIn,
            pause: _pause,
            muted: _muted,
            background: startedBackground,
            title: callTitle,
          )
        : await audio.startCall(
            bargeIn: _bargeIn,
            pause: _pause,
            background: startedBackground,
            title: callTitle,
            volumeGate: chosen.volumeGate,
          );
    if (_disposed || _phase == CallPhase.ended) {
      // OH already retired this native generation in _end. Its old success
      // acknowledgement must not issue a global stop after a newer call starts.
      if (started == CallStart.ok && !audio.requiresSpeakerAck) unawaited(audio.stopCall());
      return;
    }
    switch (started) {
      case CallStart.ok:
        _syncedBackgroundRequest = startBgRequest;
        _backgroundActive = startedBackground && (_nativeBackground ?? true);
        _reconcileBackground();
        unawaited(const DiagnosticsChannel().recordVoiceStage('capture_started'));
        if (audio.requiresSpeakerAck) {
          // A newer control can supersede this request while the call starts.
          // start() still waits for the current acknowledgement or call end.
          final ready = _initialSpeaker = Completer<void>();
          unawaited(_setSpeakerChecked(_speakerPreference ?? chosen.speaker));
          await ready.future;
          return;
        } else {
          await _applySpeaker(_speaker, manual: _speakerPreference != null);
          if (_disposed || _phase == CallPhase.ended) return;
        }
        _reconcileBackground();
        _set(CallPhase.listening);
      case CallStart.permission:
        _end(CallEnd.permission);
      case CallStart.microphone || CallStart.unavailable:
        _end(CallEnd.microphone);
    }
  }

  void _onAudio(SpeechAudioEvent event) {
    if (_phase == CallPhase.ended) return;
    switch (event) {
      case MicLevel(:final value):
        _micLevel = value;
        notifyListeners();
      case SpeechStart(:final over):
        _live = '';
        _liveEcho = '';
        final out = _out;
        final overlap = over || _phase == CallPhase.speaking;
        _ignoreOverlap = _muted || (overlap && !_bargeIn);
        if (_ignoreOverlap) {
          // A native start already in flight can arrive just after switching off.
          if (out != null && out.canDuck) out.duck(false);
          return;
        }
        _overSpeaker = overlap && out != null && _speaker;
        if (overlap && out != null) {
          _over = true;
          // On loudspeaker even a fixed-volume voice can trigger the mic.
          // Give it the same opportunity to reject echo as a duckable voice.
          if (!out.canDuck && !_overSpeaker) {
            _cutIn();
            return;
          }
          // Over her voice: quieter (the native side already turned her down)
          // until what was said is known, or the person keeps talking.
          if (out.canDuck) out.duck(true);
          _overTimer?.cancel();
          // The chosen pause's extra quiet doesn't count as talking on: a short
          // 嗯嗯 still arrives as an utterance before this confirms.
          _overFor
            ..reset()
            ..start();
          _overTimer = Timer(confirmAfter + _pause.longer, _cutIn);
          return;
        }
        _set(CallPhase.hearing);
      case Utterance(:final wav, :final duration):
        if (_ignoreOverlap) return;
        unawaited(const DiagnosticsChannel().recordVoiceStage('utterance_ready'));
        // Finished before [confirmAfter]: the words decide.
        _overTimer?.cancel();
        // The live words stand in until the recognizer's come back.
        if (_live.isNotEmpty && !_overSpeaker) _heard = _live;
        _live = '';
        unawaited(_recognize(wav, duration));
      case CallError(:final reason):
        _end(reason == 'background' ? CallEnd.background : CallEnd.failed);
      case CallMicSilenced(:final silenced):
        if (_micSilenced == silenced) return;
        _micSilenced = silenced;
        _micLevel = 0;
        unawaited(const DiagnosticsChannel().recordVoiceStage('call_mic_silenced', code: silenced ? 1 : 0));
        notifyListeners();
      case CallAudioFocus(:final code):
        unawaited(const DiagnosticsChannel().recordVoiceStage('call_audio_focus', code: code));
      case CallBackgroundEvent(:final active):
        _nativeBackground = active;
        _backgroundActive = _backgroundWanted && active;
        if (_inBackground && !_backgroundActive && !_asking) {
          _end(CallEnd.background);
          return;
        }
        notifyListeners();
      case CallActionEvent(:final action, :final muted, :final taskRemoved):
        switch (action) {
          case 'hangUp':
            hangUp(taskRemoved ? CallHangUp.taskRemoved : CallHangUp.notification);
          case 'mute' when muted != null:
            if (muted != _muted) {
              _muted = muted;
              _micLevel = 0;
              if (muted) _dismissOverlap();
              if (muted && _phase == CallPhase.hearing) _set(CallPhase.listening);
              notifyListeners();
            }
          case 'toggleMute':
            setMuted(!_muted);
        }
      case PlayEvent() || PlayLevel():
        break;
    }
  }

  Future<void> _recognize(Uint8List wav, Duration duration) async {
    final played = _playedOver;
    final echo = _liveEcho;
    _overSpeaker = false;
    if (_cloud == null || _muted) return;
    // Said over her (she may already have stopped, if they talked on).
    final over = _over || _cutAt != null;
    // Too short to be words (a cough, a knock).
    if (duration < const Duration(milliseconds: 350)) {
      if (_over) {
        _carryOn();
      } else if (_phase == CallPhase.hearing) {
        _set(CallPhase.listening);
      }
      return;
    }
    final mine = ++_recognizing;
    _transcribing = true;
    _error = null;
    if (!_over) _set(CallPhase.thinking);
    while (_changingRecognizer != null) {
      await _changingRecognizer!.future;
      if (_phase == CallPhase.ended || mine != _recognizing) return;
    }
    final cloud = _cloud!;
    final backend = cloud.diagnosticBackend;
    String text;
    try {
      unawaited(const DiagnosticsChannel().recordVoiceStage('recognizing', backend: backend));
      text = await cloud.transcribe(wav);
      unawaited(const DiagnosticsChannel().recordVoiceStage('recognized', backend: backend));
    } catch (error) {
      unawaited(const DiagnosticsChannel().recordVoiceStage('failed', backend: backend));
      if (_phase == CallPhase.ended || mine != _recognizing) return;
      _transcribing = false;
      if (_over) {
        // Could not make it out: she carries on.
        _carryOn();
        return;
      }
      _error = error;
      _errorListening = true;
      _set(CallPhase.listening);
      return;
    }
    if (_phase == CallPhase.ended || mine != _recognizing) return;
    _transcribing = false;
    var taken = over ? overWords(text) : OverWords.speech;
    if (taken == OverWords.speech && (matchesPlayback(text, played) || matchesPlayback(text, echo))) {
      taken = OverWords.backchannel;
    }
    if (taken == OverWords.backchannel && _over) {
      _carryOn();
      return;
    }
    if (_over) _cutIn();
    if (!over && text.trim().isEmpty) {
      _error = const CallNotHeard();
      _errorListening = true;
    }
    if (taken != OverWords.speech || text.trim().isEmpty) {
      // 停, agreement after she stopped, or nothing at all: nothing to send (where
      // she was cut off still goes with the next message).
      _set(_out == null ? CallPhase.listening : CallPhase.speaking);
      return;
    }
    await _submit(text.trim(), mine);
  }

  bool get canType => _phase != CallPhase.starting && _phase != CallPhase.ended;

  /// A typed correction takes the place of a pending recognition. It also
  /// works while muted, without changing the microphone or the saved draft.
  Future<bool> sendText(String text) async {
    final words = text.trim();
    if (!canType || words.isEmpty) return false;
    if (_phase == CallPhase.hearing) _ignoreOverlap = true;
    _dismissOverlap();
    _stopVoice();
    _live = '';
    _transcribing = false;
    _error = null;
    return _submit(words, ++_recognizing);
  }

  Future<bool> _submit(String words, int mine) async {
    _heard = words;
    _turns.add(CallTurn(_heard));
    _reply = '';
    _said = '';
    _voiced = false;
    _turn = mine;
    // Skipped while this was being made out: it still goes, its reply is not read.
    final hushed = mine == _hushed;
    _replyDone = false;
    final hint = _spokenHint;
    final cut = _cutAt;
    _cutAt = null;
    final note = cut == null ? null : cutNote?.call(cut.length > 30 ? '…${cut.substring(cut.length - 30)}' : cut);
    final hadHint = _hinted;
    final message = [if (!hadHint && hint != null) hint, ?note, _heard].join('\n');
    _hinted = true;
    _cued = false;
    _cueTimer?.cancel();
    if (hushed) {
      if (!_disposed) notifyListeners();
    } else {
      _cueTimer = Timer(cueAfter, _cue);
      _set(CallPhase.thinking);
    }
    bool sent;
    try {
      sent = await conversation.send(verbatimInput?.call() == true ? _heard : message);
    } on Exception {
      sent = false;
    }
    if (_phase == CallPhase.ended || mine != _turn) return sent;
    if (!sent) {
      _hinted = hadHint;
      _cutAt ??= cut;
      _turns.removeLast();
      _replyDone = true;
      _error = const CallSendFailed();
      _errorListening = true;
      _set(CallPhase.listening);
    }
    return sent;
  }

  void _onReply(CallReply reply) {
    if (_phase == CallPhase.ended || _replyDone) return;
    if (_turn <= _hushed) {
      if (reply.done) {
        _replyDone = true;
        _resetIdleTimer();
      }
      return;
    }
    final text = reply.text;
    if (text != _reply) {
      final extendsReply = text.startsWith(_reply);
      if (!extendsReply) {
        _stopVoice();
        _said = '';
        _voiced = false;
      }
      if (text.isNotEmpty) {
        if (_reply.isEmpty) unawaited(const DiagnosticsChannel().recordVoiceStage('reply_received'));
        final out = _out ??= _newVoice();
        out.add(extendsReply ? text.substring(_reply.length) : text);
      } else if (_phase == CallPhase.speaking) {
        _set(CallPhase.thinking);
      }
      _reply = text;
      if (_turns.isNotEmpty) _turns.last = CallTurn(_turns.last.you, her: text);
      notifyListeners();
    }
    if (reply.done) {
      _replyDone = true;
      final out = _out;
      if (out == null) {
        // Nothing to say (the turn only ran tools, or was stopped).
        if (_phase == CallPhase.thinking) {
          _set(CallPhase.listening);
        } else if (_phase == CallPhase.listening) {
          // Playback can fail before the host finishes answering.
          _resetIdleTimer();
        }
      } else {
        out.finish();
      }
    }
  }

  /// The person takes the turn over her: she stops where they cut in, and so
  /// does the turn behind her.
  void _cutIn() {
    _overTimer?.cancel();
    if (!_over) return;
    unawaited(const DiagnosticsChannel().recordVoiceStage('interrupted'));
    _over = false;
    final out = _out;
    if (out != null) {
      _cutAt = out.heard;
      if (_turns.isNotEmpty && _turns.last.her.isNotEmpty) {
        _turns.last = CallTurn(_turns.last.you, her: out.heard, cut: true);
      }
      _stopVoice();
    }
    if (!_replyDone) unawaited(conversation.interrupt());
    _replyDone = true;
    _set(CallPhase.hearing);
  }

  /// It was agreement or noise: she comes back up and carries on.
  void _carryOn() {
    _overTimer?.cancel();
    _over = false;
    final out = _out;
    if (out == null) {
      if (_phase != CallPhase.thinking) _set(CallPhase.listening);
      return;
    }
    if (out.canDuck) out.duck(false);
    _set(CallPhase.speaking);
  }

  // Muting can drop the native utterance completely. Don't leave the voice
  // ducked with a timer that will interrupt it when no words can arrive.
  void _dismissOverlap() {
    if (!_over) return;
    _ignoreOverlap = true;
    _overSpeaker = false;
    _recognizing++;
    _transcribing = false;
    _carryOn();
  }

  void _cue() {
    // Only before any reply text: the cue's stream would take the place of her voice's.
    if (_cued || !cueStill) return;
    _cued = true;
    unawaited(thinkingCue?.call());
  }

  SpeechOut _newVoice() {
    final out = voice();
    final turn = _turn;
    _outSub = out.events.listen((event) {
      if (!identical(_out, out) || _phase == CallPhase.ended) return;
      switch (event) {
        case SpeechOutStarted():
          if (_over) {
            if (!out.canDuck) {
              _cutIn();
              return;
            }
            out.duck(true);
          }
          _voiced = true;
          _cueTimer?.cancel();
          if (_phase == CallPhase.thinking || _phase == CallPhase.listening) _set(CallPhase.speaking);
        case SpeechOutLevel(:final value):
          _voiceLevel = value;
          _said = out.heard;
          notifyListeners();
        case SpeechOutDone():
          _said = out.heard;
          _clearVoice(out);
          if (_phase == CallPhase.speaking || (_phase == CallPhase.thinking && turn == _turn && _replyDone)) {
            _set(CallPhase.listening);
          }
        case SpeechOutFailed(:final error):
          _clearVoice(out);
          _voiced = false;
          _error = error;
          _errorListening = false;
          if (_phase == CallPhase.speaking || _phase == CallPhase.thinking) _set(CallPhase.listening);
      }
    });
    return out;
  }

  void _clearVoice(SpeechOut out) {
    if (!identical(_out, out)) return;
    _out = null;
    if (_phase == CallPhase.listening) _resetIdleTimer();
    unawaited(_outSub?.cancel());
    _outSub = null;
    _voiceLevel = 0;
  }

  void _stopVoice() {
    final out = _out;
    if (out == null) return;
    _clearVoice(out);
    out.stop();
  }

  /// The microphone hears nothing (and nothing is recorded) while muted.
  void setMuted(bool on) {
    if (_phase == CallPhase.ended) return;
    _muted = on;
    _micLevel = 0;
    if (on) _dismissOverlap();
    unawaited(audio.mute(on));
    if (on && _phase == CallPhase.hearing) _set(CallPhase.listening);
    notifyListeners();
  }

  void setBargeIn(bool on) {
    if (_phase == CallPhase.ended || on == _bargeIn) return;
    _bargeIn = on;
    if (!on) _dismissOverlap();
    unawaited(audio.bargeIn(on));
  }

  /// Changed in 通话设置: the next pause is judged by it (the one under way too).
  void setPause(CallPause pause) {
    if (_phase == CallPhase.ended || pause == _pause) return;
    _pause = pause;
    // Talking over her right now: the deadline moves with the pause, from when they began.
    if (_overTimer?.isActive ?? false) {
      _overTimer!.cancel();
      final left = confirmAfter + pause.longer - _overFor.elapsed;
      _overTimer = Timer(left.isNegative ? Duration.zero : left, _cutIn);
    }
    // Before the microphone is open this changes nothing there; startCall takes [_pause].
    unawaited(audio.callPause(pause));
  }

  void _reconcileBackground() {
    if (_backgroundRequest == _syncedBackgroundRequest) return;
    final desired = _backgroundWanted;
    final request = _syncedBackgroundRequest = _backgroundRequest;
    unawaited(
      audio.callBackground(desired, title: callTitle).then((accepted) {
        if (_disposed || _phase == CallPhase.ended || request != _backgroundRequest) return;
        _backgroundActive = desired && (_nativeBackground ?? accepted);
        if (_inBackground && !_backgroundActive && !_asking) {
          _end(CallEnd.background);
          return;
        }
        notifyListeners();
      }),
    );
  }

  /// Changed in 通话设置: keeps the call alive in background (or drops its
  /// native background lease when switched off).
  Future<void> setBackground(bool on) async {
    if (_phase == CallPhase.ended) return;
    final request = ++_backgroundRequest;
    _backgroundWanted = on;
    _nativeBackground = null;
    if (_phase == CallPhase.starting) return;
    _syncedBackgroundRequest = request;
    final accepted = await audio.callBackground(on, title: callTitle);
    if (_disposed || _phase == CallPhase.ended || request != _backgroundRequest) return;
    _backgroundActive = on && (_nativeBackground ?? accepted);
    if (_inBackground && !_backgroundActive && !_asking) {
      _end(CallEnd.background);
      return;
    }
    notifyListeners();
  }

  Future<void> setSpeaker(bool on) async {
    if (_phase == CallPhase.ended) return;
    _speakerPreference = on;
    if (audio.requiresSpeakerAck) return _setSpeakerChecked(on);
    if (_speakerRequest == 0) {
      // Capture is still starting. The first route request will use this tap.
      _speaker = on;
    } else {
      await _applySpeaker(on, manual: true);
    }
    notifyListeners();
  }

  Future<void> _applySpeaker(bool on, {required bool manual}) async {
    final request = ++_speakerRequest;
    final accepted = await audio.speaker(on, manual: manual);
    if (request == _speakerRequest) _speaker = accepted;
  }

  Future<void> _setSpeakerChecked(bool on) async {
    final request = ++_speakerRequest;
    try {
      final accepted = await audio.speaker(on);
      if (_disposed || _phase == CallPhase.ended || request != _speakerRequest) return;
      _speaker = accepted;
      if (identical(_error, _speakerError)) _error = null;
      _speakerError = null;
      final ready = _initialSpeaker;
      if (ready != null) {
        _initialSpeaker = null;
        _reconcileBackground();
        _set(CallPhase.listening);
        ready.complete();
        return;
      }
    } catch (error) {
      if (_disposed || _phase == CallPhase.ended || request != _speakerRequest) return;
      // The existing call error state is safe for the UI's unawaited control.
      // Keep the previous preference; the requested value was not accepted.
      _error = _speakerError = error;
      _errorListening = false;
      if (_initialSpeaker != null) {
        // There is no acknowledged preference for this new call yet.
        _end(CallEnd.failed);
        return;
      }
    }
    notifyListeners();
  }

  /// Tapped while she speaks: she stops, the reply goes on in the conversation.
  /// Before she has begun (her voice about to be tried out on the same
  /// speaker), she won't read this reply at all.
  void skip() {
    if (_phase != CallPhase.speaking && _phase != CallPhase.thinking) return;
    // Thinking may still be making out what was said: that reply stays quiet too.
    _hushed = _recognizing;
    _cueTimer?.cancel();
    _stopVoice();
    // The rest is there to read. The model may still be working.
    _voiced = false;
    _set(CallPhase.listening);
  }

  void hangUp([CallHangUp source = CallHangUp.manual]) => _end(CallEnd.hungUp, source: source);

  void setIdleMinutes(int minutes) {
    _idleMinutes = minutes;
    _resetIdleTimer();
  }

  // Level samples continue even in silence. Count an uninterrupted stretch
  // of waiting for the user, never time spent recognizing, answering or playing.
  bool get _idle => _phase == CallPhase.listening && !_transcribing && _replyDone && _out == null && !_over;

  void _resetIdleTimer() {
    _idleTimer?.cancel();
    if (_idleMinutes == 0 || !_idle) return;
    _idleTimer = Timer(Duration(minutes: _idleMinutes), () {
      if (_idle) _end(CallEnd.idle);
    });
  }

  /// The app went to the background: keep going when background continuation
  /// is active, otherwise end rather than listen to silence.
  void backgrounded() {
    if (_asking) return;
    _inBackground = true;
    if (!_backgroundActive) _end(CallEnd.background);
  }

  void resumed() {
    _inBackground = false;
  }

  void _end(CallEnd why, {CallHangUp? source}) {
    if (_phase == CallPhase.ended) return;
    _speakerRequest++;
    _backgroundRequest++;
    _backgroundActive = false;
    _micSilenced = false;
    _nativeBackground = null;
    unawaited(const DiagnosticsChannel().recordVoiceStage('call_ended', code: source?.code ?? why.index));
    _ended = why;
    _changingRecognizer?.complete();
    _changingRecognizer = null;
    _overTimer?.cancel();
    _cueTimer?.cancel();
    _stopVoice();
    unawaited(audio.stopCall());
    unawaited(_replySub?.cancel());
    unawaited(_audioSub?.cancel());
    _set(CallPhase.ended);
    final ready = _initialSpeaker;
    _initialSpeaker = null;
    ready?.complete();
  }

  void _set(CallPhase phase) {
    if (_phase != phase && phase == CallPhase.listening) {
      unawaited(const DiagnosticsChannel().recordVoiceStage('listening'));
    }
    _phase = phase;
    _resetIdleTimer();
    if (!_disposed) notifyListeners();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    // Quiet first: the page is going away and listens no more.
    _disposed = true;
    hangUp(CallHangUp.pageClosed);
    conversation.dispose();
    super.dispose();
  }
}

/// A complete utterance reached the recognizer, but it returned no words.
class CallNotHeard implements Exception {
  const CallNotHeard();
}

/// What was said could not be sent (no engine, the conversation is busy elsewhere).
class CallSendFailed implements Exception {
  const CallSendFailed();
}

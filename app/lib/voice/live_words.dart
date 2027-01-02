// Words as they are spoken: a recorder's PCM (a tap on the native capture, no
// second recorder) through the phone's streaming recognizer, while its model is
// installed. Calls show captions. Offline dictation keeps the final text.

import 'dart:async';
import 'dart:typed_data';

import 'native_trial.dart';
import 'streaming_asr.dart';
import 'streaming_pcm.dart';

class LiveWords {
  LiveWords(this._pcm, this._asr, this._model, this._source, this._onWords, {this._trial, this._onFailure});

  final StreamingPcmCapture _pcm;
  final StreamingAsr _asr;
  final StreamingAsrModel _model;
  final StreamingPcmSource _source;
  final void Function(String words) _onWords;
  final void Function(Object error)? _onFailure;
  final _sentences = <String>[];
  Object? _failure;
  Object? get failure => _failure;
  StreamSubscription<StreamingPcmReset>? _resets;
  int _reset = 0;
  bool _paused = false;
  bool _started = false;
  Future<void>? _releasing;
  static final _asrOwner = Expando<LiveWords>();
  static final _pcmOwner = Expando<LiveWords>();
  bool get _ownsCapture => identical(_asrOwner[_asr], this) && identical(_pcmOwner[_pcm], this);

  /// The first run on this phone, watched in case it takes the app down.
  final NativeTrial? _trial;
  bool _proving = false;
  StreamSubscription<StreamingAsrEvent>? _events;
  StreamSubscription<Object>? _frames;
  bool _stopped = false;

  /// Throws when the recognizer or the capture will not start (or, with
  /// [LiveWordsBlocked], once crashed the app here); nothing is left running
  /// then. A [stop] while it starts has the last word.
  Future<void> start() async {
    if (_started || _stopped) throw StateError('LiveWords can only start once');
    _started = true;
    if (_trial case final trial?) {
      if (trial.blocked()) throw const LiveWordsBlocked();
      _proving = !trial.proven;
      if (_proving) trial.begin();
    }
    try {
      _asrOwner[_asr] = this;
      _pcmOwner[_pcm] = this;
      _events = _asr.events.listen((event) {
        // An offline final can arrive after PCM has stopped, but never from a successor.
        if (!identical(_asrOwner[_asr], this) || (_model.isSystem && (_stopped || _paused))) return;
        if (_source == StreamingPcmSource.dictation && !_model.isSystem) {
          // The decoder resets after a pause. Keep each completed utterance once.
          _onWords([..._sentences, event.text].join(' '));
          if (event is StreamingAsrFinal) _sentences.add(event.text);
        } else {
          _onWords(event.text);
        }
      }, onError: _failed);
      await _asr.start(_model);
      if (_stopped) return await _release();
      if (!_ownsCapture) throw StateError('LiveWords was replaced');
      // A frame that lands while it stops is simply not heard.
      _frames = _pcm.frames.listen((frame) => unawaited(_feed(frame)), onError: _failed);
      if (_model.isSystem) _resets = _pcm.resets.listen(_resetCaption);
      await _pcm.start(_source);
      if (_stopped) return await _release();
      if (!_ownsCapture) throw StateError('LiveWords was replaced');
    } catch (_) {
      await _release();
      rethrow;
    }
  }

  Future<void> _feed(Uint8List frame) async {
    if (_paused || _stopped || !_ownsCapture) return;
    final reset = _reset;
    try {
      await _asr.feed(frame);
    } on Object catch (error) {
      if (reset == _reset) _failed(error);
      return;
    }
    if (_paused || _stopped || reset != _reset || !_ownsCapture) return;
    if (_proving) {
      _proving = false;
      _trial?.passed();
    }
  }

  void _failed(Object error) {
    if (!_model.isSystem) {
      _failure ??= error;
      return;
    }
    if (_stopped || _failure != null || !_ownsCapture) return;
    _failure = error;
    _paused = true;
    _onWords('');
    _onFailure?.call(error);
    unawaited(stop().catchError((Object _) {}));
  }

  void _resetCaption(StreamingPcmReset reason) {
    if (_stopped || !_ownsCapture) return;
    final reset = ++_reset;
    _paused = true;
    _onWords('');
    if (reason == StreamingPcmReset.stopped) {
      unawaited(stop().catchError(_failed));
    } else if (reason == StreamingPcmReset.muted) {
      unawaited(_asr.stop(finalize: false).catchError(_failed));
    } else {
      unawaited(_resume(reset));
    }
  }

  Future<void> _resume(int reset) async {
    try {
      if (_stopped || reset != _reset || !_ownsCapture) return;
      await _asr.stop(finalize: false);
      if (_stopped || reset != _reset || !_ownsCapture) return;
      await _asr.start(_model);
      if (!_stopped && reset == _reset && _ownsCapture) _paused = false;
    } catch (error) {
      if (!_stopped && reset == _reset) _failed(error);
    }
  }

  Future<void> stop() {
    _stopped = true;
    return _release();
  }

  /// Finish on-device dictation, including the last words before the user stopped.
  Future<String> finish() async {
    _stopped = true;
    await _release(finalize: true);
    if (_failure case final error?) throw error;
    return _sentences.join(' ');
  }

  Future<void> _release({bool finalize = false}) async {
    final releasing = _releasing ??= _releaseCapture(finalize);
    try {
      await releasing;
    } catch (_) {
      if (identical(_releasing, releasing)) _releasing = null;
      rethrow;
    }
  }

  Future<void> _releaseCapture(bool finalize) async {
    if (_proving) {
      _proving = false;
      _trial?.dropped();
    }
    final frames = _frames;
    final events = _events;
    final resets = _resets;
    _frames = null;
    _events = null;
    _resets = null;
    try {
      if (identical(_pcmOwner[_pcm], this)) {
        await _pcm.stop();
        if (identical(_pcmOwner[_pcm], this)) _pcmOwner[_pcm] = null;
      }
    } finally {
      await frames?.cancel();
      await resets?.cancel();
      try {
        if (identical(_asrOwner[_asr], this)) {
          await _asr.stop(finalize: finalize);
          if (identical(_asrOwner[_asr], this)) _asrOwner[_asr] = null;
        }
      } finally {
        await events?.cancel();
      }
    }
  }
}

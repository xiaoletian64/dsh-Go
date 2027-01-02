import 'dart:async';

import 'package:dsh_app/state/voice_settings.dart';
import 'package:dsh_app/ui/chat/voice/voice_bridge.dart';
import 'package:dsh_app/ui/chat/voice/voice_controller.dart';
import 'package:dsh_app/voice/live_words.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/composer_fakes.dart';

class _Words implements LiveWords {
  void Function(String)? heard;
  Future<String> finalText = Future.value('你好 世界');
  bool started = false;
  bool stopped = false;

  @override
  Future<void> start() async => started = true;

  @override
  Future<String> finish() async {
    stopped = true;
    return finalText;
  }

  @override
  Future<void> stop() async => stopped = true;

  @override
  Object? get failure => null;
}

void main() {
  late FakeVoiceBridge bridge;
  late VoiceInputController voice;
  late TextEditingController draft;
  late _Words words;
  late Object owner;
  late List<VoiceMessage> messages;
  Completer<void>? lookup;
  var ready = true;
  var cloudRequests = 0;

  setUp(() {
    bridge = FakeVoiceBridge(caps: const VoiceCapabilities(recognizer: false, recorder: true));
    words = _Words();
    messages = [];
    owner = Object();
    draft = TextEditingController();
    lookup = null;
    ready = true;
    cloudRequests = 0;
    voice = VoiceInputController(
      input: draft,
      bridge: bridge,
      client: () => null,
      inputOwner: () => owner,
      mode: () async => VoiceMode.deepseek,
      offlineDictation: () => true,
      liveWords: (onWords) async {
        words.heard = onWords;
        await lookup?.future;
        return ready ? words : null;
      },
      cloud: (_) async {
        cloudRequests++;
        return null;
      },
      observeLifecycle: false,
    )..onMessage = messages.add;
  });

  tearDown(() {
    voice.dispose();
    draft.dispose();
    expect(cloudRequests, 0);
  });

  testWidgets('a recorder alone supports offline dictation, including hold-to-talk without auto-send', (tester) async {
    await voice.refresh();
    expect(voice.available, isTrue);
    await voice.start(hold: true);
    expect(voice.engine, VoiceEngine.offline);
    expect(voice.phase, VoicePhase.listening);
    words.heard!('你');
    expect(draft.text, '你');
    var sent = false;
    await voice.releaseHold(onFinal: () => sent = true);
    expect(sent, isFalse);
    expect(draft.text, '你好 世界');
    expect(voice.active, isFalse);
    expect(messages, isEmpty);
    expect(words.stopped, isTrue);
    expect(bridge.calls, contains('stop'));
  });

  testWidgets('a missing model leaves the draft and preferred recognizer alone', (tester) async {
    ready = false;
    draft.text = '保留';
    await voice.start();
    expect(voice.active, isFalse);
    expect(bridge.calls, ['permission']);
    expect(draft.text, '保留');
    expect(messages.single.change, isTrue);
  });

  testWidgets('releasing during model lookup cannot open the decoder or the mic later', (tester) async {
    final pending = lookup = Completer<void>();
    final starting = voice.start(hold: true);
    await tester.pump();
    expect(words.heard, isNotNull);
    await voice.releaseHold();
    pending.complete();
    await starting;
    expect(voice.active, isFalse);
    expect(words.started, isFalse);
    expect(bridge.calls, ['permission', 'cancel']);
  });

  testWidgets('a failed offline flush restores the draft without retrying another recognizer', (tester) async {
    final pending = Completer<String>();
    words.finalText = pending.future;
    draft.text = '保留';
    await voice.start();
    words.heard!('未完成');
    final done = voice.stop();
    await tester.pump();
    pending.completeError(StateError('decoder stopped'));
    await done;
    expect(draft.text, '保留');
    expect(messages.single.change, isTrue);
    expect(voice.active, isFalse);
  });

  testWidgets('cancelling local words restores selection and ignores late words', (tester) async {
    draft.value = const TextEditingValue(text: 'ABC', selection: TextSelection(baseOffset: 1, extentOffset: 2));
    final before = draft.value;
    await voice.start();
    words.heard!('字');
    expect(draft.text, 'A字C');
    await voice.cancel();
    words.heard!('晚到');
    expect(draft.value, before);
    expect(words.stopped, isTrue);
  });

  testWidgets('a final arriving after the draft owner changed cannot enter the next host', (tester) async {
    final pending = Completer<String>();
    words.finalText = pending.future;
    await voice.start();
    words.heard!('开始');
    final done = voice.stop();
    await tester.pump();
    owner = Object();
    pending.complete('不要写入');
    await done;
    expect(draft.text, isEmpty);
    expect(voice.active, isFalse);
  });
}

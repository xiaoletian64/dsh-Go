import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_app/companion/companion_voice_source.dart';
import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/speech/deepseek_speech.dart';
import 'package:dsh_app/speech/read_aloud.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_settings.dart';
import 'package:dsh_app/ui/chat/widgets/assistant_message.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';
import '../chat/support/sample_chat.dart';
import 'speech_fakes.dart';

class _Reader extends SpeechVoiceSettingsController {
  @override
  CompanionVoiceSettings build() => defaults;

  @override
  Future<CompanionVoiceSettings> ready() async => defaults;
}

class _Stream extends FakeDeepSeek {
  final pcm = StreamController<Uint8List>();

  @override
  Stream<Uint8List> synthesize(String text, {String voice = 'stella'}) {
    asked.add(text);
    pcm.add(Uint8List.fromList([1, 2]));
    return pcm.stream;
  }
}

void main() {
  testWidgets('one tap on a long reply starts one online reading and streams each sentence once', (tester) async {
    final original = debugDesktop;
    debugDesktop = false;
    addTearDown(() => debugDesktop = original);
    usePhoneView(tester);
    final audio = FakeAudio();
    final voice = FakeDeepSeek();
    final stages = <String>[];
    const channel = MethodChannel('dsh/diagnostics');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'recordVoiceStage') stages.add((call.arguments as Map)['stage'] as String);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final text = [for (var i = 0; i < 8; i++) '第$i句测试分段朗读的顺序和次数。'].join();
    await tester.pumpWidget(
      testApp(
        Scaffold(body: AssistantMessage(item: assistant(1, text), showActions: true)),
        overrides: [
          speechVoiceSettingsProvider.overrideWith(_Reader.new),
          speechAudioProvider.overrideWithValue(audio),
          deepSeekSpeechProvider.overrideWithValue(() async => voice),
          deepSeekSpeechGapProvider.overrideWithValue(() => DeepSeekSpeechFailure.noCredential),
        ],
      ),
    );
    await tester.tap(find.byKey(const ValueKey('reply-read-aloud')));
    await pumpFrames(tester);
    final stream = audio.written.keys.single;
    await tester.pump(const Duration(seconds: 3));
    audio.emit(PlayEvent(stream, PlayPhase.start));
    await pumpFrames(tester);
    expect(voice.asked.length, greaterThan(1));
    expect(voice.asked.join(), text);
    expect(audio.written[stream], text.codeUnits.expand((unit) => [unit & 255, unit >> 8]).toList());
    expect(stages.where((stage) => stage == 'synthesis_requested'), hasLength(1));
    expect(stages.where((stage) => stage == 'playback_started'), hasLength(1));
    audio.emit(PlayEvent(stream, PlayPhase.done));
    await pumpFrames(tester);
  });

  testWidgets('reply actions pause only the current reading and resume its original stream on a narrow phone', (
    tester,
  ) async {
    final original = debugDesktop;
    debugDesktop = false;
    addTearDown(() => debugDesktop = original);
    usePhoneView(tester);
    final audio = FakeAudio();
    final voices = <_Stream>[];
    final first = assistant(1, '第一条回复。');
    final second = assistant(2, '第二条回复。');
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: SizedBox(
            width: 220,
            child: Column(
              children: [
                for (final item in [first, second])
                  AssistantMessage(
                    item: item,
                    showActions: true,
                    onBranch: () {},
                    onRegenerate: () {},
                    footnote: const Text('笔记'),
                  ),
              ],
            ),
          ),
        ),
        overrides: [
          speechVoiceSettingsProvider.overrideWith(_Reader.new),
          speechAudioProvider.overrideWithValue(audio),
          deepSeekSpeechProvider.overrideWithValue(() async {
            final voice = _Stream();
            voices.add(voice);
            return voice;
          }),
          deepSeekSpeechGapProvider.overrideWithValue(() => DeepSeekSpeechFailure.noCredential),
        ],
      ),
    );
    final rows = find.byType(AssistantMessage);
    final provider = ProviderScope.containerOf(tester.element(rows.first));
    final controller = provider.read(readAloudProvider.notifier);
    final speak = find.byKey(const ValueKey('reply-read-aloud'));
    final pause = find.byKey(const ValueKey('reply-pause-reading'));
    await tester.tap(speak.first);
    await pumpFrames(tester, 2);
    expect(pause, findsNothing);
    final stream = audio.written.keys.single;
    audio.emit(PlayEvent(stream, PlayPhase.start));
    await pumpFrames(tester, 2);
    expect(find.byIcon(AppIcons.pause), findsOneWidget);
    await tester.tap(pause);
    await pumpFrames(tester, 2);
    expect(provider.read(readAloudProvider).phase, ReadAloudPhase.paused);
    expect(find.byIcon(AppIcons.play), findsOneWidget);
    voices.single.pcm.add(Uint8List.fromList([3, 4]));
    audio.emit(PlayEvent(stream, PlayPhase.start));
    controller.togglePause(second.key);
    await pumpFrames(tester, 2);
    expect(audio.written[stream], [1, 2]);
    await tester.tap(pause);
    await pumpFrames(tester, 2);
    expect(audio.written[stream], [1, 2, 3, 4]);
    expect(voices.single.asked, ['第一条回复。']);
    await tester.tap(pause);
    await pumpFrames(tester, 2);
    await tester.tap(speak.last);
    await pumpFrames(tester, 2);
    expect(voices.first.pcm.hasListener, isFalse);
    expect(voices.last.asked, ['第二条回复。']);
    final next = audio.written.keys.last;
    audio.emit(PlayEvent(next, PlayPhase.start));
    await pumpFrames(tester, 2);
    controller.togglePause(first.key);
    expect(provider.read(readAloudProvider).phaseOf(second.key), ReadAloudPhase.playing);
    await tester.tap(pause);
    await pumpFrames(tester, 2);
    await tester.tap(speak.last);
    await pumpFrames(tester, 2);
    expect(voices.last.pcm.hasListener, isFalse);
    expect(provider.read(readAloudProvider).id, isNull);
    expect(pause, findsNothing);
    expect(audio.calls.where((c) => c == 'stop'), hasLength(2));
    expect(tester.takeException(), isNull);
  });
}

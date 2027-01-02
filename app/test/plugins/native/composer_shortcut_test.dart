import 'dart:async';

import 'package:dsh_app/plugins/native/native_model.dart';
import 'package:dsh_app/plugins/native/native_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/usage_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_app/ui/chat/mention/mention_text_controller.dart';
import 'package:dsh_app/ui/chat/usage_sheet.dart';
import 'package:dsh_app/ui/chat/voice/voice_bridge.dart';
import 'package:dsh_app/ui/chat/voice/voice_controller.dart';
import 'package:dsh_app/ui/chat/voice/voice_widgets.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/plugins/native/composer_capsules.dart';
import 'package:dsh_app/ui/plugins/native/composer_shortcut.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_app/ui_config/ui_config.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../chat/support/composer_fakes.dart';
import '../../chat/support/harness.dart';
import 'support.dart';

const _fill = UiQuickAction(label: '总结', action: UiSendAction('总结上面的对话'));
const _command = UiQuickAction(label: '压缩', action: UiCommandAction('compact'));
final _shortcut = find.byKey(const ValueKey('composer-shortcut'));
final _mic = find.byIcon(AppIcons.voice);

class _Rig {
  _Rig(this.tester) {
    usePhoneView(tester);
    addTearDown(input.dispose);
    addTearDown(voice.dispose);
  }
  final WidgetTester tester;
  final input = MentionTextController();
  final voiceBridge = FakeVoiceBridge();
  final bridge = FakeBridge(contributions([quickPlugin()]));
  final group = Object();
  late final voice = VoiceInputController(
    input: input,
    bridge: voiceBridge,
    client: () => null,
    modelReady: () => false,
    observeLifecycle: false,
  );
  var composer = FakeComposer();
  int usage = 0;
  int sent = 0;
  ProviderContainer get container => ProviderScope.containerOf(tester.element(find.byType(Composer)));

  Future<void> pump({
    List<UiQuickAction> quick = const [_fill, _command],
    double? fraction = .42,
    bool enabled = true,
  }) async {
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: withComposer(
            composer,
            Column(
              children: [
                const ComposerShortcutTile(),
                const Spacer(),
                ComposerCapsuleBar(sessionId: composer.sessionId, visible: true),
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: withRef(
                    (ref) => Composer(
                      controller: input,
                      voice: voice,
                      connected: true,
                      running: false,
                      groupId: group,
                      leading: AttachButton(onPressed: () {}),
                      onSend: () => sent++,
                      onStop: () {},
                      accessory: composerShortcut(
                        ref,
                        groupId: group,
                        sessionId: composer.sessionId,
                        contextFraction: fraction,
                        actionsEnabled: enabled,
                        onUsage: composer.sessionId == null ? null : () => usage++,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        overrides: nativeOverrides(bridge, quick: quick),
      ),
    );
    await pumpFrames(tester);
  }

  Future<void> choose(String label, {VoidCallback? beforeTap}) async {
    await tester.tap(find.byType(ComposerShortcutTile));
    await pumpFrames(tester);
    final option = find.text(label).last;
    await tester.ensureVisible(option);
    await pumpFrames(tester);
    beforeTap?.call();
    await tester.tap(option);
    await pumpFrames(tester);
  }
}

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('optional context shortcut sits left of voice, follows usage and releases the entire gap', (
    tester,
  ) async {
    final rig = _Rig(tester);
    await rig.pump();
    final width = tester.getSize(find.byType(TextField)).width;
    expect(_shortcut, findsNothing);
    await rig.choose('上下文用量');
    expect(find.text('42%'), findsOneWidget);
    expect(tester.getSemantics(_shortcut), isSemantics(label: '上下文用量 42%', isButton: true, hasTapAction: true));
    expect(tester.getRect(_shortcut).right, lessThan(tester.getRect(_mic).left));
    await tester.tap(_shortcut);
    expect(rig.usage, 1);
    expect(rig.sent, 0);
    await rig.pump(fraction: .003);
    expect(find.text('<1%'), findsOneWidget);
    await rig.pump(fraction: null);
    expect(_shortcut, findsNothing);
    expect(tester.getSize(find.byType(TextField)).width, width);
    await rig.pump();
    await rig.choose('不显示');
    expect(_shortcut, findsNothing);
    expect(tester.getSize(find.byType(TextField)).width, width);
  });

  testWidgets('ui.json selection follows the same action after reorder and never sends or falls through', (
    tester,
  ) async {
    final rig = _Rig(tester);
    await rig.pump();
    await rig.choose('总结');
    expect(find.byType(ComposerCapsule), findsNWidgets(4));
    await rig.pump(quick: [_command, _fill]);
    await tester.tap(_shortcut);
    expect(rig.composer.inserted, ['总结上面的对话']);
    expect(rig.sent, 0);
    await rig.pump(
      quick: [const UiQuickAction(label: '总结', action: UiCommandAction('compact'))],
    );
    expect(_shortcut, findsNothing);
    expect(find.text('已选按钮暂不可用'), findsOneWidget);
    await rig.pump();
    await rig.choose('压缩');
    expect(_shortcut, findsOneWidget);
    rig.composer = FakeComposer(sessionId: null);
    await rig.pump();
    expect(_shortcut, findsNothing);
    expect(rig.bridge.invocations, isEmpty);
  });

  testWidgets('native shortcut shares busy state with its capsule, uses the active session and obeys opt-out', (
    tester,
  ) async {
    final rig = _Rig(tester);
    final result = Completer<DshGoInvokeResult>();
    rig.bridge.answer = (_) => result.future;
    await rig.pump();
    await rig.choose('译成英文');
    rig.composer = FakeComposer(sessionId: 's2', draft: 'private');
    await rig.pump();
    await tester.tap(_shortcut);
    await tester.pump();
    final call = rig.bridge.invocations.single;
    expect((call.pkg, call.id, call.surface), ('dsh-go-example-quick', 'translate', 'composer.actions'));
    expect(call.scope, const DshGoScope(sessionId: 's2'));
    expect(call.draft, isNull);
    expect(find.byKey(const ValueKey('capsule-ring')), findsOneWidget);
    result.complete(const DshGoInvokeResult());
    await pumpFrames(tester);
    await rig.container
        .read(nativeSurfacePrefsProvider.notifier)
        .set(HostRef.local, 'dsh-go-example-quick', NativeSurface.composerActions, false);
    await pumpFrames(tester);
    expect(_shortcut, findsNothing);
    expect(rig.bridge.invocations, hasLength(1));
  });

  testWidgets('the DSH chat restores the key and opens the current conversation usage sheet', (tester) async {
    final rig = _Rig(tester);
    await rig.pump();
    await rig.choose('上下文用量');
    await tester.pumpWidget(const SizedBox.shrink());
    final chat = ChatHarness(
      session: 'other',
      usage: const {'other': SessionUsage(contextWindow: 100, projectedTokens: 27)},
      extra: nativeOverrides(rig.bridge, quick: [_fill]),
    );
    await tester.pumpWidget(testApp(const ChatScreen(), overrides: chat.overrides));
    await pumpFrames(tester);
    expect(find.descendant(of: _shortcut, matching: find.text('27%')), findsOneWidget);
    await tester.tap(_shortcut);
    await pumpFrames(tester);
    expect(tester.widget<UsageSheet>(find.byType(UsageSheet)).sessionId, 'other');
    expect(chat.controllers['other']!.sent, isEmpty);
  });

  testWidgets('the DSH command shortcut runs once in the open session and keeps the draft', (tester) async {
    final rig = _Rig(tester);
    await rig.pump();
    await rig.choose('压缩');
    await tester.pumpWidget(const SizedBox.shrink());
    final chat = ChatHarness(
      session: 'other',
      extra: nativeOverrides(rig.bridge, quick: [_command]),
    );
    await tester.pumpWidget(testApp(const ChatScreen(), overrides: chat.overrides));
    await pumpFrames(tester);
    final field = find.descendant(of: find.byType(Composer), matching: find.byType(TextField));
    await tester.enterText(field, 'keep this draft');
    await pumpFrames(tester);
    await tester.tap(_shortcut);
    await pumpFrames(tester);
    expect(chat.controllers['other']!.commandLines, ['/compact']);
    expect(tester.widget<TextField>(field).controller!.text, 'keep this draft');
    expect(chat.controllers['other']!.sent, isEmpty);
  });

  testWidgets('host switch isolates the selection, including a picker still open for the last host', (tester) async {
    final rig = _Rig(tester);
    await rig.pump();
    await rig.choose('打招呼');
    final hosts = rig.container.read(activeHostProvider.notifier);
    await rig.choose('总结', beforeTap: () => hosts.select(const HostRef.ssh('other')));
    expect(_shortcut, findsNothing);
    hosts.select(HostRef.local);
    await pumpFrames(tester);
    await tester.tap(_shortcut);
    expect(rig.composer.inserted, ['你好']);
    expect(rig.bridge.invocations, isEmpty);
    await rig.pump(enabled: false);
    expect(_shortcut, findsNothing);
  });

  testWidgets('narrow and landscape composers keep the mic, replacing the key while dictating', (tester) async {
    final rig = _Rig(tester);
    await rig.pump();
    await rig.choose('上下文用量');
    for (final size in [const Size(320, 640), const Size(690, 320)]) {
      tester.view.physicalSize = size * tester.view.devicePixelRatio;
      await pumpFrames(tester);
      expect(tester.getRect(find.byType(TextField)).right, lessThanOrEqualTo(tester.getRect(_shortcut).left));
      expect(tester.getRect(_shortcut).right, lessThan(tester.getRect(_mic).left));
      expect(tester.takeException(), isNull);
    }
    await tester.tap(_mic);
    await pumpFrames(tester);
    expect(find.byType(VoiceWaveform), findsOneWidget);
    expect(_shortcut, findsNothing);
    rig.voiceBridge.emit(const VoiceFinal('测试'));
    await pumpFrames(tester);
    expect(_shortcut, findsOneWidget);
    expect(rig.input.text, '测试');
    expect(rig.sent, 0);
  });
}

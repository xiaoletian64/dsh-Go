// Production ChatScreen and its lent composer; only the bridge transport is
// scripted. A plugin answer belongs to the conversation where the tap began.
import 'dart:async';

import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_app/ui/plugins/native/native_taps.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../chat/support/harness.dart';
import 'support.dart';

DshGoInvokeResult _insert() => DshGoInvokeResult.fromJson({
  'v': 1,
  'effects': [
    {'type': 'insert', 'text': 'plugin result'},
  ],
});

String _draft(WidgetTester tester) => tester.widget<TextField>(find.byType(TextField).first).controller!.text;

Future<ProviderContainer> _mount(WidgetTester tester, FakeBridge bridge, String? session) async {
  usePhoneView(tester);
  final chat = ChatHarness(session: session);
  await tester.pumpWidget(
    testApp(
      const ChatScreen(),
      overrides: [
        ...chat.overrides,
        ...nativeOverrides(bridge, clock: () => DateTime(2026, 10, 28)),
      ],
    ),
  );
  await pumpFrames(tester);
  return ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
}

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final (from, to) in <(String?, String?)>[('s1', 's1'), ('s1', 's2'), ('s1', null), (null, 's2')]) {
    testWidgets('immediate answer $from -> $to only writes its original composer owner', (tester) async {
      final pending = Completer<DshGoInvokeResult>();
      final bridge = FakeBridge(contributions([quickPlugin()]))..answer = (_) => pending.future;
      final container = await _mount(tester, bridge, from);
      await tester.enterText(find.byType(TextField).first, 'source draft');
      await tester.tap(find.text('译成英文'));
      await pumpFrames(tester, 2);
      expect(bridge.invocations, hasLength(1));
      expect(bridge.invocations.single.scope.sessionId, from);
      if (from != to) {
        container.read(currentSessionProvider.notifier).select(to);
        await pumpFrames(tester, 2);
        await tester.enterText(find.byType(TextField).first, 'target draft');
      }
      pending.complete(_insert());
      await pumpFrames(tester, 2);
      if (from == to) {
        expect(_draft(tester), contains('plugin result'));
      } else {
        expect(_draft(tester), 'target draft');
        container.read(currentSessionProvider.notifier).select(from);
        await pumpFrames(tester, 2);
        expect(_draft(tester), 'source draft');
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('late consent to s1 slash must not capture or replace the s2 draft', (tester) async {
    final pending = Completer<DshGoInvokeResult>();
    final plug = quickPlugin(wants: ['draft']);
    (plug['contributes'] as Map)['composer.commands'] = [
      {
        'id': 'revise',
        'name': 'revise',
        'label': 'Revise',
        'description': 'Revise a draft',
        'ready': true,
        'takesInput': true,
        'hint': '<arg>',
      },
    ];
    final bridge = FakeBridge(contributions([plug]))
      ..features = ['draft.replace']
      ..answer = (_) => pending.future;
    final container = await _mount(tester, bridge, 's2');
    final field = find.byType(TextField).first;
    await tester.enterText(field, 'target draft');
    await pumpFrames(tester, 2);
    container.read(currentSessionProvider.notifier).select('s1');
    await pumpFrames(tester, 4);
    await tester.enterText(field, '/revise example');
    await pumpFrames(tester, 2);
    tester.widget<Composer>(find.byType(Composer).first).onSend();
    await pumpFrames(tester, 6);
    expect(find.text('允许'), findsOneWidget);
    expect(_draft(tester), isEmpty);
    container.read(currentSessionProvider.notifier).select('s2');
    await pumpFrames(tester, 4);
    expect(_draft(tester), 'target draft');
    await tester.tap(find.text('允许'));
    await pumpFrames(tester, 6);
    pending.complete(
      DshGoInvokeResult.fromJson({
        'v': 1,
        'effects': [
          {'type': 'replace', 'text': 'replacement for s1'},
        ],
      }),
    );
    await pumpFrames(tester, 4);
    expect(_draft(tester), 'target draft');
    expect(bridge.invocations, isEmpty);
  });

  for (final effect in ['replace', 'insert']) {
    testWidgets('a late $effect from a covered chat preserves the newer shared draft', (tester) async {
      final pending = Completer<DshGoInvokeResult>();
      final source = quickPlugin(wants: ['draft']);
      final bridge = FakeBridge(contributions([source]))
        ..features = ['draft.replace']
        ..answer = (_) => pending.future;
      final container = await _mount(tester, bridge, 's1');
      final field = find.byType(TextField).first;
      await tester.enterText(field, 'original');
      await tester.tap(find.text('译成英文'));
      await pumpFrames(tester);
      await tester.tap(find.text('允许'));
      await pumpFrames(tester);
      expect(bridge.invocations.single.draft, 'original');
      final nav = Navigator.of(tester.element(find.byType(ChatScreen)));
      unawaited(
        nav.push(MaterialPageRoute<void>(builder: (_) => ChatScreen(back: (label: 'companion', onTap: nav.maybePop)))),
      );
      await pumpFrames(tester, 16);
      expect(_draft(tester), 'original');
      await tester.enterText(field, 'new text on top');
      await pumpFrames(tester, 2);
      String? stored() => container.read(draftStoreProvider).drafts['s1']?.text;
      expect(stored(), 'new text on top');
      pending.complete(
        DshGoInvokeResult.fromJson({
          'v': 1,
          'effects': [
            {'type': effect, 'text': 'late replacement'},
          ],
        }),
      );
      await pumpFrames(tester, 5);
      expect(stored(), 'new text on top');
      nav.pop();
      await pumpFrames(tester, 16);
      expect(_draft(tester), 'new text on top');
    });
  }

  testWidgets('returning to the same session does not revive an earlier strip tap', (tester) async {
    final pending = Completer<DshGoInvokeResult>();
    final strip = plugin(
      'strip',
      strip: [
        {'id': 'line', 'text': 'Insert a summary', 'live': false, 'tappable': true},
      ],
    );
    final bridge = FakeBridge(contributions([strip]))..answer = (_) => pending.future;
    final container = await _mount(tester, bridge, 's1');
    await tester.enterText(find.byType(TextField).first, 'original');
    await tester.tap(find.text('Insert a summary'));
    await pumpFrames(tester, 2);
    expect(bridge.invocations.single.scope.sessionId, 's1');
    for (final id in ['s2', 's1']) {
      container.read(currentSessionProvider.notifier).select(id);
      await pumpFrames(tester, 3);
    }
    pending.complete(_insert());
    await pumpFrames(tester, 4);
    expect(_draft(tester), 'original');
  });

  testWidgets('returning to an editor preserves an equal-count change of attached files', (tester) async {
    final bridge = FakeBridge(contributions([quickPlugin()]));
    final container = await _mount(tester, bridge, 's1');
    final editor = tester.element(find.byType(Composer));
    final host = NativeComposerScope.of(editor)!.host as NativeAttachmentComposerHost;
    host.attach([DraftAttachment.sniff('first.png', tinyPng)]);
    await pumpFrames(tester);
    final store = container.read(draftStoreProvider.notifier);
    expect(container.read(draftStoreProvider).drafts['s1']!.attachments, hasLength(1));

    final nav = Navigator.of(editor);
    unawaited(nav.push(MaterialPageRoute<void>(builder: (_) => const Scaffold())));
    await pumpFrames(tester, 12);
    final replacement = DraftAttachment.sniff('second.png', tinyPng);
    store.save('s1', '', [replacement]);
    nav.pop();
    await pumpFrames(tester, 14);
    await tester.enterText(find.byType(TextField).first, 'still here');
    expect(container.read(draftStoreProvider).drafts['s1']!.attachments.single, same(replacement));
  });

  for (final deferred in [false, true]) {
    for (final edit in [false, true]) {
      testWidgets('replace only rewrites the supplied draft (deferred: $deferred, edit: $edit)', (tester) async {
        final pending = Completer<DshGoInvokeResult>();
        final bridge = FakeBridge(contributions([quickPlugin(wants: ['draft'])]))
          ..features = ['draft.replace']
          ..answer = (_) => pending.future;
        await _mount(tester, bridge, 's1');
        final field = find.byType(TextField).first;
        await tester.enterText(field, 'original');
        await tester.tap(find.text('译成英文'));
        await pumpFrames(tester);
        await tester.tap(find.text('允许'));
        await pumpFrames(tester);
        expect(bridge.invocations.single.draft, 'original');
        if (edit) await tester.enterText(field, 'original + more');
        const replacement = '  revised\ntext ✨  ';
        final effects = [
          {'type': 'replace', 'text': replacement},
        ];
        pending.complete(DshGoInvokeResult.fromJson({
          'v': 1,
          'effects': deferred ? [] : effects,
          if (deferred) 'pending': {'id': 'p1', 'timeoutMs': 30000},
        }));
        await pumpFrames(tester, 2);
        if (deferred) {
          bridge.socket.push({'t': 'done', 'pending': 'p1', 'effects': effects});
          await pumpFrames(tester, 2);
        }
        expect(_draft(tester), edit ? 'original + more' : replacement);
        if (!edit) {
          final value = tester.widget<TextField>(field).controller!.value;
          expect(value.selection, TextSelection.collapsed(offset: replacement.length));
        }
      });
    }
  }

  testWidgets('a plugin without draft access cannot replace the input', (tester) async {
    final bridge = FakeBridge(contributions([quickPlugin()]))
      ..features = ['draft.replace']
      ..answer = (_) => DshGoInvokeResult.fromJson({
        'v': 1,
        'effects': [
          {'replace': 'unrequested rewrite'},
        ],
      });
    await _mount(tester, bridge, 's1');
    await tester.enterText(find.byType(TextField).first, 'keep me');
    await tester.tap(find.text('译成英文'));
    await pumpFrames(tester);
    expect(bridge.invocations.single.draft, isNull);
    expect(_draft(tester), 'keep me');
  });

  testWidgets('a deferred answer cannot write into a later conversation', (tester) async {
    final bridge = FakeBridge(contributions([quickPlugin()]))
      ..answer = (_) => DshGoInvokeResult.fromJson({
        'v': 1,
        'effects': [],
        'pending': {'id': 'p1', 'label': 'working', 'timeoutMs': 30000},
      });
    final container = await _mount(tester, bridge, 's1');
    await tester.tap(find.text('译成英文'));
    await pumpFrames(tester, 2);
    expect(bridge.invocations, hasLength(1));
    container.read(currentSessionProvider.notifier).select('s2');
    await pumpFrames(tester, 2);
    await tester.enterText(find.byType(TextField).first, 'target draft');
    bridge.socket.push({
      't': 'done',
      'pending': 'p1',
      'effects': [
        {'type': 'insert', 'text': 'plugin result'},
      ],
    });
    await pumpFrames(tester, 2);
    expect(_draft(tester), 'target draft');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a static effect chain retires after its awaited copy crosses a conversation switch', (tester) async {
    final copied = Completer<Object?>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') return copied.future;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final bridge = FakeBridge(
      contributions([
        plugin(
          'static-owner',
          composer: [
            {
              'id': 'copy-insert',
              'label': '复制再插入',
              'effect': [
                {'type': 'copy', 'text': 'copied'},
                {'type': 'insert', 'text': 'plugin result'},
              ],
            },
          ],
        ),
      ]),
    );
    final container = await _mount(tester, bridge, 's1');
    await tester.tap(find.text('复制再插入'));
    await pumpFrames(tester, 2);
    container.read(currentSessionProvider.notifier).select('s2');
    await pumpFrames(tester, 2);
    await tester.enterText(find.byType(TextField).first, 'target draft');
    copied.complete(null);
    await pumpFrames(tester, 2);
    expect(_draft(tester), 'target draft');
    expect(bridge.invocations, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final frameBetween in [false, true]) {
    testWidgets('leaving and returning retires the tap, frameBetween=$frameBetween', (tester) async {
      final pending = Completer<DshGoInvokeResult>();
      final bridge = FakeBridge(contributions([quickPlugin()]))..answer = (_) => pending.future;
      final container = await _mount(tester, bridge, 's1');
      await tester.enterText(find.byType(TextField).first, 'source draft');
      await tester.tap(find.text('译成英文'));
      await pumpFrames(tester, 2);
      expect(bridge.invocations, hasLength(1));
      container.read(currentSessionProvider.notifier).select('s2');
      if (frameBetween) await pumpFrames(tester, 2);
      container.read(currentSessionProvider.notifier).select('s1');
      await pumpFrames(tester, 2);
      expect(_draft(tester), 'source draft');
      pending.complete(_insert());
      await pumpFrames(tester, 2);
      expect(_draft(tester), 'source draft');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('typing within the same conversation does not retire an insert action', (tester) async {
    final pending = Completer<DshGoInvokeResult>();
    final bridge = FakeBridge(contributions([quickPlugin()]))..answer = (_) => pending.future;
    await _mount(tester, bridge, 's1');
    await tester.tap(find.text('译成英文'));
    await pumpFrames(tester, 2);
    await tester.enterText(find.byType(TextField).first, 'new typing');
    pending.complete(_insert());
    await pumpFrames(tester, 2);
    expect(_draft(tester), 'new typing plugin result ');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a capsule rendered for the previous session cannot dispatch before the next frame', (tester) async {
    final bridge = FakeBridge(contributions([quickPlugin()]))..answer = (_) => _insert();
    final container = await _mount(tester, bridge, 's1');
    container.read(currentSessionProvider.notifier).select('s2');
    // No frame has rebuilt the capsule closure; it still carries scope s1.
    await tester.tap(find.text('译成英文'));
    await pumpFrames(tester, 2);
    expect(bridge.invocations, isEmpty);
    expect(_draft(tester), isEmpty);
    expect(tester.takeException(), isNull);
  });
}

// The context's ring on the composer's ＋ key (no room of its own, the two
// end keys still match), and 接着说 in the send menu.

import 'package:dsh_app/state/chat_state.dart' show SendMode;
import 'package:dsh_app/state/usage_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/chat/widgets/context_ring.dart';
import 'package:dsh_app/ui/chat/widgets/send_mode.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

void main() {
  setUpAll(loadTestFonts);

  testWidgets('the ring takes no room and is read out with the key', (tester) async {
    usePhoneView(tester);
    final semantics = tester.ensureSemantics();
    Widget composer(double? fraction) => testApp(
      Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: Composer(
            controller: TextEditingController(),
            connected: true,
            running: false,
            onSend: () {},
            onStop: () {},
            leading: AttachButton(onPressed: () {}, contextFraction: fraction),
          ),
        ),
      ),
    );
    await tester.pumpWidget(composer(null));
    await tester.pumpAndSettle();
    final field = tester.getRect(find.byType(TextField));
    await tester.pumpWidget(composer(0.34));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(TextField)), field);
    expect(tester.getSize(find.byType(ContextRing)), const Size(36, 36));
    expect(tester.getSemantics(find.bySemanticsLabel(RegExp('^添加图片或文件'))).value, '上下文已用 34%');
    semantics.dispose();
  });

  testWidgets('a new projection moves the ring of an already open chat', (tester) async {
    usePhoneView(tester);
    mockClipboard(tester);
    final harness = ChatHarness(
      session: 's1',
      usage: const {'s1': SessionUsage(pressureTokens: 230, contextWindow: 1000)},
    );
    await tester.pumpWidget(testApp(const ChatScreen(), overrides: harness.overrides));
    await pumpFrames(tester);
    final ring = find.byType(ContextRing);
    expect(tester.widget<ContextRing>(ring).fraction, .23);
    final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
    final usage = container.read(sessionUsageProvider('s1').notifier) as FakeUsage;
    usage.updateUsage(const SessionUsage(pressureTokens: 230, projectedTokens: 740, contextWindow: 1000));
    await pumpFrames(tester);
    expect(tester.widget<ContextRing>(ring).fraction, .74);
    expect(tester.getSemantics(find.bySemanticsLabel(RegExp('^添加图片或文件'))).value, '上下文已用 74%');
  });

  testWidgets('the send menu also offers to keep talking', (tester) async {
    usePhoneView(tester);
    final picked = <String>[];
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: SendModeToolbar(
            onPick: (mode) => picked.add(mode.name),
            modes: const {SendMode.queue},
            onDictate: () => picked.add('dictate'),
          ),
        ),
      ),
    );
    expect(find.text('插话'), findsNothing);
    await tester.tap(find.text('排队'));
    await tester.tap(find.text('接着说'));
    expect(picked, ['queue', 'dictate']);
  });
}

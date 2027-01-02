// Native window_manager events can arrive while Flutter still sees an
// inactive window. Exercise the real desktop ticker boundary without a host.
import 'package:dsh_app/desktop/window.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/adaptive/support.dart';
import 'support.dart';

class _Repeating extends StatefulWidget {
  const _Repeating();

  @override
  State<_Repeating> createState() => _RepeatingState();
}

class _RepeatingState extends State<_Repeating> with SingleTickerProviderStateMixin {
  late final AnimationController controller;
  int ticks = 0;

  @override
  void initState() {
    super.initState();
    controller = AnimationController(vsync: this, duration: const Duration(seconds: 1))
      ..addListener(() => ticks++)
      ..repeat();
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox();
}

void main() {
  setUpAll(loadDesktopFonts);
  final window = DesktopWindow.instance;
  tearDown(window.debugReset);

  for (final session in ['s1', 's2']) {
    testWidgets('the full 2x desktop stops scheduling animation frames when hidden ($session)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      freezeClocks();
      addTearDown(thawClocks);
      useDesktop(tester, const Size(1280, 720));
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(2560, 1440);
      await tester.pumpWidget(window.withTickerMode(desktopApp(overrides: desktopOverrides(session: session))));
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 250));
      }
      final chat = tester.element(find.byType(ChatScreen));
      if (session == 's2') tester.binding.debugAssertNoTransientCallbacks('The idle chat should settle.');
      window.onWindowEvent('hide');
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(tester.binding.transientCallbackCount, 0);
      expect(tester.binding.hasScheduledFrame, isFalse);
      window.onWindowEvent('show');
      await tester.pump();
      expect(tester.element(find.byType(ChatScreen)), same(chat));
      await tester.pumpWidget(const SizedBox());
    });
  }

  test('restoring a minimized window while it remains hidden does not resume animation', () {
    window.onWindowEvent('minimize');
    window.onWindowEvent('hide');
    window.onWindowEvent('restore');
    expect(window.visible.value, isFalse);
    window.onWindowEvent('show');
    expect(window.visible.value, isTrue);
  });

  for (final (hide, show) in [('hide', 'show'), ('minimize', 'restore'), ('minimize', 'maximize')]) {
    testWidgets('a desktop ticker pauses on $hide and resumes in place on $show', (tester) async {
      await tester.pumpWidget(window.withTickerMode(const _Repeating()));
      final animation = tester.state<_RepeatingState>(find.byType(_Repeating));
      window.onWindowEvent('blur');
      await tester.pump(const Duration(milliseconds: 15));
      expect(animation.ticks, greaterThan(0));
      window.onWindowEvent(hide);
      await tester.pump();
      final before = animation.ticks;
      await tester.pump(const Duration(seconds: 2));
      expect(animation.ticks, before);
      expect(tester.binding.transientCallbackCount, 0);
      window.onWindowEvent(show);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 15));
      expect(animation.ticks, greaterThan(before));
      await tester.pumpWidget(const SizedBox());
    });
  }
}

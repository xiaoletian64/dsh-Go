// Every notice of the app: glass, off the input, gone by itself, also with an action on it.

import 'package:dsh_app/ui/common/app_messenger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';

class _Input extends StatefulWidget {
  const _Input();

  @override
  State<_Input> createState() => _InputState();
}

class _InputState extends State<_Input> {
  @override
  void initState() {
    super.initState();
    NoticeClearance.add(context);
  }

  @override
  void dispose() {
    NoticeClearance.remove(context);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox(
    key: ValueKey('input'),
    height: 120,
    child: Material(child: TextField()),
  );
}

Future<BuildContext> _page(
  WidgetTester tester, {
  bool input = true,
  bool reader = false,
  Brightness brightness = Brightness.light,
}) async {
  usePhoneView(tester);
  late BuildContext page;
  await tester.pumpWidget(
    testApp(
      brightness: brightness,
      Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(accessibleNavigation: reader),
          child: AppMessenger(
            child: Scaffold(
              body: Column(
                children: [
                  Expanded(
                    child: Builder(
                      builder: (context) {
                        page = context;
                        return const Center(child: Text('对话内容'));
                      },
                    ),
                  ),
                  if (input) const _Input(),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
  return page;
}

void main() {
  testWidgets('a notice stands over the input, which stays usable', (tester) async {
    final page = await _page(tester);
    ScaffoldMessenger.of(page).showSnackBar(const SnackBar(content: Text('没听清，再说一次')));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.text('没听清，再说一次')).bottom,
      lessThan(tester.getRect(find.byKey(const ValueKey('input'))).top),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus, isTrue);
  });

  testWidgets('it stands over the highest of what it must not cover', (tester) async {
    usePhoneView(tester);
    late BuildContext page;
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: Column(
            children: [
              Expanded(
                child: Builder(
                  builder: (context) {
                    page = context;
                    return const SizedBox.expand();
                  },
                ),
              ),
              ClearOfNotices(child: TextButton(onPressed: () {}, child: const Text('参数'))),
              const _Input(),
            ],
          ),
        ),
      ),
    );
    ScaffoldMessenger.of(page).showSnackBar(const SnackBar(content: Text('先选一个模型')));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('先选一个模型')).bottom, lessThan(tester.getRect(find.byType(TextButton)).top));
  });

  testWidgets('an input under another page does not lift it', (tester) async {
    final page = await _page(tester);
    Navigator.of(page).push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('另一页'))));
    await tester.pumpAndSettle();
    expect(NoticeClearance.marginOf(tester.element(find.text('另一页'))), isNull);
  });

  testWidgets('it is as wide as its words and goes when tapped', (tester) async {
    final page = await _page(tester, input: false);
    ScaffoldMessenger.of(page).showSnackBar(const SnackBar(content: Text('已复制')));
    await tester.pumpAndSettle();
    final words = tester.getRect(find.text('已复制'));
    expect(words.center.dx, moreOrLessEquals(195, epsilon: 1));
    await tester.tap(find.text('已复制'));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  });

  for (final reader in [false, true]) {
    testWidgets('with an action it ${reader ? 'waits for a screen reader' : 'still goes by itself'}', (tester) async {
      final page = await _page(tester, reader: reader);
      var used = 0;
      ScaffoldMessenger.of(page).showSnackBar(
        SnackBar(
          content: const Text('已归档'),
          action: SnackBarAction(label: '撤销', onPressed: () => used++),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), reader ? findsOneWidget : findsNothing);
      if (!reader) return;
      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      expect(used, 1);
      expect(find.byType(SnackBar), findsNothing);
    });
  }

  for (final brightness in Brightness.values) {
    testWidgets('golden: ${brightness.name}', (tester) async {
      final page = await _page(tester, brightness: brightness);
      ScaffoldMessenger.of(page).showSnackBar(
        SnackBar(
          content: const Text('已归档「给设置页加深色模式」'),
          action: SnackBarAction(label: '撤销', onPressed: () {}),
        ),
      );
      await tester.pumpAndSettle();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/app_notice_${brightness.name}.png'));
    });
  }
}

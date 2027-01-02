import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart';
import 'package:dsh_app/ui/chat/render/markdown_body.dart';
import 'package:dsh_app/ui/chat/render/markdown_image.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

class _PreviewObserver extends NavigatorObserver {
  Route<dynamic>? latest;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => latest = route;
}

Widget _reply(String text, {String? baseDir, NavigatorObserver? observer}) => MaterialApp(
  navigatorObservers: [?observer],
  theme: buildLightTheme(),
  home: Scaffold(
    body: SizedBox(
      width: 160,
      child: MarkdownImageScope(
        sessionId: 'test',
        baseDir: baseDir,
        child: MarkdownBody(text: text),
      ),
    ),
  ),
);

Offset _glyph(WidgetTester tester, String label) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find.descendant(
      of: find.byType(MarkdownBody),
      matching: find.byWidgetPredicate((widget) => widget is RichText && widget.text.toPlainText().contains(label)),
    ),
  );
  final at = paragraph.text.toPlainText().indexOf(label);
  final box = paragraph.getBoxesForSelection(TextSelection(baseOffset: at, extentOffset: at + 1)).first;
  return paragraph.localToGlobal(box.toRect().center);
}

Future<TestGesture> _hover(WidgetTester tester, String label) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer(location: const Offset(350, 300));
  await mouse.moveTo(_glyph(tester, label));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
  return mouse;
}

void main() {
  setUp(() {
    final wasDesktop = debugDesktop;
    debugDesktop = true;
    addTearDown(() => debugDesktop = wasDesktop);
  });

  testWidgets('Windows reply shows a full path on hover, leaving wrapped link text selectable', (tester) async {
    const label = '文档 A 是一个很长的链接标题，应该自然换行';
    await tester.pumpWidget(_reply('开头 [$label](/d:/demo/docs/report/doc-a.md) 结尾'));
    final paragraph = find.text('开头 $label 结尾', findRichText: true);
    expect(paragraph, findsOneWidget);
    final before = tester.getSize(paragraph);
    final mouse = await _hover(tester, label);
    expect(find.text(r'd:\demo\docs\report\doc-a.md'), findsOneWidget);
    expect(tester.getSize(paragraph), before);
    await mouse.moveTo(const Offset(350, 300));
    await tester.pumpAndSettle();
    expect(find.text(r'd:\demo\docs\report\doc-a.md'), findsNothing);
    await mouse.removePointer();
  });

  testWidgets('a Codex drive link sends the same file to preview as its hover hint', (tester) async {
    final observer = _PreviewObserver();
    await tester.pumpWidget(_reply('[页面](/d:/demo/网页%201.html#preview)', observer: observer));
    final mouse = await _hover(tester, '页面');
    expect(find.text(r'd:\demo\网页 1.html'), findsOneWidget);
    await mouse.down(_glyph(tester, '页面'));
    await mouse.up();
    final route = observer.latest! as MaterialPageRoute<void>;
    final page = route.builder(tester.element(find.byType(MarkdownBody))) as ArtifactPreviewPage;
    expect(page.artifact.path, 'd:/demo/网页 1.html');
    await mouse.removePointer();
  });

  testWidgets('a cached Markdown link never shows the previous document folder', (tester) async {
    final theme = buildLightTheme();
    Widget preview(String folder) => MaterialApp(
      theme: theme,
      home: Scaffold(
        body: MarkdownImageScope(
          sessionId: 's',
          baseDir: folder,
          child: const MarkdownBody(text: '[图](images/chart.png)'),
        ),
      ),
    );
    await tester.pumpWidget(preview('/work/old'));
    final mouse = await _hover(tester, '图');
    expect(find.text('/work/old/images/chart.png'), findsOneWidget);
    await tester.pumpWidget(preview('/work/new'));
    await tester.pumpAndSettle();
    expect(find.text('/work/old/images/chart.png'), findsNothing);
    await mouse.moveTo(const Offset(350, 300));
    await mouse.moveTo(_glyph(tester, '图'));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('/work/new/images/chart.png'), findsOneWidget);
    await mouse.removePointer();
  });

  testWidgets('web targets keep queries and fragments, and disappear with the reply', (tester) async {
    const url = 'https://example.org/a?q=1#part';
    await tester.pumpWidget(_reply('[**网站**]($url)'));
    final mouse = await _hover(tester, '网站');
    expect(find.text(url), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await mouse.removePointer();
    expect(tester.takeException(), isNull);
  });

  testWidgets('inline code link resolves the current relative path only on desktop', (tester) async {
    const source = '[`readme.md`](docs/readme.md)';
    final observer = _PreviewObserver();
    await tester.pumpWidget(_reply(source, baseDir: '/work/project', observer: observer));
    final mouse = await _hover(tester, 'readme.md');
    expect(find.text('/work/project/docs/readme.md'), findsOneWidget);
    await mouse.down(_glyph(tester, 'readme.md'));
    await mouse.up();
    final route = observer.latest! as MaterialPageRoute<void>;
    final page = route.builder(tester.element(find.byType(MarkdownBody))) as ArtifactPreviewPage;
    expect(page.artifact.path, '/work/project/docs/readme.md');
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
    debugDesktop = false;
    await tester.pumpWidget(_reply(source, baseDir: '/work/project'));
    final phone = await _hover(tester, 'readme.md');
    expect(find.text('/work/project/docs/readme.md'), findsNothing);
    await phone.removePointer();
  });
}

// A screenshot tool, not a test: what a room's tasks made and its previews, light and dark, as
// PNGs to be judged by eye.
//
//   DSH_TEST_FONT_DIR=<fonts> DSH_HIVE_GALLERY_OUT=<folder> \
//     flutter test --no-pub test/hive/room_made_gallery_dump_test.dart

import 'dart:io';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/ui/common/side_insets.dart';
import 'package:dsh_app/ui/hive/room_made.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import '../chat/support/harness.dart';
import '../web/support/fake_webview.dart';
import 'support/made_sample.dart';

final _out = Platform.environment['DSH_HIVE_GALLERY_OUT'];

const _markdown = '''
# 重复提交：原因和改法

连点两次「登录」会发出两个请求，后到的那个把前一个的会话顶掉。

## 怎么复现

1. 网速调到 3G，填好账号密码
2. 半秒内点两次「登录」
3. 看网络面板：两条 `POST /session`，第一条返回后页面又跳回登录页

## 改法

- 点下去就锁住按钮，请求回来再放开
- 出错时也要放开，否则只能刷新页面

> 接口那边已经按请求号去重，这里只管界面。

| 场景 | 改前 | 改后 |
|---|---|---|
| 连点两次 | 2 个请求 | 1 个请求 |
| 断网重试 | 按钮卡住 | 可以再点 |
''';

const _dart = '''
import 'package:flutter/foundation.dart';

/// Holds the button while a sign-in is on its way.
class SubmitGate extends ChangeNotifier {
  bool _busy = false;
  bool get busy => _busy;

  Future<T?> run<T>(Future<T> Function() send) async {
    if (_busy) return null;
    _busy = true;
    notifyListeners();
    try {
      return await send();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }
}
''';

const _csv = '''
页面,点击时间,间隔(ms),请求数,结果
登录,09:12:04,180,2,会话被顶掉
登录,09:12:41,95,2,会话被顶掉
注册,09:15:20,240,2,重复建号
找回密码,09:18:02,310,1,正常
登录,09:21:37,150,2,会话被顶掉
绑定手机,09:24:10,420,1,正常
注册,09:26:55,130,2,重复建号
''';

const _csvEnglish = '''
Page,Clicked,Gap (ms),Requests,Result
Sign in,09:12:04,180,2,Session lost
Sign in,09:12:41,95,2,Session lost
Sign up,09:15:20,240,2,Made twice
Reset,09:18:02,310,1,Fine
Sign in,09:21:37,150,2,Session lost
''';

const _html = '''
<!doctype html>
<html lang="zh">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width">
  <title>登录页</title>
  <link rel="stylesheet" href="style.css">
</head>
<body>
  <main class="card">
    <h1>欢迎回来</h1>
    <label>邮箱 <input type="email" autocomplete="email"></label>
    <label>密码 <input type="password"></label>
    <button id="submit">登录</button>
  </main>
  <script src="submit.js"></script>
</body>
</html>
''';

/// The sign-in page the source above describes, drawn: a WebView has no pixels in a test.
class _Page extends StatelessWidget {
  const _Page();

  @override
  Widget build(BuildContext context) {
    const ink = Color(0xFF1F2328), line = Color(0xFFD0D7DE);
    final english = Localizations.localeOf(context).languageCode == 'en';
    Widget field(String label) => Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(color: ink, fontSize: 13)),
          const SizedBox(height: 6),
          Container(
            height: 40,
            decoration: BoxDecoration(
              border: Border.all(color: line),
              borderRadius: BorderRadius.circular(6),
            ),
          ),
        ],
      ),
    );
    return ColoredBox(
      color: Colors.white,
      child: DefaultTextStyle(
        style: const TextStyle(fontFamily: cjkFamily, color: ink),
        child: Align(
          alignment: const Alignment(0, -0.5),
          child: SizedBox(
            width: 300,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  english ? 'Welcome back' : '欢迎回来',
                  style: const TextStyle(color: ink, fontSize: 24, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 20),
                field(english ? 'Email' : '邮箱'),
                field(english ? 'Password' : '密码'),
                Container(
                  height: 42,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: const Color(0xFF1F6FEB), borderRadius: BorderRadius.circular(6)),
                  child: Text(english ? 'Sign in' : '登录', style: const TextStyle(color: Colors.white, fontSize: 15)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DrawnPlatform extends FakeWebViewPlatform {
  @override
  PlatformWebViewWidget createPlatformWebViewWidget(PlatformWebViewWidgetCreationParams params) => _DrawnWidget(params);
}

class _DrawnWidget extends PlatformWebViewWidget {
  _DrawnWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const _Page();
}

/// A sheet of a report, or with [chart] a picture that is mostly white.
Future<Uint8List> _drawn(int width, int height, {bool chart = false}) async {
  final recorder = ui.PictureRecorder(), canvas = Canvas(recorder), w = width.toDouble(), h = height.toDouble();
  canvas.drawRect(Rect.fromLTWH(0, 0, w, h), Paint()..color = const Color(0xFFFFFFFF));
  final ink = Paint()..color = const Color(0xFF2B2F36), grey = Paint()..color = const Color(0xFFC3C8D1);
  if (chart) {
    for (final (i, part) in const [0.42, 0.66, 0.3, 0.84, 0.52, 0.38, 0.72].indexed) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(w * (0.1 + i * 0.12), h * (0.9 - part * 0.74), w * (0.17 + i * 0.12), h * 0.9),
          const Radius.circular(4),
        ),
        Paint()..color = i == 3 ? const Color(0xFF4D6BFE) : const Color(0xFFC9D2FF),
      );
    }
    canvas.drawRect(Rect.fromLTWH(w * 0.07, h * 0.9, w * 0.86, 2), grey);
  } else {
    canvas.drawRect(Rect.fromLTWH(w * 0.1, w * 0.1, w * 0.46, w * 0.045), ink);
    for (var i = 0; i < 18; i++) {
      canvas.drawRect(Rect.fromLTWH(w * 0.1, w * (0.23 + i * 0.058), w * (i % 5 == 4 ? 0.45 : 0.8), w * 0.018), grey);
    }
  }
  final image = await recorder.endRecording().toImage(width, height);
  return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
}

Uint8List _docx() {
  String line(String text, [String style = '']) =>
      '<w:p>${style.isEmpty ? '' : '<w:pPr>$style</w:pPr>'}<w:r><w:t>$text</w:t></w:r></w:p>';
  String row(List<String> cells) => '<w:tr>${[for (final cell in cells) '<w:tc>${line(cell)}</w:tc>'].join()}</w:tr>';
  const item = '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr>';
  final body = [
    line('给测试的说明', '<w:pStyle w:val="Heading1"/>'),
    line('这次只改登录按钮：点下去就锁住，请求回来再放开。'),
    line('重点看', '<w:pStyle w:val="Heading2"/>'),
    line('网速调到 3G，半秒内连点两次「登录」', item),
    line('断网后重试，按钮能再点', item),
    '<w:tbl>${row(['场景', '预期'])}${row(['连点两次', '只有 1 个请求'])}${row(['断网重试', '可以再点'])}</w:tbl>',
  ].join();
  final zip = Archive()
    ..add(ArchiveFile.string('word/document.xml', '<w:document xmlns:w="word"><w:body>$body</w:body></w:document>'));
  return Uint8List.fromList(ZipEncoder().encode(zip));
}

typedef _File = ({String path, int size, bool here});

const _task = '找出重复提交的原因';
const _files = <_File>[
  (path: 'notes/duplicate-submit.md', size: 2140, here: true),
  (path: 'site/index.html', size: 1260, here: true),
  (path: 'out/复现报告.pdf', size: 384000, here: true),
  (path: 'lib/auth/submit_gate.dart', size: 612, here: true),
  (path: 'out/clicks.csv', size: 410, here: true),
  (path: 'out/每日请求数.png', size: 48200, here: true),
  (path: 'out/给测试的说明.docx', size: 23800, here: true),
  (path: 'out/旧版说明.doc', size: 41200, here: true),
  (path: 'out/capture.zip', size: 910000, here: false),
];

void main() {
  group('room made gallery', skip: _out == null ? 'set DSH_HIVE_GALLERY_OUT=<folder> to render the PNGs' : false, () {
    setUpAll(() async {
      await loadTestFonts();
      Directory(_out!).createSync(recursive: true);
    });

    for (final brightness in Brightness.values) {
      void shot(
        String name, {
        String? open,
        Future<void> Function(WidgetTester tester, MadeHost host, Future<void> Function(String) save)? act,
        List<_File> files = _files,
        String title = _task,
        Size size = const Size(390, 844),
        double scale = 1,
        bool english = false,
        bool fluid = false,
        int? most,
      }) {
        testWidgets('$name ${brightness.name}', (tester) async {
          usePhoneView(tester);
          tester.view.physicalSize = size * 2;
          debugDisableShadows = false;
          mockClipboard(tester);
          if (english) AppLocale.use(AppLocale.en);
          final dir = Directory.systemTemp.createTempSync('made-gallery');
          final before = WebViewPlatform.instance, web = _DrawnPlatform();
          WebViewPlatform.instance = web;
          final (sheet, chart) = (await tester.runAsync(
            () async => (await _drawn(720, 1019), await _drawn(1170, 2300, chart: true)),
          ))!;
          const channel = MethodChannel('dsh/files');
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            (call) async => switch (call.method) {
              'pdfInfo' => [
                for (var i = 0; i < 3; i++) {'width': 595, 'height': 842},
              ],
              'pdfPage' => sheet,
              _ => null,
            },
          );
          addTearDown(() {
            tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
            WebViewPlatform.instance = before ?? FakeWebViewPlatform();
            AppLocale.use(AppLocale.zhCN);
            dir.deleteSync(recursive: true);
          });
          final host = MadeHost({
            for (final file in files)
              file.path: switch (file.path.split('.').last) {
                'md' => _markdown,
                'html' => _html,
                'dart' => _dart,
                'csv' => english ? _csvEnglish : _csv,
                'png' => chart,
                'docx' => _docx(),
                _ => 'PK',
              },
          }, folder: dir);
          final (:room, :task) = madeRoom(files, title: title);
          final key = GlobalKey();
          await tester.pumpWidget(
            RepaintBoundary(
              key: key,
              child: ProviderScope(
                overrides: [
                  host.override,
                  activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(fakeConnection)),
                ],
                child: MaterialApp(
                  debugShowCheckedModeBanner: false,
                  theme: testTheme(brightness),
                  locale: english ? const Locale('en') : const Locale('zh', 'CN'),
                  supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
                  localizationsDelegates: GlobalMaterialLocalizations.delegates,
                  builder: (context, child) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
                    child: AppMotionScope(
                      fluid: fluid,
                      child: MirroredSideInsets(child: child!),
                    ),
                  ),
                  home: AppBackdrop(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 120, 20, 0),
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: RoomMadeChips(room: room, task: task, most: most),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await pumpFrames(tester, 4);

          Future<void> save(String as) async {
            final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
            await tester.runAsync(() async {
              final image = await boundary.toImage(pixelRatio: 2);
              final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
              image.dispose();
              await File('$_out/$as-${brightness.name}.png').writeAsBytes(bytes!.buffer.asUint8List(), flush: true);
            });
          }

          if (open != null) {
            await tester.tap(find.text(open));
            if (act == null || !name.startsWith('film')) {
              for (var i = 0; i < 24; i++) {
                await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
                await tester.pump(const Duration(milliseconds: 50));
              }
              for (final page in web.controllers) {
                if (page.loads.isNotEmpty) page.finish();
              }
              await pumpFrames(tester, 8);
            }
          }
          await act?.call(tester, host, save);
          if (!name.startsWith('film')) await save(name);
          debugDisableShadows = true;
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 2));
          expect(tester.takeException(), isNull);
        });
      }

      Future<void> settle(WidgetTester tester) => pumpFrames(tester, 10);
      void changed(MadeHost host) => host.opened.last.state.value = (
        changed: true,
        mtimeMs: DateTime(2026, 12, 31, 21, 41).millisecondsSinceEpoch,
      );

      shot('01-产出标签');
      shot(
        '02-更多产出弹层',
        most: 3,
        act: (tester, host, save) async {
          await tester.tap(find.text('+${_files.length - 3}'));
          await settle(tester);
        },
      );
      shot('03-Markdown', open: 'duplicate-submit.md');
      shot('04-代码', open: 'submit_gate.dart');
      shot('05-表格', open: 'clicks.csv');
      shot('06-PDF', open: '复现报告.pdf');
      shot('07-网页', open: 'index.html');
      shot(
        '08-网页源码',
        open: 'index.html',
        act: (tester, host, save) async {
          await tester.tap(find.byTooltip('看源码'));
          await settle(tester);
        },
      );
      shot('09-浅色图片', open: '每日请求数.png');
      shot('10-Word', open: '给测试的说明.docx');
      shot('10-不可预览', open: '旧版说明.doc');
      shot(
        '11-文件已不在',
        open: 'submit_gate.dart',
        act: (tester, host, save) async {
          host.workspace.delete('lib/auth/submit_gate.dart');
          await settle(tester);
        },
      );
      shot(
        '12-更多菜单',
        open: 'duplicate-submit.md',
        act: (tester, host, save) async {
          await tester.tap(find.byTooltip('更多操作'));
          await settle(tester);
        },
      );
      shot(
        '13-有改动-代码',
        open: 'submit_gate.dart',
        act: (tester, host, save) async {
          changed(host);
          await settle(tester);
        },
      );
      shot(
        '14-有改动-网页',
        open: 'index.html',
        act: (tester, host, save) async {
          changed(host);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 140));
          await save('15-有改动-网页-展开到一半');
          await settle(tester);
        },
      );
      shot(
        '16-有改动-图片',
        open: '每日请求数.png',
        act: (tester, host, save) async {
          changed(host);
          await settle(tester);
        },
      );
      shot(
        '17-刷新对勾',
        open: 'clicks.csv',
        act: (tester, host, save) async {
          await tester.tap(find.byTooltip('刷新文件'));
          await pumpFrames(tester, 5);
        },
      );
      shot(
        'film-网页淡入',
        open: 'index.html',
        act: (tester, host, save) async {
          final web = WebViewPlatform.instance! as _DrawnPlatform;
          for (var i = 0; i < 20; i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
            await tester.pump(const Duration(milliseconds: 40));
          }
          web.controller.finish();
          await tester.pump();
          await tester.pump();
          for (final at in [0, 80, 160, 240]) {
            if (at > 0) await tester.pump(const Duration(milliseconds: 80));
            await save('18-网页淡入-${'$at'.padLeft(3, '0')}ms');
          }
        },
      );
      for (final fluid in [false, true]) {
        shot(
          'film-打开-${fluid ? '灵动' : '标准'}',
          open: 'duplicate-submit.md',
          fluid: fluid,
          act: (tester, host, save) async {
            await tester.pump();
            var now = 0;
            for (final at in [16, 32, 60, 120, 200]) {
              await tester.pump(Duration(milliseconds: at - now));
              now = at;
              await save('19-打开-${fluid ? '灵动' : '标准'}-${'$at'.padLeft(3, '0')}ms');
            }
          },
        );
      }
      const long = '把上个月每一次重复提交都找出来，按页面和时间整理成表格';
      for (final (kind, file) in [('表格', '2026年12月登录注册找回密码重复提交明细汇总.csv'), ('不可预览', '2026年12月登录注册找回密码重复提交复核说明.doc')]) {
        shot(
          '20-压力-$kind',
          files: [(path: 'out/$file', size: 48200, here: true)],
          title: long,
          open: file,
          size: const Size(360, 780),
          scale: 1.3,
          act: (tester, host, save) async {
            changed(host);
            await settle(tester);
          },
        );
      }
      const english = 'Find every double submit from last month and list it by page and time';
      for (final (kind, file) in [
        ('page', 'december-sign-in-duplicate-submissions.html'),
        ('table', 'december-sign-in-duplicate-submissions.csv'),
      ]) {
        shot(
          '21-english-$kind',
          files: [(path: 'out/$file', size: 48200, here: true)],
          title: english,
          open: file,
          size: const Size(360, 780),
          scale: 1.3,
          english: true,
          act: (tester, host, save) async {
            changed(host);
            await settle(tester);
          },
        );
      }
    }
  });
}

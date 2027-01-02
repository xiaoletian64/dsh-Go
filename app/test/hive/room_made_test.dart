// What a room's tasks made, opened from its chips in the app's own file preview (#4209): each
// kind as a conversation shows it, read from the Host that made it and never from the
// conversation the app is in.

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/workspace_state.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart';
import 'package:dsh_app/ui/chat/render/code_block.dart';
import 'package:dsh_app/ui/common/side_insets.dart';
import 'package:dsh_app/ui/hive/room_made.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_app/ui/shell/page_frame.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import '../chat/support/harness.dart';
import '../files/support/memory_workspace.dart';
import '../web/support/fake_webview.dart';
import 'support/made_sample.dart';

const _changed = '与完成时不同 · 改于';

/// The files of the conversation the app is in: nothing here may ask them for anything.
class _ChatFiles extends ArtifactFiles {
  _ChatFiles() : super(connection: null, channel: const FilesChannel());

  final asked = <String>[];

  @override
  bool get canFetch => true;

  @override
  Future<File> materialize(
    String sessionId,
    Artifact artifact, {
    void Function(double? progress)? onProgress,
    int maxBytes = maxRemoteArtifactBytes,
    bool asked = false,
  }) async {
    this.asked.add('$sessionId ${artifact.path}');
    throw const ArtifactError('missing');
  }

  @override
  Future<String> saveToDownloads(String sessionId, Artifact artifact, {void Function(double?)? onProgress}) async {
    asked.add('$sessionId ${artifact.path}');
    return '';
  }
}

void main() {
  late _ChatFiles chat;
  late MemoryWorkspace chatFolder;

  setUp(() {
    chat = _ChatFiles();
    chatFolder = MemoryWorkspace();
  });
  tearDown(() {
    expect(chat.asked, isEmpty, reason: 'read from the conversation instead of the room');
    expect(chatFolder.calls, isEmpty, reason: 'read from the conversation instead of the room');
  });

  /// A room's side with [files] as its results, held by [host].
  Future<void> open(
    WidgetTester tester,
    MadeHost host,
    List<({String path, int size, bool here})> files, {
    Locale locale = const Locale('zh', 'CN'),
    double scale = 1,
    bool still = false,
    bool fluid = false,
    String? title,
  }) async {
    usePhoneView(tester);
    final (:room, :task) = madeRoom(files, title: title);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          host.override,
          artifactFilesProvider.overrideWithValue(chat),
          workspaceSourceProvider.overrideWith((ref, _) => chatFolder),
          activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(fakeConnection)),
        ],
        child: MaterialApp(
          theme: testTheme(Brightness.light),
          locale: locale,
          supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale), disableAnimations: still),
            child: AppMotionScope(
              fluid: fluid,
              child: MirroredSideInsets(child: child!),
            ),
          ),
          home: Scaffold(
            body: Center(
              child: RoomMadeChips(room: room, task: task),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> tapChip(WidgetTester tester, String name) async {
    await tester.tap(find.text(name));
    await pumpFrames(tester, 30);
  }

  /// Real files are read off the test's clock.
  Future<void> settleFiles(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 40 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await pumpFrames(tester, 2);
    }
    expect(done(), isTrue);
  }

  Directory folder() {
    final dir = Directory.systemTemp.createTempSync('hive-made');
    addTearDown(() => dir.deleteSync(recursive: true));
    return dir;
  }

  FakeWebViewPlatform webViews() {
    final before = WebViewPlatform.instance, web = FakeWebViewPlatform();
    WebViewPlatform.instance = web;
    addTearDown(() => WebViewPlatform.instance = before ?? FakeWebViewPlatform());
    return web;
  }

  testWidgets('a chip has the icon of its kind, and reads nothing until it is tapped', (tester) async {
    final host = MadeHost({'site/index.html': '<h1>hi</h1>'});
    await open(tester, host, const [
      (path: 'site/index.html', size: 11, here: true),
      (path: 'out/report.pdf', size: 20, here: true),
      (path: 'notes/plan.md', size: 30, here: true),
    ]);
    for (final icon in [AppIcons.web, AppIcons.pdf, AppIcons.article]) {
      expect(tester.widget<Icon>(find.byIcon(icon)).size, 13);
    }
    expect(host.opened, isEmpty);
    expect(host.workspace.calls, isEmpty);
  });

  testWidgets('a file on another device says so where it is, and opens nothing', (tester) async {
    final host = MadeHost({});
    await open(tester, host, const [(path: 'notes/plan.md', size: 30, here: false)]);
    await tester.tap(find.text('plan.md'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('在另一台设备上'), findsOneWidget);
    expect(find.byType(ArtifactPreviewPage), findsNothing);
    expect(host.opened, isEmpty);
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('Markdown and code: name, task and size over the text, two keys', (tester) async {
    final host = MadeHost({'notes/plan.md': '# 上线步骤\n\n先灰度。\n', 'lib/submit.dart': 'void submit() {}\n'});
    await open(tester, host, const [
      (path: 'notes/plan.md', size: 30, here: true),
      (path: 'lib/submit.dart', size: 17, here: true),
    ]);
    await tapChip(tester, 'plan.md');
    expect(find.textContaining('上线步骤', findRichText: true), findsWidgets);
    expect(find.text('找出重复提交'), findsOneWidget);
    expect(find.text(' · 30 B'), findsOneWidget);
    expect(find.byTooltip('刷新文件'), findsOneWidget);
    expect(find.byTooltip('更多操作'), findsOneWidget);
    expect(find.byTooltip('分享'), findsNothing);
    expect(find.textContaining(_changed), findsNothing);
    expect(host.opened.single.closes, 0);
    await tester.tap(find.byTooltip('返回'));
    await pumpFrames(tester, 40);
    expect(host.opened.single.closes, 1);

    await tapChip(tester, 'submit.dart');
    expect(find.byType(CodeBlock), findsOneWidget);
    expect(host.opened, hasLength(2));
  });

  testWidgets('a page: its WebView waits for the push to end and shows once the page is in', (tester) async {
    final web = webViews(), host = MadeHost({'site/index.html': '<h1>hi</h1>'}, folder: folder());
    await open(tester, host, const [(path: 'site/index.html', size: 11, here: true)]);
    await tester.tap(find.text('index.html'));
    await tester.pump();
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(web.controllers, isEmpty, reason: 'the page is still sliding in');
    await tester.pump(const Duration(milliseconds: 400));
    // The platform's answers come off the test's clock.
    for (var i = 0; i < 40 && (web.controllers.isEmpty || web.controller.loads.isEmpty); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(web.controller.loads.single.path, endsWith('/site/index.html'));

    double shown() => tester
        .widget<AnimatedOpacity>(
          find.ancestor(of: find.byKey(fakeWebViewKey), matching: find.byType(AnimatedOpacity)).first,
        )
        .opacity;
    expect(shown(), 0);
    web.controller.finish();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(shown(), 1);
    await pumpFrames(tester, 4);
    expect(tester.hasRunningAnimations, isFalse, reason: 'a loaded page leaves nothing running');

    // Rendered or as source, refresh, more: no fourth key.
    expect(find.byTooltip('看源码'), findsOneWidget);
    expect(find.byType(GlassIconButton), findsNWidgets(4), reason: 'back and three keys');

    // Its source takes only the body's place, and the page comes back as it was.
    final bar = [
      find.byKey(const ValueKey('preview-frame-title')),
      find.byKey(const ValueKey('preview-frame-meta')),
      for (var i = 0; i < 4; i++) find.byType(GlassIconButton).at(i),
    ];
    List<Rect> places() => [for (final part in bar) tester.getRect(part)];
    final before = places();
    await tester.tap(find.byTooltip('看源码'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 40));
      expect(places(), before);
    }
    expect(tester.widget<CodeBlock>(find.byType(CodeBlock)).code, contains('<h1>hi</h1>'));
    await tester.tap(find.byTooltip('看效果'));
    await pumpFrames(tester, 4);
    expect(places(), before);
    expect(shown(), 1);
    expect(web.controllers, hasLength(1));
    expect(web.controller.loads, hasLength(1));
  });

  testWidgets('a page that takes long to load shows as it comes', (tester) async {
    final web = webViews(), host = MadeHost({'site/index.html': '<h1>hi</h1>'}, folder: folder());
    await open(tester, host, const [(path: 'site/index.html', size: 11, here: true)]);
    await tapChip(tester, 'index.html');
    await settleFiles(tester, () => web.controllers.isNotEmpty);
    await pumpFrames(tester, 12);
    final fade = find.ancestor(of: find.byKey(fakeWebViewKey), matching: find.byType(AnimatedOpacity)).first;
    expect(tester.widget<AnimatedOpacity>(fade).opacity, 1);
  });

  testWidgets('a page growing out of its chip covers the chips at once', (tester) async {
    final host = MadeHost({'notes/plan.md': '# 上线步骤\n'});
    await open(tester, host, const [
      (path: 'notes/plan.md', size: 30, here: true),
      (path: 'out/report.pdf', size: 20, here: true),
    ], fluid: true);
    await tester.tap(find.text('plan.md'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 32));
    final page = find.byType(ArtifactPreviewPage);
    final grounds = tester.widgetList<ColoredBox>(find.ancestor(of: page, matching: find.byType(ColoredBox)));
    final fade = tester.widget<Opacity>(find.ancestor(of: page, matching: find.byType(Opacity)).first);
    expect(fade.opacity, lessThan(1), reason: 'the page itself still fades in');
    expect(grounds.any((box) => box.color.a == 1), isTrue);
    await pumpFrames(tester, 40);
  });

  testWidgets('leaving while the page still slides in makes no WebView', (tester) async {
    final web = webViews(), host = MadeHost({'site/index.html': '<h1>hi</h1>'}, folder: folder());
    await open(tester, host, const [(path: 'site/index.html', size: 11, here: true)]);
    await tester.tap(find.text('index.html'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pump(const Duration(milliseconds: 16));
    await tester.binding.handlePopRoute();
    await pumpFrames(tester, 40);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await pumpFrames(tester, 4);
    expect(find.byType(ArtifactPreviewPage), findsNothing);
    expect(web.controllers, isEmpty);
    expect(host.opened.single.closes, 1);
  });

  testWidgets('a PDF is drawn page by page from the downloaded file', (tester) async {
    final dir = folder(), calls = <String>[];
    final page = (await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(Colors.white, BlendMode.src);
      final image = await recorder.endRecording().toImage(8, 11);
      return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    }))!;
    const channel = MethodChannel('dsh/files');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add('${call.method} ${(call.arguments as Map?)?['path'] ?? ''}'.trim());
      return switch (call.method) {
        'pdfInfo' => [
          {'width': 595, 'height': 842},
        ],
        'pdfPage' => page,
        _ => null,
      };
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    await open(tester, MadeHost({'out/report.pdf': '%PDF-1.7'}, folder: dir), const [
      (path: 'out/report.pdf', size: 8, here: true),
    ]);
    await tapChip(tester, 'report.pdf');
    await settleFiles(tester, () => find.text('共 1 页').evaluate().isNotEmpty);
    expect(calls.first, 'pdfInfo ${dir.path}/out/report.pdf');
    expect(calls.any((call) => call.startsWith('resolveGuest')), isFalse);
  });

  testWidgets('an old Word document offers another app', (tester) async {
    final host = MadeHost({'out/brief.doc': 'PK'});
    await open(tester, host, const [(path: 'out/brief.doc', size: 2, here: true)]);
    await tapChip(tester, 'brief.doc');
    expect(find.text('无法预览'), findsOneWidget);
    await tester.tap(find.text('用其他应用打开'));
    await pumpFrames(tester, 4);
    expect(host.opened.single.files.calls, ['open /out/brief.doc']);
  });

  testWidgets('changed since the task finished: one line opens under the title, and closes', (tester) async {
    final host = MadeHost({'out/table.csv': 'a,b\n1,2\n'});
    await open(tester, host, const [(path: 'out/table.csv', size: 8, here: true)]);
    await tapChip(tester, 'table.csv');
    final origin = host.opened.single, body = find.text('1').first;
    final before = tester.getTopLeft(body).dy;
    expect(find.textContaining(_changed), findsNothing);

    origin.state.value = (changed: true, mtimeMs: DateTime(2026, 10, 24, 9, 41).millisecondsSinceEpoch);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 140));
    final half = tester.getTopLeft(body).dy;
    expect(half, greaterThan(before));
    await pumpFrames(tester, 30);
    expect(tester.getTopLeft(body).dy, greaterThan(half));
    expect(find.text('$_changed 10月24日\u00A009:41'), findsOneWidget);

    origin.state.value = (changed: false, mtimeMs: null);
    await pumpFrames(tester, 40);
    expect(find.textContaining(_changed), findsNothing);
    expect(tester.getTopLeft(body).dy, before);
  });

  testWidgets('refresh and reopening read again; gone and out of reach are said', (tester) async {
    final host = MadeHost({'notes/plan.md': '第一版\n'});
    await open(tester, host, const [(path: 'notes/plan.md', size: 10, here: true)]);
    await tapChip(tester, 'plan.md');
    final origin = host.opened.single;
    expect(find.textContaining('第一版', findRichText: true), findsWidgets);

    Future<void> refresh() async {
      await tester.tap(find.byTooltip('刷新文件'));
      await tester.pump(const Duration(milliseconds: 500));
      await pumpFrames(tester, 6);
    }

    // Nothing new: the key says it looked, where it stands, and rests again.
    final key = tester.getRect(find.byTooltip('刷新文件'));
    await tester.tap(find.byTooltip('刷新文件'));
    await pumpFrames(tester, 4);
    expect(find.byIcon(AppIcons.done), findsOneWidget);
    expect(find.byIcon(AppIcons.refresh), findsNothing);
    expect(tester.getRect(find.byTooltip('刷新文件')), key);
    await pumpFrames(tester, 8);
    expect(find.byIcon(AppIcons.done), findsNothing);
    expect(find.byIcon(AppIcons.refresh), findsOneWidget);

    origin.onRefresh = () => host.put('notes/plan.md', '第二版\n');
    await refresh();
    expect(find.textContaining('第二版', findRichText: true), findsWidgets);
    expect(find.byType(SnackBar), findsNothing);

    origin.onRefresh = () => throw const DshTransportException('offline');
    await refresh();
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.textContaining('第二版', findRichText: true), findsWidgets, reason: 'what was read stays');

    origin.onRefresh = () => host.workspace.delete('notes/plan.md');
    await refresh();
    expect(find.text('文件已经不在了'), findsOneWidget);
    expect(origin.refreshes, 4);

    host.put('notes/plan.md', '第三版\n');
    await tester.tap(find.byTooltip('返回'));
    await pumpFrames(tester, 40);
    await tapChip(tester, 'plan.md');
    expect(find.textContaining('第三版', findRichText: true), findsWidgets);
  });

  testWidgets('a short wait shows no ring; what comes fades in once, in place', (tester) async {
    final host = MadeHost({'notes/plan.md': '# 上线步骤\n'});
    host.workspace.hold = Completer<void>();
    await open(tester, host, const [(path: 'notes/plan.md', size: 30, here: true)]);
    await tester.tap(find.text('plan.md'));
    await tester.pump();
    final ring = find.byType(CircularProgressIndicator);
    double seen() =>
        tester.widget<AnimatedOpacity>(find.ancestor(of: ring, matching: find.byType(AnimatedOpacity)).first).opacity;
    await tester.pump(const Duration(milliseconds: 150));
    expect(seen(), 0);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 16));
    expect(seen(), 1);
    await pumpFrames(tester, 4);

    host.workspace.hold!.complete();
    await tester.pump();
    await tester.pump();
    final text = find.textContaining('上线步骤', findRichText: true).first;
    final fade = tester.widget<FadeTransition>(find.ancestor(of: text, matching: find.byType(FadeTransition)).first);
    final place = tester.getRect(text);
    expect(fade.opacity.value, lessThan(0.5));
    await pumpFrames(tester, 3);
    expect(fade.opacity.value, 1);
    expect(tester.getRect(text), place);
    expect(ring, findsNothing);
  });

  testWidgets('a file too large to show says how large, and keeps the way out', (tester) async {
    final host = MadeHost({'out/dump.log': 'x'});
    host.workspace.failures['read out/dump.log'] = const DshRemoteException('workspace-file/too-large', 'over 8 MiB');
    await open(tester, host, const [(path: 'out/dump.log', size: 64 << 20, here: true)]);
    await tapChip(tester, 'dump.log');
    expect(find.text('文件较大'), findsOneWidget);
    expect(find.text(' · 64.0 MB'), findsOneWidget);
    expect(find.text('用其他应用打开'), findsOneWidget);
  });

  testWidgets('the task gives way, the size never does', (tester) async {
    final host = MadeHost({'out/table.csv': 'a,b\n1,2\n'});
    await open(tester, host, const [
      (path: 'out/table.csv', size: 48200, here: true),
    ], title: '把上个月每一笔重复提交都找出来，按照出现的页面和时间整理成一张表格');
    await tapChip(tester, 'table.csv');
    final size = find.text(' · 47.1 KB'), box = tester.renderObject<RenderParagraph>(size);
    expect(box.didExceedMaxLines, isFalse);
    expect(tester.getRect(size).right, lessThanOrEqualTo(tester.getRect(find.byTooltip('刷新文件')).left - 12));
    expect(tester.renderObject<RenderParagraph>(find.textContaining('把上个月')).didExceedMaxLines, isTrue);
  });

  testWidgets('the menu shares and saves what the room made, and copies the path the task listed', (tester) async {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final host = MadeHost({'out/data.bin.txt': '1\n'});
    await open(tester, host, const [(path: 'out/data.bin.txt', size: 2, here: true)]);
    await tapChip(tester, 'data.bin.txt');
    final files = host.opened.single.files;

    Future<void> pick(String label) async {
      await tester.tap(find.byTooltip('更多操作'));
      await pumpFrames(tester, 40);
      await tester.tap(find.text(label));
      await pumpFrames(tester, 40);
    }

    await tester.tap(find.byTooltip('更多操作'));
    await pumpFrames(tester, 40);
    expect(find.text('预览'), findsNothing, reason: 'it is open already');
    expect(find.text('out/data.bin.txt'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await pumpFrames(tester, 40);

    await pick('存到「下载」');
    expect(files.calls, contains('save /out/data.bin.txt'));
    await pick('复制路径');
    expect(copied.last, 'out/data.bin.txt');

    // The share panel is over the page, not in it.
    files.calls.clear();
    await pick('分享');
    await tester.tap(find.byKey(const ValueKey('share-to-file')));
    await pumpFrames(tester, 40);
    await tester.tap(find.byKey(const ValueKey('share-file-save')));
    await pumpFrames(tester, 10);
    expect(files.calls, contains('save /out/data.bin.txt'));
    await tester.tap(find.byKey(const ValueKey('share-file-send')));
    await pumpFrames(tester, 10);
    expect(files.calls, contains('share /out/data.bin.txt'));
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a picture in a document, and the page it opens, come from the room too', (tester) async {
    final dir = folder();
    final host = MadeHost({'notes/plan.md': '# 图\n\n![trace](trace.png)\n', 'notes/trace.png': tinyPng}, folder: dir);
    await open(tester, host, const [
      (path: 'notes/plan.md', size: 30, here: true),
      (path: 'notes/trace.png', size: 68, here: true),
    ]);
    await tapChip(tester, 'plan.md');
    final files = host.opened.single.files;
    await settleFiles(tester, () => files.calls.contains('materialize /notes/trace.png'));
    expect(files.calls, everyElement(startsWith('materialize /notes/')));
  });

  testWidgets('a picture stays clear of the bar over it, also of the note', (tester) async {
    final host = MadeHost({'out/trace.png': tinyPng}, folder: folder());
    await open(tester, host, const [(path: 'out/trace.png', size: 68, here: true)]);
    await tapChip(tester, 'trace.png');
    final picture = find.byWidgetPredicate((widget) => widget is Image && widget.image is FileImage);
    await settleFiles(tester, () => picture.evaluate().isNotEmpty);
    // What the picture may fill, however large it is itself.
    double top() => tester.getRect(find.ancestor(of: picture, matching: find.byType(Stack)).first).top;
    expect(top(), greaterThanOrEqualTo(tester.getRect(find.byTooltip('刷新文件')).bottom));
    host.opened.single.state.value = (changed: true, mtimeMs: DateTime(2026, 10, 24, 9, 41).millisecondsSinceEpoch);
    await pumpFrames(tester, 40);
    expect(top(), greaterThanOrEqualTo(tester.getRect(find.textContaining(_changed)).bottom));
  });

  testWidgets('another result a document links to has an origin of its own', (tester) async {
    final host = MadeHost({'notes/plan.md': '[表格](table.csv)\n', 'notes/table.csv': 'a,b\n1,2\n'});
    await open(tester, host, const [
      (path: 'notes/plan.md', size: 30, here: true),
      (path: 'notes/table.csv', size: 8, here: true),
    ]);
    await tapChip(tester, 'plan.md');
    await tester.tapOnText(find.textRange.ofSubstring('表格'));
    await pumpFrames(tester, 40);
    expect([for (final origin in host.opened) origin.made.path], ['notes/plan.md', 'notes/table.csv']);
    await tester.tap(find.byTooltip('刷新文件'));
    await pumpFrames(tester, 20);
    expect([for (final origin in host.opened) origin.refreshes], [0, 1]);
    await tester.tap(find.byTooltip('返回'));
    await pumpFrames(tester, 40);
    expect([for (final origin in host.opened) origin.closes], [0, 1]);
  });

  testWidgets('a document read again reads its pictures again', (tester) async {
    final host = MadeHost({'notes/plan.md': '![trace](trace.png)\n', 'notes/trace.png': tinyPng}, folder: folder());
    await open(tester, host, const [(path: 'notes/plan.md', size: 30, here: true)]);
    await tapChip(tester, 'plan.md');
    final origin = host.opened.single;
    int reads() => origin.files.calls.where((call) => call == 'materialize /notes/trace.png').length;
    await settleFiles(tester, () => reads() == 1);
    origin.onRefresh = () => host.put('notes/plan.md', '![trace](trace.png)\n');
    await tester.tap(find.byTooltip('刷新文件'));
    await tester.pump(const Duration(milliseconds: 500));
    await settleFiles(tester, () => reads() == 2);
  });

  testWidgets('without animations everything is there at once', (tester) async {
    final web = webViews(), host = MadeHost({'site/index.html': '<h1>hi</h1>'}, folder: folder());
    await open(tester, host, const [(path: 'site/index.html', size: 11, here: true)], still: true);
    await tapChip(tester, 'index.html');
    await settleFiles(tester, () => web.controllers.isNotEmpty && web.controller.loads.isNotEmpty);
    web.controller.finish();
    host.opened.single.state.value = (changed: true, mtimeMs: DateTime(2026, 10, 24, 9, 41).millisecondsSinceEpoch);
    await tester.pump();
    await tester.pump();
    final fade = find.ancestor(of: find.byKey(fakeWebViewKey), matching: find.byType(AnimatedOpacity)).first;
    expect(tester.widget<AnimatedOpacity>(fade).duration, Duration.zero);
    expect(find.textContaining(_changed), findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('in English at twice the text size nothing runs over', (tester) async {
    AppLocale.use(AppLocale.en);
    addTearDown(() => AppLocale.use(AppLocale.zhCN));
    final host = MadeHost({'out/table.csv': 'a,b\n1,2\n', 'notes/plan.md': '# Plan\n', 'out/brief.docx': 'PK'});
    await open(
      tester,
      host,
      const [
        (path: 'out/table.csv', size: 8, here: true),
        (path: 'notes/plan.md', size: 8, here: true),
        (path: 'out/brief.docx', size: 2, here: true),
      ],
      locale: const Locale('en'),
      scale: 2,
      title: 'Find out where the form is submitted twice and write down how to reproduce it',
    );
    for (final name in ['table.csv', 'plan.md', 'brief.docx']) {
      await tapChip(tester, name);
      host.opened.last.state.value = (changed: true, mtimeMs: DateTime(2026, 10, 24, 9, 41).millisecondsSinceEpoch);
      await pumpFrames(tester, 40);
      expect(find.textContaining('Changed · modified'), findsOneWidget, reason: name);
      expect(tester.takeException(), isNull, reason: name);
      await tester.binding.handlePopRoute();
      await pumpFrames(tester, 40);
    }
  });
}

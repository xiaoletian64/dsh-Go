// The artifact card's actions reach Android through platform channels
// (`dsh/files` for open / save, share_plus for share), mocked here; and a
// remote Host's file is downloaded once into the cache, again on a new
// version.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/desktop/native/files_channel.dart' show debugDownloadsDirectory, debugResetFilesChannel, handleFilesChannel;
import 'package:dsh_app/desktop/platform.dart' show debugDesktop;
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart' show ArtifactPreviewPage, artifactPreviewable, runArtifactAction;
import 'package:dsh_app/ui/chat/media/media_card.dart' show saveMediaItems;
import 'package:dsh_app/ui/chat/render/markdown_body.dart';
import 'package:dsh_app/ui/chat/render/markdown_image.dart';
import 'package:dsh_app/ui/chat/widgets/artifact_card.dart';
import 'package:dsh_app/ui/share/share_card.dart';
import 'package:dsh_app/ui/share/share_content.dart';
import 'package:dsh_app/ui/share/share_image_page.dart';
import 'package:dsh_app/ui/share/share_panel.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../files/support/files_harness.dart';
import 'support/harness.dart';

const _files = MethodChannel('dsh/files');
const _share = MethodChannel('dev.fluttercommunity.plus/share');

/// Records `dsh/files` and share calls; answers like the Kotlin side would.
class _Android {
  final calls = <MethodCall>[];
  final shares = <MethodCall>[];
  Object? openError;

  /// What 'saveToDownloads' answers, when not Android's own: HarmonyOS's URI.
  String? savedAt;
  Object? saveError;
  Future<void>? saveGate;
  Uint8List? pagePng;

  void install(WidgetTester tester) {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_files, (call) async {
      calls.add(call);
      final args = (call.arguments as Map).cast<String, Object?>();
      switch (call.method) {
        case 'resolveGuest':
          final path = args['path']! as String;
          return path.contains('missing') ? null : '/data/user/0/app/files/runtime/rootfs$path';
        case 'open':
          if (openError case final error?) throw error;
          return null;
        case 'saveToDownloads':
          await saveGate;
          if (saveError case final error?) throw error;
          return savedAt ?? 'Download/DSH-Go/${args['name']}';
        case 'listOutputs':
          return const <Object?>[];
        case 'pdfInfo':
          return [
            {'width': 595, 'height': 842},
            {'width': 595, 'height': 842},
          ];
        case 'pdfPage':
          return pagePng ?? Uint8List(0);
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_share, (call) async {
      shares.add(call);
      return 'dev.fluttercommunity.plus/share/success';
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(_files, null);
      messenger.setMockMethodCallHandler(_share, null);
    });
  }

  List<String> get methods => [for (final c in calls) c.method];
  Map<String, Object?> last(String method) =>
      (calls.lastWhere((c) => c.method == method).arguments as Map).cast<String, Object?>();
}

const _pdf = Artifact(
  path: '/root/workspace/out/report.pdf',
  origin: ArtifactOrigin.delivered,
  turn: 1,
  description: '2026 Q3 销售汇总',
);

const _rar = Artifact(path: '/root/workspace/素材.rar', origin: ArtifactOrigin.written, turn: 1);

const _docx = Artifact(path: '/home/me/out/纪要.docx', origin: ArtifactOrigin.linked, turn: 1);

Widget _card(List<Artifact> files, {HostConnection? connection, String? os}) => testApp(
  Scaffold(
    body: Padding(
      padding: const EdgeInsets.all(16),
      child: ArtifactCard(
        sessionId: 's1',
        group: TurnArtifacts(turn: 1, endSeq: 9, files: files),
      ),
    ),
  ),
  overrides: [
    if (os != null) operatingSystemProvider.overrideWithValue(os),
    activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(connection ?? fakeConnection)),
  ],
);

Future<void> _menuAction(WidgetTester tester, String label, {int row = 0}) async {
  await tester.tap(find.byTooltip('更多操作').at(row));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

List<MethodCall> _mockExplorer(WidgetTester tester, {bool failAfterFirst = false}) {
  final calls = <MethodCall>[];
  const desktop = MethodChannel('dsh/desktop');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(desktop, (call) async {
    calls.add(call);
    if (failAfterFirst && calls.length > 1) throw PlatformException(code: 'launch_failed');
    return true;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(desktop, null));
  return calls;
}

/// workspaceFiles/stat + readBytes over a non-HTTP carrier.
class _RemoteCarrier extends DshCarrier {
  _RemoteCarrier(this.content);

  Uint8List content;
  String absolutePath = '/home/me/out/a.png';
  Map<String, Object?>? statArgs;
  String version = 'v1';
  final calls = <String>[];

  Set<String>? renderers;

  @override
  bool allowsEndpoint(String endpoint) => !endpoint.endsWith('/render') || (renderers?.contains(endpoint) ?? true);

  /// Completes `officeKit/render` (null: answers at once).
  Completer<void>? converting;

  @override
  String get kind => 'memory';

  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    calls.add(endpoint);
    if (endpoint == 'workspaceFiles/stat') statArgs = args;
    final stat = {'absolutePath': absolutePath, 'version': version, 'bytes': content.length};
    if (endpoint == 'officeKit/render' || endpoint == 'officeToPdf/render') {
      await converting?.future;
      return RpcOk({
        ...stat,
        'offset': 0,
        'eof': true,
        'data': base64Encode(utf8.encode('%PDF-1.7 $version')),
        'missingFonts': const <String>[],
        'generation': 'g1',
      });
    }
    return switch (endpoint) {
      'workspaceFiles/stat' => RpcOk(stat),
      'workspaceFiles/readBytes' => RpcOk({...stat, 'offset': 0, 'data': base64Encode(content), 'eof': true}),
      _ => const RpcError(DshRemoteException('gateway/not-found', 'missing')),
    };
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => throw UnsupportedError('no streams');

  @override
  Future<void> close() async {}
}

class _SavePicker extends FileSelectorPlatform {
  _SavePicker() {
    final original = FileSelectorPlatform.instance;
    FileSelectorPlatform.instance = this;
    addTearDown(() => FileSelectorPlatform.instance = original);
  }

  String? path;
  String? suggestedName;
  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) async {
    suggestedName = options.suggestedName;
    return path == null ? null : FileSaveLocation(path!);
  }
}

void main() {
  setUpAll(loadTestFonts);

  group('desktop file actions', () {
    setUp(() {
      final original = debugDesktop;
      debugDesktop = true;
      addTearDown(() => debugDesktop = original);
    });

    testWidgets('canceling Save As from the menu keeps Downloads and the remote original untouched', (tester) async {
      final native = _Android()..install(tester);
      final picker = _SavePicker();
      final carrier = _RemoteCarrier(Uint8List(4));
      final remote = HostConnection(client: DshClient.withCarrier(carrier), isLocal: false, hostId: 'h1');
      await tester.pumpWidget(_card([_docx], connection: remote));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(find.text('另存为…'), findsOneWidget);
      expect(find.text('存到「下载」'), findsOneWidget);
      await tester.tap(find.text('另存为…'));
      await tester.pumpAndSettle();
      expect(picker.suggestedName, _docx.name);
      expect(native.methods, isEmpty);
      expect(carrier.calls, isEmpty);
    });

    testWidgets('secondary click reveals only this computer’s original file', (tester) async {
      final carrier = _RemoteCarrier(Uint8List(4))..absolutePath = 'C:/work/纪要.docx';
      final client = DshClient.withCarrier(carrier);
      final calls = _mockExplorer(tester);
      const host = HostRef.thisComputer;
      await tester.pumpWidget(_card(
        [_docx],
        os: 'windows',
        connection: HostConnection(client: client, isLocal: false, hostId: host.id, kind: host.kind),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_docx.name), buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(find.text('另存为…'), findsOneWidget);
      expect(calls, isEmpty);
      await tester.tap(find.text('在文件管理器中查看'));
      await tester.pumpAndSettle();
      expect(calls.single.method, 'revealInExplorer');
      expect(carrier.calls, ['workspaceFiles/stat']);
    });

    testWidgets('a converted document opens the PDF without the phone renderer', (tester) async {
      final native = _Android()..install(tester);
      final cache = Directory.systemTemp.createTempSync('office');
      addTearDown(() => cache.deleteSync(recursive: true));
      final carrier = _RemoteCarrier(Uint8List(4));
      final remote = HostConnection(client: DshClient.withCarrier(carrier), isLocal: false, hostId: 'h1');
      const doc = Artifact(path: '/home/me/out/纪要.doc', origin: ArtifactOrigin.linked, turn: 1);
      await tester.pumpWidget(
        testApp(
          const ArtifactPreviewPage(sessionId: 's1', artifact: doc),
          overrides: [
            activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(remote)),
            artifactFilesProvider.overrideWithValue(
              ArtifactFiles(connection: remote, channel: const FilesChannel(), cacheRoot: () async => cache),
            ),
          ],
        ),
      );
      final open = find.text('用默认应用打开');
      for (var i = 0; i < 100 && !native.methods.contains('pdfInfo') && open.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      await pumpFrames(tester, 2);
      expect(carrier.calls, contains('officeKit/render'));
      expect(native.methods, isNot(contains('pdfInfo')));
      await tester.tap(open);
      await tester.pumpAndSettle();
      expect(native.last('open')['path'], endsWith('/纪要.pdf'));
      expect(native.last('open')['mime'], 'application/pdf');
    });

    test('native-only types open in the system application', () {
      for (final name in ['clip.mp4', 'song.mp3', 'report.pdf']) {
        expect(artifactPreviewable(Artifact(path: name, origin: ArtifactOrigin.linked, turn: 1)), isFalse, reason: name);
      }
      expect(artifactPreviewable(_docx, officeToPdf: true), isTrue);
    });
  });

  testWidgets('Windows reveals the original local artifact without downloading or launching it', (tester) async {
    usePhoneView(tester);
    const artifact = Artifact(path: 'out/文 档,1.cmd', origin: ArtifactOrigin.written, turn: 1);
    final carrier = _RemoteCarrier(Uint8List(0))..absolutePath = 'C:/work/out/文 档,1.cmd';
    final client = DshClient.withCarrier(carrier);
    Widget card(HostRef host) => _card(
      [artifact],
      os: 'windows',
      connection: HostConnection(client: client, isLocal: false, hostId: host.id, kind: host.kind),
    );
    final calls = _mockExplorer(tester, failAfterFirst: true);

    await tester.pumpWidget(card(HostRef.thisComputer));
    await tester.pumpAndSettle();
    await _menuAction(tester, '在文件管理器中查看');
    expect(carrier.calls, ['workspaceFiles/stat']);
    expect(calls.single.method, 'revealInExplorer');
    expect(calls.single.arguments, {'path': r'C:\work\out\文 档,1.cmd'});

    await _menuAction(tester, '在文件管理器中查看');
    expect(find.text('没能完成，再试一次'), findsOneWidget);
    carrier.absolutePath = r'\\remote\share\other.cmd';
    await _menuAction(tester, '在文件管理器中查看');
    expect(calls, hasLength(2), reason: 'never hand a network path to Explorer');

    await tester.pumpWidget(card(const HostRef.computer('remote')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('在文件管理器中查看'), findsNothing);
    expect(find.text('用其他应用打开'), findsOneWidget);
  });

  testWidgets('a Windows Markdown link previews first and reveals only on request', (tester) async {
    usePhoneView(tester);
    const path = 'C:/work/文 档,1.txt';
    final carrier = _RemoteCarrier(Uint8List(0))..absolutePath = path;
    final calls = _mockExplorer(tester);
    final workspace = MemoryWorkspace(root: 'C:/work', files: {'文 档,1.txt': 'content'});
    await tester.pumpWidget(
      filesApp(
        const Scaffold(
          body: MarkdownImageScope(
            sessionId: 's1',
            child: MarkdownBody(text: '[文件](file:///C:/work/文%20档,1.txt)', selectable: false),
          ),
        ),
        workspace,
        connection: HostConnection(
          client: DshClient.withCarrier(carrier),
          isLocal: false,
          hostId: HostRef.thisComputer.id,
          kind: HostKind.computer,
        ),
        overrides: [operatingSystemProvider.overrideWithValue('windows')],
      ),
    );
    await tester.tap(find.text('文件', findRichText: true));
    await tester.pumpAndSettle();
    expect(find.textContaining('content', findRichText: true), findsOneWidget);
    expect(calls, isEmpty);
    final stats = workspace.calls.where((c) => c.startsWith('stat ')).length;
    await _menuAction(tester, '在文件管理器中查看');
    expect(workspace.calls.where((c) => c.startsWith('stat ')), hasLength(stats));
    expect(carrier.calls, ['workspaceFiles/stat']);
    expect(carrier.statArgs, {'workspaceFileScopeId': 's1', 'path': path});
    expect(calls.single.method, 'revealInExplorer');
    expect(calls.single.arguments, {'path': r'C:\work\文 档,1.txt'});
  });

  testWidgets('open, share, save and copy go through the platform channels', (tester) async {
    usePhoneView(tester);
    final android = _Android()..install(tester);
    mockClipboard(tester);
    await tester.pumpWidget(_card([_pdf]));
    await tester.pumpAndSettle();
    expect(find.text('交付了 1 个文件'), findsOneWidget);
    expect(find.text('2026 Q3 销售汇总'), findsOneWidget);

    await _menuAction(tester, '打开');
    expect(android.methods, ['resolveGuest', 'open']);
    expect(android.last('resolveGuest'), {'path': _pdf.path});
    expect(android.last('open'), {
      'path': '/data/user/0/app/files/runtime/rootfs${_pdf.path}',
      'name': 'report.pdf',
      'mime': 'application/pdf',
      'chooser': false,
    });

    await _menuAction(tester, '用其他应用打开');
    expect(android.last('open')['chooser'], isTrue);

    // 分享: the share panel, whose 文件 sends the file itself.
    await _menuAction(tester, '分享');
    expect(find.byType(SharePanel), findsOneWidget);
    expect(find.byKey(const ValueKey('share-to-link')), findsNothing, reason: 'links are for conversations');
    expect(find.byKey(const ValueKey('share-to-text')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('share-to-image')));
    await tester.pumpAndSettle();
    expect(find.byType(ShareImagePage), findsOneWidget);
    expect(tester.widget<ShareCard>(find.byType(ShareCard)).content.blocks.single, isA<ShareFile>());
    await tester.tap(find.descendant(of: find.byType(SharePanel), matching: find.byTooltip('返回')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('share-to-file')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: find.byKey(const ValueKey('share-file-row')), matching: find.text('report.pdf')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('share-file-format')), findsNothing, reason: 'the file is sent as it is');
    await tester.tap(find.byKey(const ValueKey('share-file-send')));
    await tester.pumpAndSettle();
    final share = (android.shares.single.arguments as Map).cast<String, Object?>();
    expect(share['paths'], ['/data/user/0/app/files/runtime/rootfs${_pdf.path}']);
    expect(share['mimeTypes'], ['application/pdf']);
    Navigator.of(tester.element(find.byType(SharePanel))).pop();
    await tester.pumpAndSettle();

    await _menuAction(tester, '存到「下载」');
    expect(android.last('saveToDownloads'), {
      'path': '/data/user/0/app/files/runtime/rootfs${_pdf.path}',
      'name': 'report.pdf',
      'mime': 'application/pdf',
    });
    expect(find.text('已存到 下载/DSH-Go/report.pdf'), findsOneWidget);
    // Success feedback stays five seconds, then the description is back.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text('2026 Q3 销售汇总'), findsOneWidget);

    await _menuAction(tester, '复制路径');
    expect(find.text('已复制路径'), findsOneWidget);
  });

  group('save', () {
    const picked = 'file://docs/storage/Users/currentUser/Download/report.pdf';
    final cancelled = PlatformException(code: 'cancelled', message: '保存已取消。');
    const inDownloads = Artifact(path: '/sdcard/Download/x.pdf', origin: ArtifactOrigin.linked, turn: 1);
    const video = MediaItem(path: '/root/workspace/clip.mp4', mime: 'video/mp4');

    Future<void> openMenu(WidgetTester tester) async {
      await tester.tap(find.byTooltip('更多操作').first);
      await tester.pumpAndSettle();
    }

    testWidgets('Android: the menu names 下载 and the note says where', (tester) async {
      usePhoneView(tester);
      _Android().install(tester);
      await tester.pumpWidget(_card([_pdf]));
      await tester.pumpAndSettle();
      await openMenu(tester);
      expect(find.text('下载/DSH-Go 文件夹'), findsOneWidget);
      expect(find.text('保存到文件'), findsNothing);
      await tester.tap(find.text('存到「下载」'));
      await tester.pumpAndSettle();
      expect(find.text('已存到 下载/DSH-Go/report.pdf'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('Android: while saving it still says 下载', (tester) async {
      usePhoneView(tester);
      final gate = Completer<void>();
      _Android()
        ..saveGate = gate.future
        ..install(tester);
      await tester.pumpWidget(_card([_pdf]));
      await tester.pumpAndSettle();
      await openMenu(tester);
      await tester.tap(find.text('存到「下载」'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('正在存到「下载」…'), findsOneWidget);
      gate.complete();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('HarmonyOS: the menu asks where, then saving, then 已保存, never the URI', (tester) async {
      usePhoneView(tester);
      final gate = Completer<void>();
      _Android()
        ..savedAt = picked
        ..saveGate = gate.future
        ..install(tester);
      await tester.pumpWidget(_card([_pdf], os: 'ohos'));
      await tester.pumpAndSettle();
      await openMenu(tester);
      expect(find.text('选择保存位置'), findsOneWidget);
      expect(find.text('存到「下载」'), findsNothing);
      expect(find.text('下载/DSH-Go 文件夹'), findsNothing);
      await tester.tap(find.text('保存到文件'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('正在保存…'), findsOneWidget);
      expect(find.text('正在存到「下载」…'), findsNothing);
      gate.complete();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('已保存'), findsOneWidget);
      expect(find.textContaining('file://'), findsNothing);
      expect(find.textContaining('已存到'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('HarmonyOS: backing out of the window reads as neither saved nor failed', (tester) async {
      usePhoneView(tester);
      _Android()
        ..saveError = cancelled
        ..install(tester);
      await tester.pumpWidget(_card([_pdf], os: 'ohos'));
      await tester.pumpAndSettle();
      await _menuAction(tester, '保存到文件');
      expect(find.text('2026 Q3 销售汇总'), findsOneWidget);
      expect(find.text('已保存'), findsNothing);
      expect(find.text('没能完成，再试一次'), findsNothing);
      expect(find.text('保存已取消。'), findsNothing);
    });

    testWidgets('HarmonyOS: a save that really failed still says so', (tester) async {
      usePhoneView(tester);
      _Android()
        ..saveError = PlatformException(code: 'failed')
        ..install(tester);
      await tester.pumpWidget(_card([_pdf], os: 'ohos'));
      await tester.pumpAndSettle();
      await _menuAction(tester, '保存到文件');
      expect(find.text('没能完成，再试一次'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('Android: a file already in 下载 says so and has nothing to save', (tester) async {
      usePhoneView(tester);
      _Android().install(tester);
      await tester.pumpWidget(_card([inDownloads]));
      await tester.pumpAndSettle();
      await openMenu(tester);
      expect(find.text('已在手机的「下载」里'), findsOneWidget);
      expect(find.text('存到「下载」'), findsNothing);
    });

    testWidgets('HarmonyOS: no /sdcard, so a path that reads like it can still be saved', (tester) async {
      usePhoneView(tester);
      _Android().install(tester);
      await tester.pumpWidget(_card([inDownloads], os: 'ohos'));
      await tester.pumpAndSettle();
      await openMenu(tester);
      expect(find.text('已在手机的「下载」里'), findsNothing);
      expect(find.text('保存到文件'), findsOneWidget);
    });

    Widget actions(void Function(BuildContext, WidgetRef) tap, {String? os}) => testApp(
      Scaffold(
        body: Consumer(
          builder: (context, ref, _) => TextButton(onPressed: () => tap(context, ref), child: const Text('go')),
        ),
      ),
      overrides: [
        if (os != null) operatingSystemProvider.overrideWithValue(os),
        activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(fakeConnection)),
      ],
    );

    Widget fileAction({String? os}) => actions(
      (context, ref) => runArtifactAction(context, ref, sessionId: 's1', artifact: _pdf, action: ArtifactAction.save),
      os: os,
    );

    testWidgets('file actions: Android names the place', (tester) async {
      usePhoneView(tester);
      _Android().install(tester);
      await tester.pumpWidget(fileAction());
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.text('已存到 下载/DSH-Go/report.pdf'), findsOneWidget);
    });

    testWidgets('file actions: HarmonyOS says 已保存, and nothing when backed out of', (tester) async {
      usePhoneView(tester);
      final android = _Android()
        ..savedAt = picked
        ..install(tester);
      await tester.pumpWidget(fileAction(os: 'ohos'));
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.text('已保存'), findsOneWidget);
      expect(find.textContaining('file://'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.text('已保存'), findsNothing);

      android.saveError = cancelled;
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text('已保存'), findsNothing);
    });

    Widget batch({String? os}) =>
        actions((context, ref) => saveMediaItems(context, ref, 's1', const [video, video]), os: os);

    testWidgets('a batch of videos: Android saves them to the gallery and counts files', (tester) async {
      usePhoneView(tester);
      final android = _Android()..install(tester);
      final gallery = <MethodCall>[];
      const media = MethodChannel('dsh/media');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(media, (call) async {
        gallery.add(call);
        return 'Movies/DSH Go/${(call.arguments as Map)['name']}';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(media, null));
      await tester.pumpWidget(batch());
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(gallery.map((c) => c.method), ['saveVideoFile', 'saveVideoFile']);
      expect(android.calls.where((c) => c.method == 'saveToDownloads'), isEmpty);
      expect(find.text('已保存 2 个文件到相册'), findsOneWidget);
    });

    testWidgets(
      'a batch of videos: HarmonyOS saves them to the album too; backing out stops asking, without a failure',
      (tester) async {
        usePhoneView(tester);
        final android = _Android()..install(tester);
        final gallery = <MethodCall>[];
        var backOut = false;
        const media = MethodChannel('dsh/media');
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(media, (call) async {
          gallery.add(call);
          if (backOut) throw PlatformException(code: 'cancelled');
          return 'file://media/Photo/1/VID_1/movie.mp4';
        });
        addTearDown(() => messenger.setMockMethodCallHandler(media, null));
        await tester.pumpWidget(batch(os: 'ohos'));
        await tester.tap(find.text('go'));
        await tester.pumpAndSettle();
        expect(gallery.map((c) => c.method), ['saveVideoFile', 'saveVideoFile']);
        expect(android.calls.where((c) => c.method == 'saveToDownloads'), isEmpty);
        expect(find.text('已保存 2 个文件到相册'), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();

        gallery.clear();
        backOut = true;
        await tester.tap(find.text('go'));
        await tester.pumpAndSettle();
        expect(gallery, hasLength(1));
        expect(find.byType(SnackBar), findsNothing);
        expect(find.textContaining('已保存'), findsNothing);
      },
    );
  });

  testWidgets('tapping a file Android must open opens it; failures stay on the row', (tester) async {
    usePhoneView(tester);
    final android = _Android()
      ..openError = PlatformException(code: 'no_app')
      ..install(tester);
    await tester.pumpWidget(_card([_rar]));
    await tester.pumpAndSettle();
    await tester.tap(find.text('素材.rar'));
    await tester.pumpAndSettle();
    expect(android.methods, ['resolveGuest', 'open']);
    expect(android.last('open')['mime'], 'application/vnd.rar');
    expect(find.text('手机上没有能打开这类文件的应用'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    expect(find.text('手机上没有能打开这类文件的应用'), findsOneWidget);

    android.openError = null;
    await tester.tap(find.text('素材.rar'));
    await tester.pumpAndSettle();
    expect(find.text('压缩包 · RAR'), findsOneWidget);
  });

  testWidgets('a PDF previews in the app, page by page', (tester) async {
    usePhoneView(tester);
    final android = _Android()
      ..pagePng = tinyPng
      ..install(tester);
    await tester.pumpWidget(_card([_pdf]));
    await tester.pumpAndSettle();
    await tester.tap(find.text('report.pdf'));
    await tester.pumpAndSettle();
    expect(android.methods.take(3), ['resolveGuest', 'pdfInfo', 'pdfPage']);
    final host = '/data/user/0/app/files/runtime/rootfs${_pdf.path}';
    expect(android.last('pdfInfo'), {'path': host});
    expect(
      [
        for (final c in android.calls)
          if (c.method == 'pdfPage') (c.arguments as Map)['page'],
      ],
      [0, 1],
      reason: 'both pages are on screen',
    );
    final pages = tester.widgetList<Image>(find.byType(Image)).map((w) => w.image).whereType<MemoryImage>().toSet();
    expect(pages, hasLength(2));
    final cache = PaintingBinding.instance.imageCache;
    for (var i = 0; i < 40 && pages.any((image) => cache.statusForKey(image).pending); i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(pages.where((image) => cache.statusForKey(image).keepAlive), hasLength(2));
    await tester.drag(find.byType(ListView), const Offset(0, -1500));
    await tester.pumpAndSettle();
    expect(find.text('共 2 页'), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(android.methods.last, 'pdfClose');
    expect(pages.where((image) => cache.statusForKey(image).tracked), isEmpty);
  });

  testWidgets('an Office file previews as the Host\'s PDF; apps stay a tap away', (tester) async {
    usePhoneView(tester);
    final android = _Android()..install(tester);
    final cache = Directory.systemTemp.createTempSync('office');
    addTearDown(() => cache.deleteSync(recursive: true));
    final carrier = _RemoteCarrier(Uint8List(4))..converting = Completer();
    final remote = HostConnection(client: DshClient.withCarrier(carrier), label: '工作站', isLocal: false, hostId: 'h1');
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: ArtifactCard(
            sessionId: 's1',
            group: const TurnArtifacts(turn: 1, endSeq: 9, files: [_docx]),
          ),
        ),
        overrides: [
          activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(remote)),
          artifactFilesProvider.overrideWithValue(
            ArtifactFiles(connection: remote, channel: const FilesChannel(), cacheRoot: () async => cache),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('纪要.docx'));
    await pumpFrames(tester, 4);
    expect(find.text('正在转换为 PDF 预览…'), findsOneWidget);
    expect(find.text('用手机上的应用打开'), findsOneWidget);

    carrier.converting!.complete();
    // The PDF is written to the cache with real file IO; under a loaded full run that can take a while.
    for (var i = 0; i < 100 && !android.methods.contains('pdfInfo'); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    await pumpFrames(tester, 2);
    expect(carrier.calls, contains('officeKit/render'));
    expect(android.methods, contains('pdfInfo'));
    final info = android.last('pdfInfo');
    expect(info['path'], endsWith('/纪要.pdf'));
    expect(find.text('正在转换为 PDF 预览…'), findsNothing);
  });

  testWidgets('a file that is gone says so', (tester) async {
    usePhoneView(tester);
    final android = _Android()..install(tester);
    const gone = Artifact(path: '/root/workspace/missing.zip', origin: ArtifactOrigin.written, turn: 1);
    await tester.pumpWidget(_card([gone]));
    await tester.pumpAndSettle();
    await _menuAction(tester, '分享');
    await tester.tap(find.byKey(const ValueKey('share-to-file')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('share-file-send')));
    await tester.pumpAndSettle();
    expect(android.methods, ['resolveGuest']);
    expect(android.shares, isEmpty);
    expect(find.text('找不到这个文件了，可能已被删除或移走'), findsOneWidget);
  });

  testWidgets('files already in Downloads offer no save; more than four collapse', (tester) async {
    usePhoneView(tester);
    _Android().install(tester);
    final files = [
      const Artifact(path: '$phoneOutputDir/summary.xlsx', origin: ArtifactOrigin.phoneOutput, turn: 1, bytes: 18432),
      for (final name in ['a.pdf', 'b.docx', 'c.pptx', 'd.zip', 'e.mp4'])
        Artifact(path: '/root/workspace/$name', origin: ArtifactOrigin.written, turn: 1),
    ];
    await tester.pumpWidget(_card(files));
    await tester.pumpAndSettle();
    expect(find.text('生成了 6 个文件'), findsOneWidget);
    expect(find.byType(ArtifactTile), findsNWidgets(4));
    expect(find.text('表格 · XLSX · 18.0 KB'), findsOneWidget);
    await tester.tap(find.text('全部 6 个文件'));
    await tester.pumpAndSettle();
    expect(find.byType(ArtifactTile), findsNWidgets(6));
    expect(find.text('收起'), findsOneWidget);

    await tester.tap(find.byTooltip('更多操作').first);
    await tester.pumpAndSettle();
    expect(find.text('已在手机的「下载」里'), findsOneWidget);
    expect(find.text('存到「下载」'), findsNothing);
    expect(find.text('分享'), findsOneWidget);
  });

  group('remote Host', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    late Directory cache;
    late _RemoteCarrier carrier;
    late ArtifactFiles files;
    final saved = <MethodCall>[];

    setUp(() {
      cache = Directory.systemTemp.createTempSync('artifacts');
      carrier = _RemoteCarrier(Uint8List.fromList([1, 2, 3]));
      saved.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_files, (call) async {
        saved.add(call);
        return 'Download/DSH-Go/a (2).png';
      });
      files = ArtifactFiles(
        connection: HostConnection(client: DshClient.withCarrier(carrier), label: '工作站', isLocal: false, hostId: 'h1'),
        channel: const FilesChannel(),
        cacheRoot: () async => cache,
      );
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_files, null);
      cache.deleteSync(recursive: true);
    });

    const image = Artifact(path: '/home/me/out/a.png', origin: ArtifactOrigin.linked, turn: 2);

    test('the desktop export chooser can cancel or choose a destination independently of Downloads', () async {
      debugDownloadsDirectory = () async => fail('must not fall back to Downloads');
      addTearDown(debugResetFilesChannel);
      final picker = _SavePicker();
      final source = File('${cache.path}/data.tmp')..writeAsStringSync('export');
      final args = {'path': source.path, 'name': 'report.zip', 'chooseLocation': true};
      expect(await handleFilesChannel('saveToDownloads', args), isNull);
      expect(picker.suggestedName, 'report.zip');
      picker.path = '${cache.path}/somewhere else.zip';
      expect(await handleFilesChannel('saveToDownloads', args), picker.path);
      expect(File(picker.path!).readAsStringSync(), 'export');
      picker.path = source.path;
      expect(await handleFilesChannel('saveToDownloads', args), source.path);
      expect(source.readAsStringSync(), 'export');
    });

    test('Save As copies to the selected location and leaves the download action alone', () async {
      final picker = _SavePicker();
      final target = File('${cache.path}/photo renamed.png');
      picker.path = target.path;
      expect(await files.saveAs('s1', image), target.path);
      expect(picker.suggestedName, 'a.png');
      expect(target.readAsBytesSync(), [1, 2, 3]);
      expect(carrier.calls.last, 'workspaceFiles/readBytes');
      expect(saved, isEmpty);
    });

    test('Save As keeps the original intact when the desktop picker returns the same file', () async {
      final original = File('${cache.path}/original.png')..writeAsBytesSync([7, 8]);
      _SavePicker().path = original.path;
      carrier.absolutePath = original.path;
      const host = HostRef.thisComputer;
      final desktop = ArtifactFiles(
        connection: HostConnection(client: DshClient.withCarrier(carrier), kind: host.kind, isLocal: false, hostId: host.id),
        channel: const FilesChannel(),
        cacheRoot: () async => cache,
      );
      expect(await desktop.saveAs('s1', image), original.path);
      expect(original.readAsBytesSync(), [7, 8]);
      expect(carrier.calls, ['workspaceFiles/stat']);
    });

    test('downloads once per version into the cache, then hands Android the copy', () async {
      final progress = <double?>[];
      final first = await files.materialize('s1', image, onProgress: progress.add);
      expect(first.path, startsWith('${cache.path}/artifacts/'));
      expect(first.path, endsWith('/a.png'));
      expect(first.readAsBytesSync(), [1, 2, 3]);
      expect(progress.last, 1.0);
      expect(carrier.calls, ['workspaceFiles/stat', 'workspaceFiles/stat', 'workspaceFiles/readBytes']);

      carrier.calls.clear();
      final again = await files.materialize('s1', image);
      expect(again.path, first.path);
      expect(carrier.calls, ['workspaceFiles/stat'], reason: 'same version: cached');

      carrier
        ..version = 'v2'
        ..content = Uint8List.fromList([9, 9]);
      carrier.calls.clear();
      final fresh = await files.materialize('s1', image);
      expect(fresh.readAsBytesSync(), [9, 9]);
      expect(carrier.calls.last, 'workspaceFiles/readBytes');

      final where = await files.saveToDownloads('s1', image);
      expect(where, 'Download/DSH-Go/a (2).png');
      expect(saved.single.method, 'saveToDownloads');
      expect((saved.single.arguments as Map)['path'], fresh.path);
      expect((saved.single.arguments as Map)['mime'], 'image/png');
    });

    for (final (allowed, selected) in const [
      ({'officeKit/render'}, 'officeKit/render'),
      ({'officeToPdf/render'}, 'officeToPdf/render'),
      ({'officeKit/render', 'officeToPdf/render'}, 'officeKit/render'),
      (<String>{}, null),
    ]) {
      test('Office preview respects the advertised renderer $allowed', () async {
        carrier.renderers = allowed;
        expect(files.canConvertOffice, selected != null);
        if (selected == null) {
          await expectLater(files.officePdf('s1', _docx), throwsA(isA<ArtifactError>()));
          expect(carrier.calls, isEmpty);
          return;
        }
        final pdf = await files.officePdf('s1', _docx);
        expect(utf8.decode(pdf.readAsBytesSync()), '%PDF-1.7 v1');
        expect(carrier.calls, ['workspaceFiles/stat', selected]);
      });
    }

    test('Office files: the Host\'s PDF, converted once per version', () async {
      expect(files.canConvertOffice, isTrue);
      final pdf = await files.officePdf('s1', _docx);
      expect(pdf.path, endsWith('/纪要.pdf'));
      expect(utf8.decode(pdf.readAsBytesSync()), '%PDF-1.7 v1');
      carrier.calls.clear();
      await files.officePdf('s1', _docx);
      expect(carrier.calls, ['workspaceFiles/stat']);
      carrier.version = 'v2';
      final again = await files.officePdf('s1', _docx);
      expect(utf8.decode(again.readAsBytesSync()), '%PDF-1.7 v2');
    });

    test('thumbnails skip big remote images and SVGs', () async {
      expect(await files.thumbnail('s1', '/home/me/out/a.svg'), isNull);
      expect(await files.thumbnail('s1', '/home/me/out/a.pdf'), isNull);
      expect(await files.thumbnail('s1', image.path), isA<FileImage>());
      carrier.content = Uint8List(maxThumbnailBytes + 1);
      carrier.version = 'big';
      expect(await files.thumbnail('s1', image.path), isNull);
    });

    test('errors read as sentences', () {
      expect(artifactErrorText(const ArtifactError('missing')), '找不到这个文件了，可能已被删除或移走');
      expect(artifactErrorText(const DshRemoteException('workspace-file/too-large', 'x')), '文件太大，这个连接传不过来');
      expect(artifactErrorText(PlatformException(code: 'permission')), '没有存储权限，存不进「下载」');
      expect(artifactErrorText(const DshTransportException('down')), '没能连上引擎');
    });
  });
}

// A WebView's renderer dying (a crash, or Android killing it in the
// background) must not take the app with it: every page of the app guards
// its WebView (WebViewGuard → the islands' platform side), says so in one
// quiet line and builds a new WebView on 重新打开.

// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';

import 'package:dsh_app/diagnostics/app_error_log.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/features/session_export_page.dart';
import 'package:dsh_app/ui/chat/render/mermaid_preview.dart';
import 'package:dsh_app/ui/plugins/islands/island_platform.dart';
import 'package:dsh_app/ui/session/conversation_panel.dart';
import 'package:dsh_app/ui/shell/page_frame.dart';
import 'package:dsh_app/ui/web/local_web_screen.dart';
import 'package:dsh_app/ui/web/web_target.dart';
import 'package:dsh_app/ui/web/web_view_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import '../chat/support/harness.dart';
import 'support/fake_webview.dart';

final _url = Uri.parse('http://127.0.0.1:3080/?token=t');

class _LocalEngine extends LocalRuntimeController {
  @override
  LocalRuntimeState build() => atPort(3080);

  LocalRuntimeState atPort(int port, {String token = 't'}) => LocalRuntimeState(
    loaded: true,
    status: RuntimeStatus(phase: RuntimePhase.running, baseUrl: 'http://127.0.0.1:$port', token: token),
  );

  void move() => state = atPort(3081);
  void rotateToken() => state = atPort(3080, token: 'fresh');
}

class _CookiePlatform extends FakeIslandPlatform {
  int flushes = 0;

  @override
  Future<void> flushCookies() async {
    flushes++;
  }
}

late FakeWebViewPlatform _web;
late _CookiePlatform _islands;

Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
  await tester.pump();
  await tester.pump();
}

Future<void> _pumpPage(WidgetTester tester, {DshWebLink? link, Brightness brightness = Brightness.light}) async {
  usePhoneView(tester);
  await tester.pumpWidget(
    testApp(
      WebViewPage(url: _url, title: '网页版', dshWeb: true, link: link),
      brightness: brightness,
    ),
  );
  await _settle(tester);
}

void main() {
  late IslandPlatform realIslands;

  setUp(() {
    WebViewPlatform.instance = _web = FakeWebViewPlatform();
    realIslands = IslandPlatform.instance;
    IslandPlatform.instance = _islands = _CookiePlatform();
  });
  tearDown(() => IslandPlatform.instance = realIslands);

  testWidgets('only the built-in web editor gets the Enter preference without reloading its draft', (tester) async {
    usePhoneView(tester);
    Widget editor(bool send, {bool local = true}) =>
        testApp(WebViewPage(url: _url, title: '网页版', localEngine: local, dshWeb: true, mobileEnterSends: send));
    await tester.pumpWidget(editor(true));
    await _settle(tester);
    final page = _web.controllers.single;
    page.finish();
    await _settle(tester);
    final scripts = page.scripts.where((s) => s.contains('__dshMobileEnterSends'));
    expect(scripts.single, contains('location.origin === "${_url.origin}"'));
    expect(scripts.single, endsWith('= true;'));
    await tester.pumpWidget(editor(false));
    await _settle(tester);
    expect(_web.controllers.single, same(page));
    expect(scripts.last, endsWith('= false;'));
    await tester.pumpWidget(editor(true, local: false));
    await _settle(tester);
    expect(scripts, hasLength(2));
  });

  testWidgets('a same-origin session ZIP opens a confirmation page and never navigates away', (tester) async {
    usePhoneView(tester);
    final host = HostConnection(client: DshClient(DshConnection(Uri.parse(_url.origin))), isLocal: true);
    await tester.pumpWidget(
      testApp(
        WebViewPage(url: _url, title: '网页版', dshWeb: true),
        overrides: [activeConnectionProvider.overrideWithValue(AsyncData(host))],
      ),
    );
    await _settle(tester);
    final page = _web.controllers.single;
    page.finish();
    await _settle(tester);
    Future<NavigationDecision> visit(String suffix, {bool main = true}) async =>
        await page.delegate!.navigate!(NavigationRequest(url: _url.resolve(suffix).toString(), isMainFrame: main));
    const zip = 'api/session.export?sessionId=s%201&includeDescendants=true';
    expect(await visit(zip, main: false), NavigationDecision.navigate);
    expect(await visit('api/session.markdown?sessionId=s1'), NavigationDecision.navigate);
    expect(await visit('api/session.export?sessionId=s1&includeDescendants=false'), NavigationDecision.navigate);
    expect(await visit(zip), NavigationDecision.prevent);
    await pumpFrames(tester, 8);
    expect(tester.widget<SessionExportPage>(find.byType(SessionExportPage)).sessionId, 's 1');
    expect(find.textContaining('dsh-session-s_1.zip'), findsOneWidget);
    expect(find.text('选择保存位置'), findsOneWidget);
    expect(page.loads, [_url]);
    await tester.binding.handlePopRoute();
    await pumpFrames(tester, 8);
    expect(find.byType(SessionExportPage), findsNothing);
    expect(_web.controllers, hasLength(1));
  });

  testWidgets('a queued ZIP confirmation cannot adopt a replacement client on the same port', (tester) async {
    usePhoneView(tester);
    HostConnection host() => HostConnection(client: DshClient(DshConnection(Uri.parse(_url.origin))), isLocal: true);
    var active = host();
    final source = Provider<HostConnection>((ref) => active);
    await tester.pumpWidget(
      testApp(
        WebViewPage(url: _url, title: '网页版', dshWeb: true),
        overrides: [activeConnectionProvider.overrideWith((ref) => AsyncData(ref.watch(source)))],
      ),
    );
    await _settle(tester);
    final page = _web.controllers.single;
    page.finish();
    await _settle(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(WebViewPage)), listen: false);
    final zip = _url.resolve('api/session.export?sessionId=s1&includeDescendants=true');
    final request = NavigationRequest(url: zip.toString(), isMainFrame: true);
    expect(await page.delegate!.navigate!(request), NavigationDecision.prevent);
    active = host();
    container.invalidate(source);
    await pumpFrames(tester, 8);
    expect(find.text('主机已切换，未执行'), findsOneWidget);
    expect(find.text('保存到文件'), findsNothing);
    expect(find.text('分享'), findsNothing);
  });

  testWidgets('the WebView is guarded once its client is set, before it loads, in the app\'s look', (tester) async {
    await _pumpPage(tester, brightness: Brightness.dark);
    final page = _web.controllers.single;
    expect(_islands.attached.single.id, page.webViewIdentifier);
    expect(_islands.attached.single.dark, isTrue);
    expect(_islands.attached.single.textZoom, 100);
    // The guard wraps the client the navigation delegate sets: after it.
    expect(page.calls.indexOf('setNavigationDelegate'), lessThan(page.calls.indexOf('loadRequest')));
    expect(page.loads, [_url]);
  });

  testWidgets('the sidebar browser remembers opt-in and follows web origins without DSH privileges', (tester) async {
    usePhoneView(tester);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final prefs = ProviderContainer.test();
    final settings = prefs.read(settingsProvider.notifier);
    await settings.ready;
    expect(prefs.read(settingsProvider).sidebarBrowser, isFalse);
    await settings.setSidebarBrowser(true);
    await tester.pumpWidget(
      testApp(
        const Scaffold(body: BrowserPanelKey()),
        overrides: [operatingSystemProvider.overrideWithValue('android')],
      ),
    );
    final scope = ProviderScope.containerOf(tester.element(find.byType(BrowserPanelKey)), listen: false);
    await scope.read(settingsProvider.notifier).ready;
    expect(scope.read(settingsProvider).sidebarBrowser, isTrue);
    await tester.tap(find.byTooltip('浏览器'));
    await pumpFrames(tester);
    const address = 'https://example.org/docs?q=one';
    await tester.enterText(find.byType(TextField), address);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await pumpFrames(tester);
    await _settle(tester);
    final page = _web.controller;
    expect(page.loads, [Uri.parse(address)]);
    page.finish();
    await _settle(tester);
    expect(page.channels, isEmpty);
    expect(page.scripts, isEmpty);
    expect(find.text('https://example.org'), findsOneWidget);
    const next = 'https://other.example.org/new?private=hidden';
    Future<NavigationDecision> visit(String url) async =>
        await page.delegate!.navigate!(NavigationRequest(url: url, isMainFrame: true));
    for (final url in ['file:///private/file', 'custom://app/action', 'https://user@example.org/']) {
      expect(await visit(url), NavigationDecision.prevent);
    }
    expect(await visit(next), NavigationDecision.navigate);
    page.delegate!.onPageFinished!(next);
    await tester.pump();
    expect(find.text('https://other.example.org'), findsOneWidget);
    expect(find.textContaining('private=hidden'), findsNothing);
    expect(page.channels, isEmpty);
    await tester.binding.handlePopRoute();
    await pumpFrames(tester);
    expect(find.byType(BrowserPanelKey), findsOneWidget);
  });

  testWidgets('Web display compatibility replaces the local view and survives restart', (tester) async {
    usePhoneView(tester);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await tester.pumpWidget(
      testApp(const LocalWebScreen(), overrides: [localRuntimeProvider.overrideWith(_LocalEngine.new)]),
    );
    await _settle(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(LocalWebScreen)), listen: false);
    final settings = container.read(settingsProvider.notifier);
    await settings.ready;
    expect(tester.widget<WebViewPage>(find.byType(WebViewPage)).hybridComposition, isFalse);
    await settings.setWebHybridComposition(true);
    await _settle(tester);
    expect(tester.widget<WebViewPage>(find.byType(WebViewPage)).hybridComposition, isTrue);
    expect(_web.controllers, hasLength(2));
    expect(_web.controllers.last.loads, [_url]);
    final fresh = ProviderContainer.test();
    await fresh.read(settingsProvider.notifier).ready;
    expect(fresh.read(settingsProvider).webHybridComposition, isTrue);
  });

  testWidgets('a local engine moving ports with the same token replaces the old connection', (tester) async {
    usePhoneView(tester);
    final engine = _LocalEngine();
    await tester.pumpWidget(testApp(const LocalWebScreen(), overrides: ChatHarness(runtime: () => engine).overrides));
    await _settle(tester);
    final first = _web.controller;
    expect(first.loads, [_url]);
    engine.move();
    await tester.pump();
    await _settle(tester);
    expect(_web.controllers.last.loads, [_url.replace(port: 3081)]);
    expect(_islands.destroyed, [first.webViewIdentifier]);
  });

  testWidgets('local login rotates at the same address and ignores late errors from the old page', (tester) async {
    usePhoneView(tester);
    final engine = _LocalEngine();
    await tester.pumpWidget(testApp(const LocalWebScreen(), overrides: ChatHarness(runtime: () => engine).overrides));
    await _settle(tester);
    final first = _web.controller;
    first.start();
    first.finish();
    await tester.pump();
    engine.rotateToken();
    await tester.pump();
    await _settle(tester);
    expect(tester.widget<WebViewPage>(find.byType(WebViewPage)).toStringShort(), isNot(contains('fresh')));
    final next = _web.controllers.last;
    expect(next.loads, [
      _url.replace(queryParameters: {'token': 'fresh'}),
    ]);
    expect(_islands.destroyed, [first.webViewIdentifier]);
    first.fail();
    next.start();
    next.finish();
    await tester.pumpAndSettle();
    expect(find.text('页面没有打开'), findsNothing);
    expect(find.textContaining('fresh'), findsNothing);
  });

  testWidgets('the old renderer cannot change the new conversation after a reopen', (tester) async {
    usePhoneView(tester);
    final sessions = <String?>[];
    await tester.pumpWidget(testApp(WebViewPage(url: _url, title: '网页版', dshWeb: true, onSession: sessions.add)));
    await _settle(tester);
    final first = _web.controller;
    _islands.gone();
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('重新打开'));
    await _settle(tester);
    _web.controllers.last.post('DshAppState', '{"session":"current"}');
    first.post('DshAppState', '{"session":"stale"}');
    expect(sessions, ['current']);
  });

  testWidgets('a rejected native load stops progress and lets the user retry without exposing its URL', (tester) async {
    _web.onCreate = (page) => page.loadError = StateError('failure: $_url');
    await _pumpPage(tester);
    final page = _web.controller;
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.text('页面没有打开'), findsOneWidget);
    expect(find.text('详情'), findsNothing);
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(find.text('页面没有打开'), findsOneWidget);
    expect(tester.takeException(), isNull);
    page.loadError = null;
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(page.loads, [_url, _url, _url]);
    page.start();
    page.finish();
    await tester.pump();
    expect(find.text('页面没有打开'), findsNothing);
  });

  testWidgets('only a DSH Web token login flushes cookies, once per controller', (tester) async {
    usePhoneView(tester);
    final root = _url.resolve('/');
    for (final (url, dshWeb, expected) in [(_url, false, 0), (root, true, 0), (_url, true, 1)]) {
      await tester.pumpWidget(testApp(WebViewPage(key: UniqueKey(), url: url, title: '网页版', dshWeb: dshWeb)));
      await _settle(tester);
      final page = _web.controllers.last;
      page.start();
      expect(_islands.flushes, 0);
      page.delegate!.onPageFinished!(root.toString());
      await tester.pump();
      expect(_islands.flushes, expected);
    }
    final first = _web.controllers.last;
    first.start();
    first.delegate!.onPageFinished!(root.toString());
    await tester.pump();
    expect(_islands.flushes, 1);

    _islands.gone();
    await tester.pump();
    await tester.tap(find.text('重新打开'));
    await _settle(tester);
    _web.controllers.last.delegate!.onPageFinished!(root.toString());
    await tester.pump();
    expect(_islands.flushes, 2);
  });

  testWidgets('a 401 after the DSH launch redirect reopens once at the original URL', (tester) async {
    await _pumpPage(tester);
    final first = _web.controller;
    first.start();
    void unauthorized(FakeWebViewController page, Uri uri) => page.delegate!.onHttpError!(
      HttpResponseError(
        request: WebResourceRequest(uri: uri),
        response: const WebResourceResponse(uri: null, statusCode: 401),
      ),
    );
    unauthorized(first, _url.resolve('/api/status'));
    unauthorized(first, _url.replace(port: 3081));
    await tester.pump();
    expect(_web.controllers, hasLength(1));
    unauthorized(first, _url.resolve('/'));
    await _settle(tester);
    expect(_web.controllers, hasLength(2));
    final second = _web.controllers.last;
    expect(second.loads, [_url]);
    expect(_islands.destroyed, [first.webViewIdentifier]);
    final request = NavigationRequest(url: _url.resolve('/').toString(), isMainFrame: true);
    expect(await first.delegate!.navigate!(request), NavigationDecision.prevent);
    expect(await second.delegate!.navigate!(request), NavigationDecision.navigate);
    // Late callbacks from the error document must not finish the retry.
    second.start();
    first.finish();
    first.fail();
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('页面没有打开'), findsNothing);
    unauthorized(second, _url.resolve('/'));
    second.finish();
    await tester.pumpAndSettle();
    expect(_web.controllers, hasLength(2));
    expect(find.text('页面没有打开'), findsOneWidget);
    expect(appErrorLog.snapshot().last.message, 'DSH Web HTTP 401');
    expect(_islands.flushes, 0);
    await tester.tap(find.text('重试'));
    await _settle(tester);
    expect(second.loads, [_url, _url]);
    second.start();
    second.delegate!.onPageFinished!(_url.resolve('/').toString());
    await tester.pump();
    expect(_islands.flushes, 1);
    expect(find.text('页面没有打开'), findsNothing);
  });

  testWidgets('only a rejected local engine launch offers local login help', (tester) async {
    usePhoneView(tester);
    await tester.pumpWidget(
      testApp(const LocalWebScreen(), overrides: ChatHarness(runtime: _LocalEngine.new).overrides),
    );
    await _settle(tester);
    final page = _web.controller;
    void fail(Uri? uri, int status) => page.delegate!.onHttpError!(
      HttpResponseError(
        request: uri == null ? null : WebResourceRequest(uri: uri),
        response: WebResourceResponse(uri: null, statusCode: status),
      ),
    );
    final hint = find.textContaining('本机引擎拒绝了网页登录');
    page.start();
    fail(_url.resolve('/api/plugins'), 401);
    fail(_url.replace(port: 3081), 403);
    fail(_url.resolve('/?plugin=example'), 401);
    await tester.pump();
    expect(find.text('页面没有打开'), findsNothing);
    for (final (uri, status, showHelp) in [
      (_url, 401, true),
      (_url.resolve('/'), 403, true),
      (null, 401, false),
      (_url, 503, false),
    ]) {
      page.start();
      await tester.pump();
      fail(uri, status);
      page.finish();
      await tester.pumpAndSettle();
      expect(find.text('页面没有打开'), findsOneWidget);
      expect(hint, showHelp ? findsOneWidget : findsNothing);
      expect(appErrorLog.snapshot().last.message, 'DSH Web HTTP $status');
      await tester.tap(find.text('详情'));
      await tester.pumpAndSettle();
      expect(find.text('HTTP $status'), findsOneWidget);
      expect(find.textContaining('token='), findsNothing);
      await tester.tap(find.text('重试'));
      await _settle(tester);
    }
    page.start();
    page.finish();
    await tester.pump();
    expect(find.text('页面没有打开'), findsNothing);
  });

  testWidgets('SSH web ignores unrelated queries at the login path while loading', (tester) async {
    await _pumpPage(tester);
    final page = _web.controller;
    page.start();
    final before = appErrorLog.snapshot();
    page.delegate!.onHttpError!(
      HttpResponseError(
        request: WebResourceRequest(uri: _url.resolve('/?plugin=example')),
        response: const WebResourceResponse(uri: null, statusCode: 401),
      ),
    );
    await tester.pump();
    expect(find.text('页面没有打开'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(appErrorLog.snapshot(), before);
    page.finish();
    await _settle(tester);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('SSH web logs only the main-frame error type and code, without the URL or description', (tester) async {
    await _pumpPage(tester);
    final page = _web.controller;
    page.start();
    void fail(bool mainFrame) => page.delegate!.onWebResourceError!(
      WebResourceError(
        errorCode: -6,
        errorType: WebResourceErrorType.connect,
        isForMainFrame: mainFrame,
        url: _url.toString(),
        description: 'private reason at $_url',
      ),
    );

    final before = appErrorLog.snapshot();
    fail(false);
    await tester.pump();
    expect(find.text('页面没有打开'), findsNothing);
    expect(appErrorLog.snapshot(), before);
    fail(true);
    await tester.pumpAndSettle();
    expect(find.text('页面没有打开'), findsOneWidget);
    expect(appErrorLog.snapshot().last.message, 'DSH Web connect (-6)');
    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();
    expect(find.text('connect (-6)'), findsOneWidget);
    expect(find.textContaining('private reason'), findsNothing);
    expect(find.textContaining('token='), findsNothing);
  });

  testWidgets('a rejected SSH web login shows the host-specific recovery hint and never logs the query', (
    tester,
  ) async {
    usePhoneView(tester);
    await tester.pumpWidget(testApp(WebViewPage(url: _url, title: '网页版', dshWeb: true, unauthorizedHint: '核对实例令牌')));
    await _settle(tester);
    final first = _web.controller;
    first.start();
    first.delegate!.onHttpError!(
      HttpResponseError(
        request: WebResourceRequest(uri: _url),
        response: const WebResourceResponse(uri: null, statusCode: 401),
      ),
    );
    first.finish();
    await tester.pumpAndSettle();
    expect(_web.controllers, hasLength(1));
    expect(find.text('页面没有打开'), findsOneWidget);
    expect(find.text('核对实例令牌'), findsOneWidget);
    expect(appErrorLog.snapshot().last.message, 'DSH Web HTTP 401');
    for (final status in [403, 503]) {
      await tester.tap(find.text('重试'));
      await _settle(tester);
      first.start();
      first.delegate!.onHttpError!(
        HttpResponseError(
          request: WebResourceRequest(uri: _url),
          response: WebResourceResponse(uri: null, statusCode: status),
        ),
      );
      first.finish();
      await tester.pumpAndSettle();
      expect(find.text('核对实例令牌'), findsNothing);
      expect(find.text('检查网络或引擎状态后再试'), findsOneWidget);
    }
  });

  for (final hasUrl in [true, false]) {
    testWidgets('DSH HTTP launch failure offers retry without exposing the token (URL: $hasUrl)', (tester) async {
      await _pumpPage(tester);
      final page = _web.controller;
      page.start();
      void failed(Uri? uri) => page.delegate!.onHttpError?.call(
        HttpResponseError(
          request: uri == null ? null : WebResourceRequest(uri: uri),
          response: const WebResourceResponse(uri: null, statusCode: 503),
        ),
      );
      failed(_url.resolve('/favicon.ico'));
      await tester.pump();
      expect(find.text('页面没有打开'), findsNothing);
      failed(hasUrl ? _url : null);
      page.finish();
      await tester.pumpAndSettle();
      expect(find.text('页面没有打开'), findsOneWidget);
      await tester.tap(find.text('详情'));
      await tester.pumpAndSettle();
      expect(find.text('HTTP 503'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await _settle(tester);
      page.start();
      page.finish();
      failed(null);
      await tester.pumpAndSettle();
      expect(find.text('页面没有打开'), findsNothing);
      expect(page.loads, [_url, _url]);
    });
  }

  testWidgets('a failed navigation delegate never opens DSH outside its guard and can be recreated', (tester) async {
    _web.onCreate = (page) => page.delegateError = StateError('platform failed');
    await _pumpPage(tester);
    final broken = _web.controller;
    expect(broken.loads, isEmpty);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    _web.onCreate = null;
    await tester.tap(find.text('重新打开'));
    await _settle(tester);
    expect(_web.controllers.last.loads, [_url]);
    expect(_islands.destroyed, [broken.webViewIdentifier]);
  });

  testWidgets('leaving the page destroys its WebView once it is out of the tree', (tester) async {
    await _pumpPage(tester);
    final page = _web.controllers.single;
    await tester.pumpWidget(const SizedBox());
    expect(_islands.destroyed, [page.webViewIdentifier]);
  });

  testWidgets('a dead renderer leaves one quiet line; 重新打开 is a new WebView', (tester) async {
    await _pumpPage(tester);
    final first = _web.controllers.single;
    first.finish();
    await tester.pump();
    expect(find.byKey(fakeWebViewKey), findsOneWidget);

    _islands.gone();
    await tester.pump();
    await tester.pump();
    expect(find.text('网页已关闭'), findsOneWidget);
    expect(find.text('重新打开'), findsOneWidget);
    // The dead WebView is out of the tree, then destroyed.
    expect(find.byKey(fakeWebViewKey), findsNothing);
    expect(_islands.destroyed, [first.webViewIdentifier]);
    // The way back is still there.
    expect(find.byWidgetPredicate((w) => w is GlassIconButton && w.tooltip == '返回'), findsOneWidget);

    await tester.tap(find.text('重新打开'));
    await _settle(tester);
    expect(_web.controllers, hasLength(2));
    final second = _web.controllers.last;
    expect(second.loads, [_url]);
    expect(_islands.attached.map((a) => a.id), [first.webViewIdentifier, second.webViewIdentifier]);
    expect(find.text('网页已关闭'), findsNothing);
    expect(find.byKey(fakeWebViewKey), findsOneWidget);
    // Nothing more is asked of the dead one.
    expect(first.loads, hasLength(1));
  });

  testWidgets('网页模式: the owner\'s link follows the new WebView', (tester) async {
    final link = DshWebLink();
    await _pumpPage(tester, link: link);
    _web.controllers.single.finish();
    _islands.gone();
    await tester.pump();
    await tester.pump();
    // Asked while the page is closed: it waits for the reopened page.
    await link.open(const DshWebTarget(sessionId: 's2'));
    await tester.tap(find.text('重新打开'));
    await _settle(tester);
    final page = _web.controllers.last;
    page.finish();
    for (var i = 0; i < 40 && !page.scripts.any((s) => s.contains('"session":"s2"')); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    expect(page.scripts.where((s) => s.contains('"session":"s2"')), isNotEmpty);
    expect(_web.controllers.first.scripts.where((s) => s.contains('"session":"s2"')), isEmpty);
  });

  testWidgets('an old main-frame error cannot cover the reopened page', (tester) async {
    await _pumpPage(tester);
    final first = _web.controllers.single;
    _islands.gone();
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('重新打开'));
    await _settle(tester);
    final second = _web.controllers.last;
    second.finish();
    await _settle(tester);
    expect(find.byType(LinearProgressIndicator), findsNothing);

    first.fail();
    await tester.pump();
    expect(find.text('页面没有打开'), findsNothing);
    expect(find.byKey(fakeWebViewKey), findsOneWidget);

    // Failures of this page still reach its error UI and retry action.
    second.fail();
    await tester.pump();
    expect(find.text('页面没有打开'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(second.loads, [_url, _url]);
    expect(first.loads, [_url]);
    first.start();
    await tester.pump();
    expect(find.text('页面没有打开'), findsOneWidget);
    second.start();
    await tester.pump();
    expect(find.text('页面没有打开'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });

  testWidgets('input arriving at page finish waits for the bridge and its queued new chat', (tester) async {
    final link = DshWebLink();
    await _pumpPage(tester, link: link);
    final page = _web.controller;
    await link.open(const DshWebTarget(newSession: true));
    page.finish();
    final result = link.compose('selected text');
    const prefix = 'window.__dshAppCompose && window.__dshAppCompose(';
    int startOf(String marker) => page.scripts.indexWhere((s) => s.startsWith(marker));
    for (var i = 0; i < 40 && (startOf(prefix) < 0 || startOf('window.__dshAppOpen &&') < 0); i++) {
      await _settle(tester);
    }
    final script = page.scripts.singleWhere((s) => s.startsWith(prefix));
    final draft = jsonDecode(script.substring(prefix.length, script.length - 2)) as Map;
    page.post('DshAppCompose', jsonEncode({'text': true, 'files': 0, 'requestId': ?draft['requestId']}));
    expect((await result).text, isTrue);
    final installed = page.scripts.indexWhere((s) => s.contains('window.__dshAppCompose ='));
    expect(installed, isNonNegative);
    final target = startOf('window.__dshAppOpen &&');
    expect(target, greaterThan(installed));
    expect(startOf(prefix), greaterThan(target));
  });

  testWidgets('an old finish cannot spend a queued target on the loading replacement', (tester) async {
    final link = DshWebLink();
    await _pumpPage(tester, link: link);
    final first = _web.controllers.single;
    _islands.gone();
    await tester.pump();
    await tester.pump();
    await link.open(const DshWebTarget(sessionId: 'pending-session'));
    await tester.tap(find.text('重新打开'));
    await _settle(tester);
    final second = _web.controllers.last;

    first.finish();
    await _settle(tester);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(second.scripts, isEmpty);

    second.finish();
    for (var i = 0; i < 40 && !second.scripts.any((s) => s.contains('"session":"pending-session"')); i++) {
      await _settle(tester);
    }
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(second.scripts.where((s) => s.contains('"session":"pending-session"')), hasLength(1));
    expect(first.scripts, isEmpty);
  });

  testWidgets('an old progress event cannot replace the new load progress', (tester) async {
    await _pumpPage(tester);
    final first = _web.controllers.single;
    _islands.gone();
    await tester.pump();
    await tester.tap(find.text('重新打开'));
    await _settle(tester);
    final second = _web.controllers.last;
    second.delegate!.onProgress!(30);
    await tester.pump();
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, 0.3);

    first.delegate!.onProgress!(90);
    await tester.pump();
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, 0.3);
    second.delegate!.onProgress!(75);
    await tester.pump();
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, 0.75);
  });

  testWidgets('closed and disposed pages ignore their remaining navigation callbacks', (tester) async {
    await _pumpPage(tester);
    final page = _web.controllers.single;
    _islands.gone();
    await tester.pump();
    await tester.pump();

    page.start();
    page.delegate!.onProgress!(80);
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    page.finish();
    page.fail();
    await _settle(tester);
    expect(page.scripts, isEmpty);
    expect(find.text('网页已关闭'), findsOneWidget);
    expect(find.text('重新打开'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    const external = NavigationRequest(url: 'https://example.org/', isMainFrame: true);
    expect(await page.delegate!.navigate!(external), NavigationDecision.prevent);
    page.start();
    page.delegate!.onProgress!(90);
    page.finish();
    page.fail();
    await _settle(tester);
    expect(page.scripts, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('back on a closed page leaves it without asking the dead WebView', (tester) async {
    usePhoneView(tester);
    await tester.pumpWidget(
      testApp(
        Builder(
          builder: (context) => Center(
            child: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => WebViewPage(url: _url, title: '网页版', dshWeb: true),
                ),
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    _web.controllers.single.finish();
    _islands.gone();
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('打开'), findsOneWidget);
  });

  testWidgets('a light / dark switch reaches the WebView', (tester) async {
    usePhoneView(tester);
    final mode = ValueNotifier(ThemeMode.light);
    await tester.pumpWidget(
      ValueListenableBuilder<ThemeMode>(
        valueListenable: mode,
        builder: (_, m, _) => testApp(
          WebViewPage(url: _url, title: '网页版', dshWeb: true),
          brightness: m == ThemeMode.dark ? Brightness.dark : Brightness.light,
        ),
      ),
    );
    await _settle(tester);
    expect(_islands.attached.single.dark, isFalse);
    mode.value = ThemeMode.dark;
    // Past the theme's cross-fade (the page keeps loading: no settling).
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(_islands.darkCalls.last, (_web.controllers.single.webViewIdentifier, true));
  });

  testWidgets('the chart preview survives too', (tester) async {
    usePhoneView(tester);
    await tester.pumpWidget(testApp(const MermaidPreviewPage(source: 'graph LR; A-->B')));
    await _settle(tester);
    final first = _web.controllers.single;
    expect(_islands.attached.single.id, first.webViewIdentifier);
    expect(first.calls.indexOf('setNavigationDelegate'), lessThan(first.calls.indexOf('loadHtmlString')));
    _islands.gone();
    await tester.pump();
    await tester.pump();
    expect(find.text('图表已关闭'), findsOneWidget);
    expect(find.byKey(fakeWebViewKey), findsNothing);
    expect(_islands.destroyed, [first.webViewIdentifier]);
    await tester.tap(find.text('重新打开'));
    await _settle(tester);
    expect(_web.controllers, hasLength(2));
    expect(_web.controllers.last.calls, contains('loadHtmlString'));
    expect(find.byKey(fakeWebViewKey), findsOneWidget);
  });

  testWidgets('WebViewPage pauses and resumes its native WebView on hide/show and route cover', (tester) async {
    usePhoneView(tester);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      testApp(
        Navigator(
          key: navigator,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => WebViewPage(url: _url, title: '网页版', dshWeb: true),
          ),
        ),
      ),
    );
    await _settle(tester);
    final page = _web.controllers.single;
    final id = page.webViewIdentifier;
    page.finish();
    await tester.pump();

    // App background hides and pauses; canonical Flutter lifecycle sequence.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(_islands.paused, [id]);
    expect(_islands.resumed, isEmpty);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(_islands.resumed, [id]);

    // Pushing a full route covers the WebView and pauses it; popping resumes it.
    navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('cover'))));
    await tester.pumpAndSettle();
    expect(_islands.paused, [id, id]);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(_islands.resumed, [id, id]);
  });

  testWidgets('WebViewPage disables live BackdropFilter on seat/side chrome and guards phone CSS re-injection', (
    tester,
  ) async {
    // Seat chrome: dshWeb with phoneLayout == false on phone width.
    usePhoneView(tester);
    await tester.pumpWidget(testApp(WebViewPage(url: _url, title: '网页版', dshWeb: true, phoneLayout: false)));
    await _settle(tester);
    expect(find.byType(BackdropFilter), findsNothing);

    // Side chrome: dshWeb with phoneLayout == true on desktop width (>= 1024).
    tester.view.physicalSize = const Size(1200 * 2, 800 * 2);
    await tester.pumpWidget(testApp(WebViewPage(url: _url, title: '网页版', dshWeb: true, phoneLayout: true)));
    await _settle(tester);
    expect(find.byType(BackdropFilter), findsNothing);

    // Phone layout script skips reassigning ~365 KB font CSS if #dsh-app-phone already exists.
    final page = _web.controllers.last;
    page.finish();
    await _settle(tester);
    final phoneCss = page.scripts.where((s) => s.contains("getElementById('dsh-app-phone')"));
    expect(phoneCss, isNotEmpty);
    expect(phoneCss.first, contains("if (document.getElementById('dsh-app-phone')) return;"));
  });
}

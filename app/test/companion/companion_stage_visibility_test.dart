// Real CompanionStage and Navigator/lifecycle delivery. The WebView platform
// records scripts; no browser renderer or native Android lifecycle is claimed.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/companion/companion_pack.dart';
import 'package:dsh_app/diagnostics/app_error_log.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/ui/companion/companion_stage.dart';
import 'package:dsh_app/ui/plugins/islands/island_platform.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import '../plugins/islands/support/fakes.dart';

class _IdentifiedController extends FakeWebViewController {
  _IdentifiedController(super.params) : webViewIdentifier = _next++;

  static int _next = 1;
  final int webViewIdentifier;
}

class _IdentifiedWebViewPlatform extends FakeWebViewPlatform {
  @override
  PlatformWebViewController createPlatformWebViewController(PlatformWebViewControllerCreationParams params) {
    final page = _IdentifiedController(params);
    controllers.add(page);
    return page;
  }
}

class _Room {
  _Room(this.root, {bool identified = false}) : web = identified ? _IdentifiedWebViewPlatform() : FakeWebViewPlatform();
  final Directory root;
  final FakeWebViewPlatform web;
  final islands = FakeIslandPlatform();
  final navigator = GlobalKey<NavigatorState>();
  final controller = CompanionStageController();
  final failures = <String>[];
  int readyCount = 0;

  FakeWebViewController get page => web.controllers.single;
  List<String> get commands => [
    for (final script in page.scripts)
      (jsonDecode(script.substring('stage.command('.length, script.length - 1)) as Map)['type'] as String,
  ];

  Future<void> open(
    WidgetTester tester, {
    AppLifecycleState lifecycle = AppLifecycleState.resumed,
    bool bare = false,
    String? viewKey,
  }) async {
    WebViewPlatform.instance = web;
    IslandPlatform.instance = islands;
    tester.binding.handleAppLifecycleStateChanged(lifecycle);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: Scaffold(
          body: CompanionStage(
            store: CompanionPackStore(root),
            controller: controller,
            bare: bare,
            viewKey: viewKey,
            events: CompanionStageEvents(
              onReady: () => readyCount++,
              onFailed: failures.add,
              onTouch: (_, _) {},
              onWake: () {},
              onMood: (_) {},
              onObject: (_) {},
              onActivity: (_) {},
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 100 && (web.controllers.isEmpty || page.loads.isEmpty); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(failures, isEmpty);
    expect(web.controllers, hasLength(1));
    expect(page.loads, hasLength(1));
  }

  void ready() =>
      page.channels['DshCompanion']!.onMessageReceived(const JavaScriptMessage(message: '{"type":"ready"}'));

  void contextLost() =>
      page.channels['DshCompanion']!.onMessageReceived(const JavaScriptMessage(message: '{"type":"contextLost"}'));

  void loading() =>
      page.channels['DshCompanion']!.onMessageReceived(const JavaScriptMessage(message: '{"type":"loading"}'));

  Future<void> cover(WidgetTester tester) async {
    unawaited(
      navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('memory')))),
    );
    await tester.pumpAndSettle();
  }

  Future<void> uncover(WidgetTester tester) async {
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
}

void main() {
  late Directory root;
  late IslandPlatform previousPlatform;
  setUp(() {
    root = Directory.systemTemp.createTempSync('companion-stage-');
    previousPlatform = IslandPlatform.instance;
  });
  tearDown(() {
    IslandPlatform.instance = previousPlatform;
    root.deleteSync(recursive: true);
  });

  testWidgets('adaptive quality follows the character instead of blurring every new model', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final heavy = _Room(root);
    await heavy.open(tester, viewKey: 'heavy');
    heavy.ready();
    heavy.page.channels['DshCompanion']!.onMessageReceived(
      const JavaScriptMessage(message: '{"type":"quality","value":0.5}'),
    );
    await tester.pump();
    await heavy.close(tester);

    final small = _Room(root);
    await small.open(tester, viewKey: 'small');
    expect(small.page.loads.single.queryParameters, isNot(contains('quality')));
    await small.close(tester);

    final same = _Room(root);
    await same.open(tester, viewKey: 'heavy');
    expect(same.page.loads.single.queryParameters['quality'], '0.50');
    await same.close(tester);
  });

  testWidgets('#1240 a transparent stage leaves chat available and records no page data', (tester) async {
    final room = _Room(root);
    await room.open(tester);
    expect(room.page.loads.single.queryParameters['checkFrame'], '1');
    room.ready();
    room.page.channels['DshCompanion']!.onMessageReceived(
      const JavaScriptMessage(message: '{"type":"emptyFrame","url":"private/page"}'),
    );
    await tester.pumpAndSettle();
    expect(find.text(tester.element(find.byType(CompanionStage)).l10n.companionBlankFrame), findsOneWidget);
    expect(appErrorLog.snapshot().last.message, 'Companion WebGL frame has no visible pixels');
    expect(room.failures, isEmpty);
    await room.close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('#2189 initial loading waits for a visible room and still times out when stuck', (tester) async {
    final room = _Room(root);
    await room.open(tester, lifecycle: AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(minutes: 1));
    expect(room.failures, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 39));
    expect(room.failures, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(room.failures, ['timeout']);
    await room.close(tester);
  });

  testWidgets('#2164 covering the room during startup suspends the timeout until it can render', (tester) async {
    final room = _Room(root);
    await room.open(tester);
    await room.cover(tester);
    await tester.pump(const Duration(minutes: 1));
    expect(room.failures, isEmpty);
    await room.uncover(tester);
    room.ready();
    await tester.pump(const Duration(minutes: 1));
    expect(room.commands, ['resume']);
    expect(room.failures, isEmpty);
    await room.close(tester);
  });

  testWidgets('#2189 model progress buys time on slow phones but a stalled load still fails', (tester) async {
    final room = _Room(root);
    await room.open(tester);
    await tester.pump(const Duration(seconds: 35));
    room.loading();
    await tester.pump(const Duration(seconds: 35));
    room.loading();
    await tester.pump(const Duration(seconds: 39));
    expect(room.failures, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(room.failures, ['timeout']);
    await room.close(tester);
  });

  testWidgets('#4157 context loss waits for a visible room before offering retry', (tester) async {
    final room = _Room(root, identified: true);
    await room.open(tester);
    room.ready();
    room.islands.calls.clear();
    room.contextLost();
    await tester.pump(const Duration(seconds: 39));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(minutes: 1));
    expect(room.failures, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 39));
    expect(room.islands.calls, ['pause', 'resume']);
    expect(room.commands, ['resume', 'pause'], reason: 'resume the WebView but not its lost WebGL renderer');
    expect(room.failures, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(room.failures, ['timeout']);
    await room.close(tester);
  });

  testWidgets('#4157 recovery, leaving and pack changes cancel pending retry prompts', (tester) async {
    final room = _Room(root);
    await room.open(tester);
    room.ready();
    room.contextLost();
    await tester.pump(const Duration(seconds: 20));
    room.ready();
    await tester.pump(const Duration(minutes: 1));
    expect(room.readyCount, 2);
    expect(room.commands, ['resume', 'pause', 'resume']);
    expect(room.failures, isEmpty);
    room.contextLost();
    await room.close(tester);
    await tester.pump(const Duration(minutes: 1));
    expect(room.failures, isEmpty);

    final next = _Room(root);
    await next.open(tester);
    next.ready();
    next.contextLost();
    await tester.runAsync(CompanionPackStore(root).remove);
    next.contextLost(); // A late callback from the retired model.
    await tester.pump(const Duration(minutes: 1));
    expect(next.failures, ['pack changed']);
    await next.close(tester);
  });

  testWidgets('a pause before ready is applied when the real stage becomes ready', (tester) async {
    final room = _Room(root);
    await room.open(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    expect(room.commands, isEmpty, reason: 'the WebView is not ready yet');
    room.ready();
    await tester.pump();
    expect(room.readyCount, 1);
    expect(room.commands, ['pause']);
    await room.close(tester);
  });

  testWidgets('a stage created while already inactive does not miss the lifecycle state', (tester) async {
    final room = _Room(root);
    // Inactive still permits a frame; hidden would prevent constructing the
    // widget, so that setup cannot test a stage's captured initial state.
    await room.open(tester, lifecycle: AppLifecycleState.inactive);
    room.ready();
    await tester.pump();
    expect(room.commands, ['pause']);
    await room.close(tester);
  });

  testWidgets('covering and uncovering the route pauses and resumes the stage', (tester) async {
    final room = _Room(root);
    await room.open(tester);
    room.ready();
    await tester.pump();
    room.page.scripts.clear();
    await room.cover(tester);
    await room.uncover(tester);
    expect(room.commands.where((type) => type != 'covered'), ['pause', 'resume']);
    await room.close(tester);
  });

  testWidgets('#1266 a sheet over the room leaves her moving without sampling its frame budget', (tester) async {
    final room = _Room(root);
    await room.open(tester);
    room.ready();
    await tester.pump();
    room.page.scripts.clear();
    unawaited(
      showModalBottomSheet<void>(
        context: room.navigator.currentContext!,
        builder: (_) => const SizedBox(height: 200, child: Text('menu')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('menu'), findsOneWidget);
    expect(room.page.scripts, ['stage.command({"type":"covered","on":true})']);
    room.navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(room.commands, ['covered', 'covered']);
    expect(room.page.scripts.last, 'stage.command({"type":"covered","on":false})');
    await room.close(tester);
  });

  testWidgets('#1274 tavern stage ready behind settings stays covered across an app pause', (tester) async {
    final room = _Room(root, identified: true);
    await room.open(tester, bare: true);
    room.islands.calls.clear();
    unawaited(
      showDialog<void>(
        context: room.navigator.currentContext!,
        builder: (_) => const AlertDialog(title: Text('settings')),
      ),
    );
    await tester.pumpAndSettle();
    room.ready();
    expect(room.commands, ['covered', 'resume']);
    expect(room.islands.calls, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(room.islands.calls, ['pause', 'resume']);
    expect(room.commands, ['covered', 'resume', 'pause', 'resume']);

    // WebGL restoration reloads the document without changing the dialog.
    room.page.scripts.clear();
    room.contextLost();
    room.ready();
    expect(room.commands, ['pause', 'covered', 'resume']);
    expect(room.page.scripts[1], 'stage.command({"type":"covered","on":true})');
    await room.uncover(tester);
    expect(room.page.scripts.last, 'stage.command({"type":"covered","on":false})');
    expect(room.islands.calls, ['pause', 'resume']);
    await room.close(tester);
  });

  testWidgets('app resume cannot resume a stage whose route is still covered', (tester) async {
    final room = _Room(root);
    await room.open(tester);
    room.ready();
    await tester.pump();
    await room.cover(tester);
    room.page.scripts.clear();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(room.commands.where((type) => type == 'resume'), isEmpty);
    await room.close(tester);
  });

  testWidgets('ready while covered keeps the latest route intent until it is exposed', (tester) async {
    final room = _Room(root);
    await room.open(tester);
    await room.cover(tester);
    room.ready();
    await tester.pump();
    await room.uncover(tester);
    expect(room.commands, ['pause', 'resume']);
    await room.close(tester);
  });

  testWidgets('an inactive room retires ongoing stage interaction until resumed', (tester) async {
    final room = _Room(root);
    await room.open(tester);
    room.ready();
    await tester.pump();
    room.page.scripts.clear();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(room.commands, ['pause', 'resume']);
    await room.close(tester);
  });

  testWidgets('a hide/show before ready keeps the most recent visible intent', (tester) async {
    final room = _Room(root);
    await room.open(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    room.ready();
    await tester.pump();
    expect(room.commands.where((type) => type == 'pause'), isEmpty);
    await room.close(tester);
  });

  testWidgets('native WebView pauses on full route cover and hidden/paused/detached, not on modal sheets or inactive', (
    tester,
  ) async {
    final room = _Room(root, identified: true);
    await room.open(tester);
    room.ready();
    await tester.pump();
    room.islands.calls.clear();

    // Modal sheet leaves native WebView running.
    unawaited(
      showModalBottomSheet<void>(
        context: room.navigator.currentContext!,
        builder: (_) => const SizedBox(height: 200, child: Text('sheet')),
      ),
    );
    await tester.pumpAndSettle();
    expect(room.islands.calls, isEmpty);
    room.navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(room.islands.calls, isEmpty);

    // Split-screen / freeform / notification shade (inactive) keeps native WebView running.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(room.islands.calls, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(room.islands.calls, isEmpty);

    // Full route cover pauses and resumes native WebView.
    await room.cover(tester);
    await room.uncover(tester);
    expect(room.islands.calls, ['pause', 'resume']);

    // Hidden / paused / detached pause native WebView; returning to inactive or resumed resumes it.
    room.islands.calls.clear();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(room.islands.calls, ['pause']);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(room.islands.calls, ['pause', 'resume']);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    await tester.pump();
    expect(room.islands.calls, ['pause', 'resume', 'pause']);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(room.islands.calls, ['pause', 'resume', 'pause', 'resume']);
    await room.close(tester);
  });
}

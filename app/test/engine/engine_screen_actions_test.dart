import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/terminal_state.dart';
import 'package:dsh_app/state/update_state.dart';
import 'package:dsh_app/ui/common/page_hero.dart';
import 'package:dsh_app/ui/engine/engine_proxy.dart';
import 'package:dsh_app/ui/engine/engine_screen.dart';
import 'package:dsh_app/ui/engine/log_view.dart';
import 'package:dsh_app/ui/onboarding/runtime_setup_page.dart';
import 'package:dsh_app/ui/shell/page_frame.dart';
import 'package:dsh_app/ui/terminal/terminal_page.dart';
import 'package:dsh_app/update/version.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../phone/support.dart' show FixedActiveHost;
import '../safe_mode/support.dart';
import '../shell/golden_harness.dart';
import '../terminal/support.dart';

class _Runtime extends RecordingRuntime {
  _Runtime(super.initial);
  final resets = <ResetKeep>[];
  @override
  Future<void> resetKeeping(ResetKeep keep) async => resets.add(keep);
}

class _TawcBridge extends FakeBridge {
  final selections = <bool>[];
  @override
  Future<void> setTawcEngine(bool enabled) async => selections.add(enabled);
}

class _Updates extends AppUpdateController {
  _Updates({required this.available});
  final bool available;
  int checks = 0;

  @override
  AppUpdateState build() =>
      AppUpdateState(loaded: true, current: AppVersion.tryParse('1.0.0+1')!, installable: available);

  @override
  Future<void> get ready async {}

  @override
  Future<UpdateCheckPhase> check() async {
    checks++;
    return UpdateCheckPhase.upToDate;
  }
}

class _Logs extends LocalRuntimeLogsController {
  @override
  List<String> build() => const [];

  void show(String line) => state = [line];
}

void main() {
  Future<_Runtime> pump(WidgetTester tester, RuntimePhase phase, {_Logs? logs, Map<String, int>? restart}) async {
    final status = RuntimeStatus(phase: phase, lastAutoRestart: restart);
    final runtime = _Runtime(LocalRuntimeState(loaded: true, status: status));
    usePhoneSurface(tester);
    await tester.pumpWidget(
      goldenApp(
        home: const EngineScreen(),
        brightness: Brightness.light,
        overrides: [
          localRuntimeProvider.overrideWith(() => runtime),
          if (logs != null) localRuntimeLogsProvider.overrideWith(() => logs),
          runtimeBridgeProvider.overrideWithValue(FakeBridge()),
          settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
        ],
      ),
    );
    await tester.pump();
    return runtime;
  }

  testWidgets('#3184 a compatibility fallback can retry tawcroot only after a deliberate stop', (tester) async {
    LocalRuntimeState fallback(RuntimePhase phase, {bool maintenance = false, bool direct = false}) =>
        LocalRuntimeState(
          loaded: true,
          status: RuntimeStatus(
            phase: phase,
            directEngineFallbackReason: 'tawcrootFailed',
            tawcFallbackExitCode: 159,
            tawcEngineAvailable: true,
            rootMaintenanceEnabled: maintenance,
            directEngineEnabled: direct,
          ),
        );

    final bridge = _TawcBridge();
    final runtime = _Runtime(fallback(RuntimePhase.running));
    usePhoneSurface(tester);
    await tester.pumpWidget(
      goldenApp(
        home: const EngineScreen(),
        brightness: Brightness.light,
        overrides: [
          operatingSystemProvider.overrideWithValue('android'),
          localRuntimeProvider.overrideWith(() => runtime),
          runtimeBridgeProvider.overrideWithValue(bridge),
          settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
        ],
      ),
    );
    await tester.pump();
    final retry = find.text('用 tawcroot 启动');
    expect(find.textContaining('tawcroot 启动失败'), findsOneWidget);
    expect(find.textContaining('退出码 159'), findsOneWidget);
    expect(retry, findsNothing);
    for (final state in [
      fallback(RuntimePhase.stopping),
      fallback(RuntimePhase.installed, maintenance: true),
      fallback(RuntimePhase.installed, direct: true),
    ]) {
      runtime.emit(state);
      await tester.pump();
      expect(retry, findsNothing);
    }
    expect(runtime.starts, isEmpty);
    expect(runtime.stops, 0);
    expect(bridge.selections, isEmpty);
    runtime.emit(fallback(RuntimePhase.installed));
    await tester.pump();
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pump();
    expect(bridge.selections, [true]);
    expect(runtime.starts, ['start']);
    expect(runtime.stops, 0);
  });

  test('#1740 a proxy can be local, IPv6 or HTTPS, but cannot carry credentials or a URL path', () {
    for (final url in ['', 'http://127.0.0.1:7890', 'http://[::1]:8080/', 'https://proxy.test', 'HTTPS://代理.测试:443']) {
      expect(validEngineProxy(url), isTrue, reason: url);
    }
    for (final url in [
      'https://user:pass@proxy.test',
      'http://user@host',
      'http://host/path',
      'http://host/path/..',
      'http://user%40host',
      'http://host\x00',
      'https://host:${'9' * 60}',
      'https://host?token=value',
      'https://host#frag',
      'http://localhost:65536',
      'http://localhost:0',
      'http://bad host',
      'http://a\\b',
      'socks://localhost',
    ]) {
      expect(validEngineProxy(url), isFalse, reason: url);
    }
  });

  testWidgets('#1740 saving, reopening and clearing a proxy only changes the next local launch', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    const key = 'engine.network_proxy';
    const proxy = 'http://127.0.0.1:7890';
    final runtime = _Runtime(const LocalRuntimeState(loaded: true, status: runningStatus));
    usePhoneSurface(tester);
    tester.view.physicalSize = const Size(360 * 2, 640 * 2);
    await tester.pumpWidget(
      goldenApp(
        home: const EngineScreen(),
        brightness: Brightness.light,
        overrides: [
          operatingSystemProvider.overrideWithValue('android'),
          localRuntimeProvider.overrideWith(() => runtime),
          localRuntimeLogsProvider.overrideWith(() => _Logs()),
          activeHostProvider.overrideWith(() => FixedActiveHost(HostRef.local)),
          hostTerminalsProvider.overrideWith((_) async => false),
          runtimeBridgeProvider.overrideWithValue(FakeBridge()),
          settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
        ],
      ),
    );
    await tester.pumpAndSettle();
    final tile = find.byType(EngineProxyTile);
    Future<void> edit() async {
      await tester.scrollUntilVisible(tile, 300, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      await Scrollable.ensureVisible(tester.element(tile), alignment: 0.5);
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pumpAndSettle();
    }

    Future<void> submit(String value) async {
      await tester.enterText(find.byType(TextField), value);
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
    }

    await edit();
    tester.view.viewInsets = const FakeViewPadding(bottom: 316 * 2);
    await tester.pumpAndSettle();
    await submit('http://user@host');
    expect(tester.takeException(), isNull);
    expect(tester.getBottomRight(find.text('保存')).dy, lessThanOrEqualTo(640 - 316));
    expect(find.byType(TextField), findsOneWidget);
    expect(prefs.containsKey(key), isFalse);
    await submit('  $proxy  ');
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    await prefs.reload();
    expect(prefs.getString(key), proxy);
    expect(find.text(proxy), findsNothing);
    await edit();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, proxy);
    await submit('');
    await prefs.reload();
    expect(prefs.containsKey(key), isFalse);
    expect(runtime.starts, isEmpty);
    expect(runtime.stops, 0);
  });

  for (final os in ['android', 'ios']) {
    testWidgets('stop on task removal is Android only ($os)', (tester) async {
      usePhoneSurface(tester);
      await tester.pumpWidget(
        goldenApp(
          home: const EngineScreen(),
          brightness: Brightness.light,
          overrides: [
            operatingSystemProvider.overrideWithValue(os),
            localRuntimeProvider.overrideWith(
              () =>
                  _Runtime(const LocalRuntimeState(loaded: true, status: RuntimeStatus(phase: RuntimePhase.installed))),
            ),
            runtimeBridgeProvider.overrideWithValue(FakeBridge()),
            settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true, stopOnTaskRemoval: true))),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final row = find.text('划掉任务时停止本机引擎');
      expect(row, os == 'android' ? findsOneWidget : findsNothing);
      await tester.scrollUntilVisible(find.text('诊断'), 300, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      expect(find.byType(EngineProxyTile), os == 'android' ? findsOneWidget : findsNothing);
    });
  }

  testWidgets('copy notice in the runtime log sheet disappears together with the sheet', (tester) async {
    usePhoneSurface(tester);
    final logs = _Logs();
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'] as String;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(
      goldenApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showRuntimeLogSheet(context, title: 'Install log'),
              child: const Text('Open logs'),
            ),
          ),
        ),
        brightness: Brightness.light,
        overrides: [localRuntimeLogsProvider.overrideWith(() => logs)],
      ),
    );
    await tester.tap(find.text('Open logs'));
    await tester.pumpAndSettle();
    logs.show('runtime ready');
    await tester.pump();
    await tester.tap(find.byTooltip('复制'));
    await tester.pumpAndSettle();
    expect(copied, 'runtime ready');
    final notice = find.text('已复制 1 行');
    expect(find.descendant(of: find.byType(BottomSheet), matching: notice), findsOneWidget);
    expect(notice.hitTestable(), findsOneWidget);
    Navigator.of(tester.element(find.byType(LogView))).pop();
    await tester.pumpAndSettle();
    expect(notice, findsNothing);
  });

  testWidgets('only a missing PRoot scratch directory gets a quieter label and copy retains stderr', (tester) async {
    const dir = 'proot-23884-RkCbPK';
    const cleanup = "proot error: can't chmod '/data/user/0/demo/cache/proot-tmp/$dir': No such file or directory";
    final denied = cleanup.replaceFirst('No such file or directory', 'Permission denied');
    final unrelated = cleanup.replaceFirst('cache/proot-tmp', 'files/home');
    final ignored = cleanup.replaceFirst(dir, 'proot-other');
    final logs = [cleanup, denied, unrelated, ignored];
    usePhoneSurface(tester);
    await tester.pumpWidget(
      goldenApp(
        home: Scaffold(body: LogView(lines: logs)),
        brightness: Brightness.light,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('PRoot 临时目录已不存在 · $dir'), findsOneWidget);
    expect(find.byTooltip(cleanup), findsOneWidget);
    for (final line in logs.skip(1)) {
      expect(find.text(line), findsOneWidget);
    }
    expect(LogActions.joined(logs), logs.join('\n'));
  });

  for (final checkable in [true, false]) {
    testWidgets('runtime versions and update check use the app update capability ($checkable)', (tester) async {
      final updates = _Updates(available: checkable);
      usePhoneSurface(tester);
      final status = RuntimeStatus(
        phase: RuntimePhase.installed,
        installedVersion: checkable
            ? 'r12-dsh0.2.2-rc.1-node24.22.1-ubuntu24.04.5-abcdef123456'
            : 'r12-dsh0.2.2-rc.1-node24.22.1-abcdef123456',
        bundledVersion: 'r17-dsh0.3.0-rc.2-node24.22.3-ubuntu24.04.5-123456abcdef',
        dshVersion: '0.3.0-rc.2',
        nodeVersion: '24.22.3',
      );
      await tester.pumpWidget(
        goldenApp(
          home: const EngineScreen(),
          brightness: Brightness.light,
          overrides: [
            localRuntimeProvider.overrideWith(() => FakeRuntime(LocalRuntimeState(loaded: true, status: status))),
            appUpdateProvider.overrideWith(() => updates),
            runtimeBridgeProvider.overrideWithValue(FakeBridge()),
            settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
          ],
        ),
      );
      await tester.pump();
      expect(tester.widget<PageHero>(find.byType(PageHero)).stats, [('v0.2.2-rc.1', 'DSH'), ('v24.22.1', 'Node.js')]);
      await tester.scrollUntilVisible(find.text('应用内置版本'), 300, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      expect(find.text('r12 · abcdef12\nDSH 0.2.2-rc.1\nNode.js 24.22.1'), findsOneWidget);
      expect(find.text('r17 · 123456ab\nDSH 0.3.0-rc.2\nNode.js 24.22.3'), findsOneWidget);
      expect(find.text('自动检查更新'), findsNothing);
      expect(updates.checks, 0);
      final check = find.text('检查更新');
      expect(check, checkable ? findsOneWidget : findsNothing);
      if (checkable) {
        expect(find.textContaining('随 App 一起更新'), findsOneWidget);
        await tester.ensureVisible(check);
        await tester.pumpAndSettle();
        await tester.tap(check);
        await tester.pumpAndSettle();
        expect(updates.checks, 1);
      }
    });
  }

  for (final host in [HostRef.local, const HostRef.ssh('other')]) {
    testWidgets('Ubuntu tools prefill a fresh local terminal only (${host.kind})', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final backend = FakeTerminalBackend(terminals: [infoJson('busy')]);
      final runtime = _Runtime(
        const LocalRuntimeState(loaded: true, status: RuntimeStatus(phase: RuntimePhase.running)),
      );
      usePhoneSurface(tester);
      await tester.pumpWidget(
        goldenApp(
          home: const EngineScreen(),
          brightness: Brightness.light,
          overrides: [
            operatingSystemProvider.overrideWithValue('android'),
            activeHostProvider.overrideWith(() => FixedActiveHost(host)),
            hostTerminalsProvider.overrideWith((_) async => true),
            ...terminalOverrides(backend),
            localRuntimeProvider.overrideWith(() => runtime),
            localRuntimeLogsProvider.overrideWith(_Logs.new),
            runtimeBridgeProvider.overrideWithValue(FakeBridge()),
            settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
          ],
        ),
      );
      await tester.pump();
      final tools = find.text('安装常用 Ubuntu 工具');
      await tester.scrollUntilVisible(find.text('诊断'), 300, scrollable: find.byType(Scrollable).first);
      if (!host.isLocal) {
        expect(tools, findsNothing);
        return;
      }
      await tester.ensureVisible(tools);
      await tester.pumpAndSettle();
      await tester.tap(tools);
      await settleTerminal(tester);
      expect(find.byType(TerminalPage), findsOneWidget);
      await settleTerminal(tester);
      expect(backend.created, hasLength(1), reason: backend.calls.join(', '));
      final id = backend.created.single['id']! as String;
      expect(backend.attachOf(id).written, 'apt-get update && apt-get install curl unzip zstd jq less file');
      expect(backend.attaches.where((a) => a.id == 'busy').every((a) => a.written.isEmpty), isTrue);
    });
  }

  testWidgets('the latest automatic restart plan stays visible beside a recovered engine log', (tester) async {
    final runtime = await pump(
      tester,
      RuntimePhase.running,
      logs: _Logs(),
      restart: {
        'at': DateTime(2026, 12, 27, 14, 35, 16).millisecondsSinceEpoch,
        'exitCode': 137,
        'attempt': 2,
        'delaySeconds': 15,
      },
    );
    await tester.scrollUntilVisible(find.textContaining('上次自动重启'), 300, scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    expect(find.textContaining('14:35:16'), findsOneWidget);
    expect(find.textContaining('退出码 137，10 分钟内第 2 次，等待 15 秒'), findsOneWidget);
    expect(runtime.starts, isEmpty);
    expect(runtime.stops, 0);
  });

  testWidgets('log batches update the terminal without rebuilding the engine page', (tester) async {
    final logs = _Logs();
    await pump(tester, RuntimePhase.installed, logs: logs);
    await tester.scrollUntilVisible(find.byType(TerminalCard), 300, scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    expect(find.textContaining('上次自动重启'), findsNothing);
    final page = tester.widget<AppPage>(find.byType(AppPage));
    for (var i = 0; i < 4; i++) {
      logs.show('line $i');
      await tester.pump();
      expect(tester.widget<AppPage>(find.byType(AppPage)), same(page));
      expect(tester.widget<TerminalCard>(find.byType(TerminalCard)).lines, ['line $i']);
    }
  });

  testWidgets('stop cancellation leaves engine running, confirmation stops', (tester) async {
    final runtime = await pump(tester, RuntimePhase.running);
    await tester.tap(find.text('停止'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(runtime.stops, 0);
    await tester.tap(find.text('停止'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '停止'));
    await tester.pumpAndSettle();
    expect(runtime.stops, 1);
  });

  testWidgets('restart stops then starts', (tester) async {
    final runtime = await pump(tester, RuntimePhase.running);
    await tester.tap(find.text('重启'));
    await tester.pumpAndSettle();
    expect(runtime.stops, 1);
    expect(runtime.starts, ['start']);
  });

  testWidgets('start while installed starts without stop', (tester) async {
    final runtime = await pump(tester, RuntimePhase.installed);
    // The capsule, not the 启动 group under it.
    await tester.tap(find.text('启动').first);
    await tester.pumpAndSettle();
    expect(runtime.stops, 0);
    expect(runtime.starts, ['start']);
  });

  Future<void> openReset(WidgetTester tester) async {
    await tester.scrollUntilVisible(find.text('重置运行环境'), 500, scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('重置运行环境'));
    await tester.pumpAndSettle();
  }

  testWidgets('reset requires confirmation and keeps ui config and skills by default', (tester) async {
    final runtime = await pump(tester, RuntimePhase.running);
    await openReset(tester);
    expect(find.textContaining('会删除对话、工作区、插件和设置，然后重新安装运行环境。'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(runtime.resets, isEmpty);
    await openReset(tester);
    // Beyond the choices: what else in /root goes with the runtime.
    expect(find.textContaining('AGENTS.md'), findsOneWidget);
    await tester.tap(find.text('删除并重置'));
    await tester.pumpAndSettle();
    expect(runtime.resets, [const ResetKeep(uiAndSkills: true)]);
  });

  testWidgets('reset options toggle by row and the summary follows them', (tester) async {
    final runtime = await pump(tester, RuntimePhase.running);
    await openReset(tester);
    final boxes = tester.widgetList<Checkbox>(find.byType(Checkbox)).map((c) => c.value).toList();
    expect(boxes, [true, false]);

    await tester.tap(find.text('保留已装插件和设置'));
    await tester.pump();
    expect(find.textContaining('会删除对话和工作区，然后重新安装运行环境。'), findsOneWidget);
    await tester.tap(find.text('保留界面配置和技能'));
    await tester.pump();
    expect(find.textContaining('会删除对话、工作区、界面配置和技能，然后重新安装运行环境。'), findsOneWidget);
    // The box itself toggles too.
    await tester.tap(find.byType(Checkbox).last);
    await tester.pump();
    await tester.tap(find.byType(Checkbox).last);
    await tester.pump();

    await tester.tap(find.text('删除并重置'));
    await tester.pumpAndSettle();
    expect(runtime.resets, [const ResetKeep(pluginsAndSettings: true)]);
  });

  testWidgets('reset options line up with the text and are equal rows', (tester) async {
    await pump(tester, RuntimePhase.running);
    await openReset(tester);
    final body = tester.getRect(find.textContaining('会删除'));
    final rows = [
      for (final label in ['保留界面配置和技能', '保留已装插件和设置'])
        tester.getRect(find.ancestor(of: find.text(label), matching: find.byType(InkWell)).first),
    ];
    final checks = tester.getRect(find.byType(Checkbox).first);
    final labels = [
      for (final l in ['保留界面配置和技能', '保留已装插件和设置']) tester.getRect(find.text(l)),
    ];
    // The 18dp box paints centred in the checkbox: its left edge is the text's.
    expect(checks.center.dx - 9, moreOrLessEquals(body.left, epsilon: 0.01));
    expect(rows[0].left, moreOrLessEquals(body.left, epsilon: 0.01));
    expect(rows[0].height, moreOrLessEquals(rows[1].height, epsilon: 0.01));
    expect(rows[0].height, greaterThanOrEqualTo(44));
    expect(rows[1].top, moreOrLessEquals(rows[0].bottom, epsilon: 0.01));
    for (var i = 0; i < 2; i++) {
      final box = tester.getRect(find.byType(Checkbox).at(i));
      expect(box.center.dy, moreOrLessEquals(rows[i].center.dy, epsilon: 0.01));
      expect(labels[i].center.dy, moreOrLessEquals(rows[i].center.dy, epsilon: 0.5));
      expect(labels[i].left, moreOrLessEquals(body.left + 18 + 12, epsilon: 0.01));
    }
  });

  test('reset summary lists what goes', () {
    expect(resetDeletes(const ResetKeep()), '对话、工作区、插件、设置、界面配置和技能');
    expect(resetDeletes(ResetKeep.suggested), '对话、工作区、插件和设置');
    expect(resetDeletes(const ResetKeep(pluginsAndSettings: true)), '对话、工作区、界面配置和技能');
    expect(resetDeletes(const ResetKeep(uiAndSkills: true, pluginsAndSettings: true)), '对话和工作区');
  });
}

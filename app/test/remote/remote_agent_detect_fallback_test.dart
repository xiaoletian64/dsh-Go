import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/remote/ssh/remote_shell.dart';
import 'package:dsh_app/remote/ssh/ssh_link.dart';
import 'package:dsh_app/remote/ssh/ssh_transport.dart';
import 'package:dsh_app/state/agent_avatar_state.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_host_state.dart';
import 'package:dsh_app/state/agent_known_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/model_channels_state.dart';
import 'package:dsh_app/ui/remote/agent_backend_section.dart';
import 'package:dsh_app/ui/remote/agent_custom_page.dart';
import 'package:dsh_app/ui/remote/agent_settings_page.dart';
import 'package:dsh_app/ui/remote/agent_sign_in_page.dart' show AgentCommandBox;
import 'package:dsh_app/ui/remote/agents_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart' show testTheme;
import '../shell/golden_harness.dart' show usePhoneSurface;

class _FakeRemoteCarrier extends DshCarrier {
  _FakeRemoteCarrier(this.handler);

  final Future<RpcResult> Function(String endpoint, Map<String, Object?> request) handler;
  final calls = <(String endpoint, Map<String, Object?> request)>[];

  @override
  String get kind => 'fake-remote-ssh-carrier';

  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    final request = Map<String, Object?>.of((args['request'] as Map?)?.cast<String, Object?>() ?? args);
    calls.add((endpoint, request));
    final reply = await handler(endpoint, request);
    if (endpoint == agentBackendsCallEndpoint) {
      return switch (reply) {
        RpcOk(:final value) => RpcOk({'ok': true, 'result': value}),
        RpcError(:final error) => RpcOk({
          'ok': false,
          'error': {
            'code': error.code.startsWith('agent-backends/')
                ? error.code.substring('agent-backends/'.length)
                : error.code,
            'message': error.message,
          },
        }),
      };
    }
    return reply;
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => Completer<DshMuxLink>().future;

  @override
  Future<void> close() async {}
}

class _FixedActiveHost extends ActiveHostController {
  _FixedActiveHost(this.host);

  final HostRef host;

  @override
  HostRef build() => host;

  @override
  void select(HostRef host) => state = host;
}

class _ProbeTransport extends Fake implements SshTransport {
  var probes = 0;

  @override
  Future<RemoteExecResult> run(String script, {Duration timeout = const Duration(seconds: 30)}) async {
    expect(script, contains('agents/host.json'));
    probes++;
    return const RemoteExecResult(0, 'DSHAPP ready\n', '');
  }
}

class _ProbeLink extends Fake implements SshHostLink {
  final remote = _ProbeTransport();

  @override
  SshHostConfig get config => const SshHostConfig(id: 'retry', name: 'pc', host: 'pc', user: 'me');

  @override
  Future<SshTransport> get transport async => remote;
}

class _SupportedOffAgentHost extends AgentHostController {
  _SupportedOffAgentHost(super.host);

  @override
  AgentHostView build() => const AgentHostView(supported: true, on: false);
}

class _UnsupportedAgentHost extends AgentHostController {
  _UnsupportedAgentHost(super.host);

  @override
  AgentHostView build() => const AgentHostView(supported: false);
}

class _LocalAvatar extends CustomAgentAvatar {
  _LocalAvatar(super.id);

  final image = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
  );

  @override
  Future<Uint8List?> build() async => image;

  @override
  Future<void> replace(Uint8List? source) async => state = AsyncData(source);
}

final class _Picture extends PlatformFile {
  _Picture(this.bytes);
  final Uint8List bytes;

  @override
  Future<Uint8List> readAsBytes() async => bytes;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Picker extends FilePickerPlatform {
  _Picker(this.image);
  final Uint8List image;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    expect(type, FileType.image);
    return _Picture(image);
  }
}

HostConnection _sshConnection(_FakeRemoteCarrier carrier, HostRef host) => HostConnection(
  client: DshClient.withCarrier(carrier),
  label: 'Mac · SSH',
  isLocal: false,
  kind: host.kind,
  hostId: host.id,
  name: 'Mac',
  hasDsh: true,
);

List<Override> _overrides(_FakeRemoteCarrier carrier, HostRef host) => [
  activeHostProvider.overrideWith(() => _FixedActiveHost(host)),
  activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_sshConnection(carrier, host))),
  agentHostProvider(host).overrideWith(() => _UnsupportedAgentHost(host)),
  modelChannelsProvider.overrideWith((ref) async => null),
];

Widget _app(Widget home, List<Override> overrides) => ProviderScope(
  overrides: overrides,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: testTheme(Brightness.light),
    locale: AppLocale.zhCN,
    supportedLocales: AppLocale.supported,
    localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
    home: home,
  ),
);

void main() {
  setUp(() {
    AppLocale.use(AppLocale.zhCN);
    SharedPreferences.setMockInitialValues({});
  });

  for (final (custom, optedOut) in [(true, false), (true, true), (false, false)]) {
    testWidgets('#4059 retry probes SSH agent host again (custom=$custom, off=$optedOut)', (tester) async {
      usePhoneSurface(tester);
      const host = HostRef.ssh('retry');
      if (optedOut) SharedPreferences.setMockInitialValues({'agent_host.on.retry': false});
      final link = _ProbeLink();
      late AgentHostController controller;
      var attempts = 0;
      final carrier = _FakeRemoteCarrier((endpoint, request) async {
        if (custom) expect(request['op'], 'custom-agents');
        await controller.connect();
        if (!custom || ++attempts == 1) {
          return const RpcError(DshRemoteException('agent-backends/unavailable', 'offline'));
        }
        return const RpcOk({'agents': []});
      });
      await tester.pumpWidget(
        _app(custom ? const AgentCustomAgentsPage() : const AgentsPage(), [
          activeHostProvider.overrideWith(() => _FixedActiveHost(host)),
          hostLinkProvider(host).overrideWithValue(link),
          activeConnectionProvider.overrideWith((ref) {
            controller = ref.watch(agentHostProvider(host).notifier);
            return AsyncData(_sshConnection(carrier, host));
          }),
        ]),
      );
      await tester.pumpAndSettle();
      await controller.connect();
      expect(link.remote.probes, optedOut ? 0 : 1, reason: 'ordinary requests still share the cached result');
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      if (custom) expect(find.text('还没有自定义 Agent'), findsOneWidget);
      expect(link.remote.probes, optedOut ? 0 : 2);
    });
  }

  group('agentDetectErrorReason', () {
    test('preserves remote, HTTP, transport, and timeout diagnostics', () {
      final zh = lookupL10n(AppLocale.zhCN);
      expect(
        agentDetectErrorReason(zh, const DshRemoteException('agent-backends/http-500', 'zsh: node: command not found')),
        'zsh: node: command not found',
      );
      expect(agentDetectErrorReason(zh, const DshHttpException(502, 'Bad Gateway')), 'HTTP 502: Bad Gateway');
      expect(
        agentDetectErrorReason(zh, const DshTransportException('agent host: AgentHostException(oldNode): 20.11.0')),
        contains('20.11.0'),
      );
      expect(agentDetectErrorReason(zh, TimeoutException('45s elapsed')), contains('45s elapsed'));
    });
  });

  const installed = {'id': 'codex', 'label': 'Codex', 'kind': 'native', 'installed': true, 'status': 'ready'};
  const list = RpcOk({
    'backends': [installed],
    'wsl': {'available': false, 'enabled': true},
  });
  RpcOk pathResult(String path) => RpcOk({
    'backend': 'codex',
    'item': {...installed, 'overridePath': path},
  });

  test('a failed refresh preserves the last successful list and the engine picker', () async {
    var fails = false;
    final carrier = _FakeRemoteCarrier(
      (endpoint, request) async =>
          fails ? const RpcError(DshRemoteException('agent-backends/offline', 'offline')) : list,
    );
    final c = ProviderContainer.test(overrides: _overrides(carrier, const HostRef.ssh('A')));
    c.listen(agentBackendsProvider, (_, _) {});
    final first = await c.read(agentBackendsProvider.future);
    expect(first!.backends.single.id, 'codex');
    fails = true;
    await c.read(agentBackendsScanProvider.notifier).rescan();
    expect(carrier.calls, hasLength(2));
    expect(c.read(agentBackendsScanProvider).snapshot?.backends.single.id, 'codex');
    expect(c.read(knownAgentsProvider).single.id, 'codex');
  });

  test('a late path response cannot undo a newer override on the same host', () async {
    final delayed = Completer<RpcResult>();
    final carrier = _FakeRemoteCarrier((endpoint, request) async {
      if (request['op'] == 'list') return list;
      return request['path'] == '/old' ? await delayed.future : pathResult('/new');
    });
    final c = ProviderContainer.test(overrides: _overrides(carrier, const HostRef.ssh('A')));
    c.listen(agentBackendsProvider, (_, _) {});
    await c.read(agentBackendsProvider.future);
    final scan = c.read(agentBackendsScanProvider.notifier);
    final old = scan.setBackendPath('codex', '/old');
    await scan.setBackendPath('codex', '/new');
    delayed.complete(pathResult('/old'));
    await old;
    expect(c.read(agentBackendsScanProvider).snapshot!.backends.single.overridePath, '/new');
    final manualKey = AgentBackendsScanController.manualPathsPrefsKey(const HostRef.ssh('A'));
    expect(jsonDecode((await SharedPreferences.getInstance()).getString(manualKey)!), {'codex': '/new'});
  });

  for (final wsl in [false, true]) {
    test('a late ${wsl ? 'WSL' : 'CLI path'} update cannot touch another host', () async {
      const a = HostRef.ssh('A');
      const b = HostRef.ssh('B');
      final delayed = Completer<RpcResult>();
      final oldHost = _FakeRemoteCarrier(
        (endpoint, request) async => request['op'] == 'list' ? list : await delayed.future,
      );
      final newHost = _FakeRemoteCarrier((endpoint, request) async => list);
      final c = ProviderContainer.test(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedActiveHost(a)),
          agentBackendsConnectionProvider.overrideWith(
            (ref) => ref.watch(activeHostProvider) == a ? _sshConnection(oldHost, a) : _sshConnection(newHost, b),
          ),
        ],
      );
      c.listen(agentBackendsProvider, (_, _) {});
      await c.read(agentBackendsProvider.future);
      final scan = c.read(agentBackendsScanProvider.notifier);
      final saving = wsl ? scan.setScanWsl(false) : scan.setBackendPath('codex', '/from-a');
      c.read(activeHostProvider.notifier).select(b);
      await c.read(agentBackendsProvider.future);
      final seen = newHost.calls.length;
      delayed.complete(wsl ? const RpcOk({'scanWsl': false}) : pathResult('/from-a'));
      await saving;
      await Future<void>.delayed(Duration.zero);
      expect(newHost.calls, hasLength(seen));
      expect(c.read(agentBackendsScanProvider).snapshot!.backends.single.overridePath, isNull);
      expect((await scan.loadManualPaths())['codex'], isNull);
    });
  }

  testWidgets('AgentBackendSection shows specific failure reason and manual config recovers per SSH host', (
    tester,
  ) async {
    usePhoneSurface(tester);
    const macHost = HostRef.ssh('mac-1');
    const otherHost = HostRef.ssh('mac-2');
    final carrier = _FakeRemoteCarrier((endpoint, request) async {
      if (request['op'] == 'backend-path-set') {
        expect(request['backend'], 'codex');
        expect(request['path'], '/opt/homebrew/bin/codex');
        return const RpcOk({
          'backend': 'codex',
          'overridePath': '/opt/homebrew/bin/codex',
          'item': {
            'id': 'codex',
            'label': 'Codex',
            'kind': 'native',
            'installed': true,
            'version': '0.177.4',
            'status': 'ready',
            'executablePath': '/opt/homebrew/bin/codex',
            'overridePath': '/opt/homebrew/bin/codex',
            'source': 'override',
          },
        });
      }
      return const RpcError(DshRemoteException('agent-backends/http-500', 'zsh: node: command not found'));
    });

    await tester.pumpWidget(
      _app(const Scaffold(body: SingleChildScrollView(child: AgentBackendSection())), _overrides(carrier, macHost)),
    );
    await tester.pumpAndSettle();

    // Detection failure shows specific error detail alongside direct manual config & custom agent actions.
    expect(find.byKey(const ValueKey('agent-detect-failed-tile')), findsOneWidget);
    expect(find.text('检测失败，点按重试'), findsOneWidget);
    expect(find.textContaining('zsh: node: command not found'), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-detect-failed-manual-path')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-detect-failed-custom-agent')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-backend-manage-tile')), findsOneWidget);

    // Manually configure Codex's executable path on this SSH host.
    await tester.tap(find.byKey(const ValueKey('agent-detect-failed-manual-path')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('manual-agent-kind-codex')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('manual-agent-path-input')), '/opt/homebrew/bin/codex');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('manual-agent-path-save')));
    await tester.pumpAndSettle();

    // Even though full list still fails, Codex is immediately recovered and saved scoped to mac-1 only.
    expect(find.byKey(const ValueKey('agent-detect-failed-tile')), findsNothing);
    expect(find.text('Codex'), findsOneWidget);
    expect(find.textContaining('0.177.4'), findsOneWidget);

    final prefs = await SharedPreferences.getInstance();
    final savedMac1 = prefs.getString(AgentBackendsScanController.manualPathsPrefsKey(macHost));
    expect(savedMac1, isNotNull);
    expect(jsonDecode(savedMac1!), {'codex': '/opt/homebrew/bin/codex'});
    expect(prefs.getString(AgentBackendsScanController.manualPathsPrefsKey(otherHost)), isNull);
  });

  testWidgets('manual path config surfaces host errors without faking success', (tester) async {
    usePhoneSurface(tester);
    const macHost = HostRef.ssh('mac-fail');
    final carrier = _FakeRemoteCarrier((endpoint, request) async {
      if (request['op'] == 'backend-path-set') {
        return const RpcError(DshRemoteException('agent-backends/bad-request', 'executable not found: /bad/claude'));
      }
      return const RpcError(DshRemoteException('agent-backends/failed', 'probe exited 127'));
    });

    await tester.pumpWidget(
      _app(const Scaffold(body: SingleChildScrollView(child: AgentBackendSection())), _overrides(carrier, macHost)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('agent-detect-failed-manual-path')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('manual-agent-path-input')), '/bad/claude');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('manual-agent-path-save')));
    await tester.pumpAndSettle();

    // Sheet remains open with the real Host error, and nothing was persisted.
    expect(find.text('executable not found: /bad/claude'), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(AgentBackendsScanController.manualPathsPrefsKey(macHost)), isNull);
  });

  for (final advertised in [false, true]) {
    testWidgets('Antigravity offers automatic install only on a supporting host (advertised=$advertised)', (
      tester,
    ) async {
      usePhoneSurface(tester);
      final backend = AgentBackendInfo.fromJson({
        'id': 'acp:agy',
        'label': 'Antigravity',
        'kind': 'acp',
        'installed': false,
        'status': 'not-installed',
        'hint': 'Install Antigravity on the host.',
        if (advertised) 'install': {'kind': 'agy-release', 'version': 'latest'},
      });
      final carrier = _FakeRemoteCarrier((_, _) async => const RpcOk({}));
      await tester.pumpWidget(
        _app(AgentSettingsPage(backendId: backend.id), [
          ..._overrides(carrier, const HostRef.ssh('agy-host')),
          agentBackendsProvider.overrideWith((ref) async => AgentBackendsSnapshot(backends: [backend], live: const [])),
        ]),
      );
      await tester.pumpAndSettle();
      expect(find.text(appL10n.agentSettingsInstall), advertised ? findsOneWidget : findsNothing);
      expect(find.text(backend.hint!), advertised ? findsNothing : findsOneWidget);
      expect(find.byKey(const ValueKey('agent-settings-rescan')), findsOneWidget);
    });
  }

  for (final (id, stale, hint, expected) in [
    ('opencode', false, 'Install OpenCode: npm i -g opencode-ai', 'npm i -g opencode-ai'),
    ('gemini', false, 'Install Gemini CLI: npm i -g @google/gemini-cli', 'npm i -g @google/gemini-cli'),
    ('qwen', true, 'Install Qwen Code: npm i -g @qwen-code/qwen-code', 'npm i -g @qwen-code/qwen-code'),
    ('gemini', true, 'npm install -g @google/gemini-cli', 'npm install -g @google/gemini-cli'),
    ('example', false, 'Install Example: npm i -g example. Run `example` to sign in.', 'npm i -g example'),
    ('custom-example', false, 'Install the Example CLI and run `example login`.', null),
  ]) {
    testWidgets('install card copies and offers only the terminal command for $id (stale=$stale)', (tester) async {
      usePhoneSurface(tester);
      final backend = AgentBackendInfo(id: 'acp:$id', label: id, acp: true, installed: false, stale: stale, hint: hint);
      final carrier = _FakeRemoteCarrier((_, _) async => const RpcOk({}));
      await tester.pumpWidget(
        _app(AgentSettingsPage(backendId: backend.id), [
          ..._overrides(carrier, const HostRef.ssh('mac-install')),
          agentBackendsProvider.overrideWith((ref) async => AgentBackendsSnapshot(backends: [backend], live: const [])),
        ]),
      );
      await tester.pumpAndSettle();
      final box = find.byType(AgentCommandBox);
      if (expected == null) {
        expect(box, findsNothing);
        expect(find.text(hint), findsOneWidget);
        return;
      }
      expect(tester.widget<AgentCommandBox>(box).command, expected);
      expect(find.descendant(of: box, matching: find.text(expected)), findsOneWidget);
      expect(find.text('在终端运行'), findsOneWidget);
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.tap(find.descendant(of: box, matching: find.byType(Icon)).first);
      await tester.pump();
      expect(copied, expected);
    });
  }

  testWidgets('AgentsPage and AgentSettingsPage show error detail and manual fallback entries on detection failure', (
    tester,
  ) async {
    usePhoneSurface(tester);
    const macHost = HostRef.ssh('mac-agents-page');
    final carrier = _FakeRemoteCarrier(
      (endpoint, request) async =>
          throw const DshTransportException('agent host: AgentHostException(oldNode): 20.11.0'),
    );

    await tester.pumpWidget(_app(const AgentsPage(), _overrides(carrier, macHost)));
    await tester.pumpAndSettle();

    expect(find.text('检测失败，点按重试'), findsOneWidget);
    expect(find.textContaining('20.11.0'), findsOneWidget);
    expect(find.byKey(const ValueKey('agents-error-manual-path')), findsOneWidget);
    expect(find.byKey(const ValueKey('agents-error-custom-agent')), findsOneWidget);

    await tester.pumpWidget(_app(const AgentSettingsPage(backendId: 'claude'), _overrides(carrier, macHost)));
    await tester.pumpAndSettle();

    expect(find.textContaining('20.11.0'), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-settings-error-manual-path')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-settings-error-custom-agent')), findsOneWidget);
  });

  testWidgets('avatar reset is local and only confirmed agent removal clears it', (tester) async {
    usePhoneSurface(tester);
    const id = 'acp:custom-omp';
    final avatar = _LocalAvatar(id);
    final original = FilePickerPlatform.instance;
    FilePickerPlatform.instance = _Picker(avatar.image);
    addTearDown(() => FilePickerPlatform.instance = original);
    final agents = [
      {
        'id': id,
        'label': 'omp',
        'command': 'omp',
        'args': ['acp'],
      },
    ];
    var allowDelete = false;
    final carrier = _FakeRemoteCarrier((endpoint, request) async {
      switch (request['op']) {
        case 'custom-agents':
          return RpcOk({'agents': agents});
        case 'custom-agent-remove':
          if (!allowDelete) return const RpcError(DshRemoteException('agent-backends/busy', 'busy'));
          agents.clear();
          return const RpcOk(null);
        default:
          return const RpcOk({'backends': []});
      }
    });
    await tester.pumpWidget(
      _app(const AgentCustomAgentsPage(), [
        ..._overrides(carrier, const HostRef.ssh('avatars')),
        agentAvatarProvider(id).overrideWith(() => avatar),
      ]),
    );
    await tester.pumpAndSettle();
    final scope = ProviderScope.containerOf(tester.element(find.byType(AgentCustomAgentsPage)));
    Future<void> choose(String action) async {
      await tester.tap(find.byType(PopupMenuButton<VoidCallback>));
      await tester.pumpAndSettle();
      expect(find.text('选择头像（仅本机）'), findsOneWidget);
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
    }

    final initialCalls = carrier.calls.length;
    await choose('恢复默认头像');
    expect(find.text('OM'), findsOneWidget);
    await choose('选择头像（仅本机）');
    expect(scope.read(agentAvatarProvider(id)).value, same(avatar.image));
    expect(carrier.calls, hasLength(initialCalls));
    for (final success in [false, true]) {
      allowDelete = success;
      await choose('删除');
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
      expect(scope.read(agentAvatarProvider(id)).value, success ? isNull : same(avatar.image));
    }
    expect(agents, isEmpty);
  });

  testWidgets('a pending custom agent removal does not survive a same-host client change', (tester) async {
    usePhoneSurface(tester);
    const host = HostRef.ssh('switch');
    const id = 'acp:custom-omp';
    final carrier = _FakeRemoteCarrier((endpoint, request) async {
      if (request['op'] == 'custom-agents') {
        return const RpcOk({
          'agents': [
            {
              'id': id,
              'label': 'omp',
              'command': 'omp',
              'args': ['acp'],
            },
          ],
        });
      }
      return const RpcOk(null);
    });
    await tester.pumpWidget(
      _app(const AgentCustomAgentsPage(), [
        ..._overrides(carrier, host),
        agentAvatarProvider(id).overrideWith(() => _LocalAvatar(id)),
      ]),
    );
    await tester.pumpAndSettle();
    final scope = ProviderScope.containerOf(tester.element(find.byType(AgentCustomAgentsPage)));
    await tester.tap(find.byType(PopupMenuButton<VoidCallback>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    scope.invalidate(activeConnectionProvider);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(carrier.calls.map((call) => call.$2['op']), ['custom-agents', 'custom-agents']);
    expect(find.byType(PopupMenuButton<VoidCallback>), findsOneWidget);
  });

  testWidgets('#3945 opting out of host MCP services persists on the new custom ACP row', (tester) async {
    usePhoneSurface(tester);
    final agents = <Map<String, Object?>>[];
    final carrier = _FakeRemoteCarrier((endpoint, request) async {
      if (request['op'] == 'custom-agents') return RpcOk({'agents': agents, 'canDisableHostMcp': true});
      expect(request['op'], 'custom-agent-add');
      final agent = {'id': 'acp:custom-only', ...Map<String, Object?>.from(request['agent']! as Map)};
      agents.add(agent);
      return RpcOk(agent);
    });
    await tester.pumpWidget(_app(const AgentCustomAgentsPage(), _overrides(carrier, const HostRef.ssh('mcp'))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加 Agent'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.first, 'ACP only');
    await tester.enterText(fields.last, 'doubao acp serve');
    await tester.pumpAndSettle();
    final toggle = find.text('使用主机 MCP 服务');
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '添加'));
    await tester.pumpAndSettle();
    expect(agents.single, {
      'id': 'acp:custom-only',
      'label': 'ACP only',
      'command': 'doubao',
      'args': ['acp', 'serve'],
      'hostMcp': false,
    });
    expect(find.text('已关闭主机 MCP 服务'), findsOneWidget);
  });

  testWidgets('#4058 ACP presets only prefill the editable command and save quoted paths intact', (tester) async {
    usePhoneSurface(tester);
    final carrier = _FakeRemoteCarrier((endpoint, request) async {
      if (request['op'] == 'custom-agents') return const RpcOk({'agents': []});
      expect(request['op'], 'custom-agent-add');
      return RpcOk({'id': 'acp:custom-copilot', ...request['agent']! as Map});
    });
    await tester.pumpWidget(_app(const AgentCustomAgentsPage(), _overrides(carrier, const HostRef.ssh('presets'))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加 Agent'));
    await tester.pumpAndSettle();
    expect(find.text('使用主机 MCP 服务'), findsNothing);
    final fields = find.byType(TextField);
    for (final (name, command) in [
      ('Goose', 'goose acp'),
      ('Kimi Code', 'kimi acp'),
      ('MiniMax Code', 'mcode acp'),
      ('Hermes', 'hermes acp'),
      ('GitHub Copilot CLI', 'copilot --acp --stdio'),
    ]) {
      await tester.tap(find.text(name).first);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(fields.first).controller!.text, name);
      expect(tester.widget<TextField>(fields.last).controller!.text, command);
    }
    expect(carrier.calls.map((call) => call.$2['op']), ['custom-agents']);
    await tester.enterText(fields.last, r'"C:\Program Files\Copilot\copilot.exe" --acp --stdio');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '添加'));
    await tester.pumpAndSettle();
    expect(carrier.calls.singleWhere((call) => call.$2['op'] == 'custom-agent-add').$2['agent'], {
      'label': 'GitHub Copilot CLI',
      'command': r'C:\Program Files\Copilot\copilot.exe',
      'args': ['--acp', '--stdio'],
    });
  });

  testWidgets('adding a custom ACP agent from failure state recovers immediately with path and launch args', (
    tester,
  ) async {
    usePhoneSurface(tester);
    const macHost = HostRef.ssh('mac-custom-acp');
    final addedAgents = <Map<String, Object?>>[];
    final carrier = _FakeRemoteCarrier((endpoint, request) async {
      switch (request['op']) {
        case 'custom-agents':
          return RpcOk({'agents': addedAgents});
        case 'custom-agent-add':
          final agent = Map<String, Object?>.from(request['agent']! as Map);
          final created = {
            'id': 'acp:custom-mac-1',
            'label': agent['label'],
            'command': agent['command'],
            'args': agent['args'],
          };
          addedAgents.add(created);
          return RpcOk(created);
        default:
          return const RpcError(DshRemoteException('agent-backends/http-500', 'detection failed on remote host'));
      }
    });

    await tester.pumpWidget(_app(const AgentsPage(), _overrides(carrier, macHost)));
    await tester.pumpAndSettle();

    // Open Custom Agents directly from the failed-detection fallback card.
    await tester.tap(find.byKey(const ValueKey('agents-error-custom-agent')));
    await tester.pumpAndSettle();
    expect(find.byType(AgentCustomAgentsPage), findsOneWidget);

    await tester.tap(find.text('添加 Agent'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'My Mac ACP');
    await tester.enterText(fields.at(1), '/opt/homebrew/bin/my-agent --acp --stdio');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '添加'));
    await tester.pumpAndSettle();

    // Custom agent was registered with absolute path + args and is visible immediately.
    expect(addedAgents.single['command'], '/opt/homebrew/bin/my-agent');
    expect(addedAgents.single['args'], ['--acp', '--stdio']);

    // Pop back to AgentsPage: the newly added custom agent is immediately usable instead of stuck on error.
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(find.text('My Mac ACP'), findsOneWidget);
    expect(find.text('检测失败，点按重试'), findsNothing);
  });

  testWidgets('AgentsPage on SSH host with agent-host off still surfaces detection error and manual fallback', (
    tester,
  ) async {
    usePhoneSurface(tester);
    const macHost = HostRef.ssh('mac-host-off');
    final carrier = _FakeRemoteCarrier(
      (endpoint, request) async =>
          const RpcError(DshRemoteException('agent-backends/http-500', 'bridge probe failed on macOS')),
    );

    await tester.pumpWidget(
      _app(const AgentsPage(), [
        activeHostProvider.overrideWith(() => _FixedActiveHost(macHost)),
        activeConnectionProvider.overrideWith((ref) => AsyncValue.data(_sshConnection(carrier, macHost))),
        agentHostProvider(macHost).overrideWith(() => _SupportedOffAgentHost(macHost)),
        modelChannelsProvider.overrideWith((ref) async => null),
      ]),
    );
    await tester.pumpAndSettle();

    expect(find.text('检测失败，点按重试'), findsOneWidget);
    expect(find.textContaining('bridge probe failed on macOS'), findsOneWidget);
    expect(find.byKey(const ValueKey('agents-error-manual-path')), findsOneWidget);
    expect(find.byKey(const ValueKey('agents-error-custom-agent')), findsOneWidget);
  });
}

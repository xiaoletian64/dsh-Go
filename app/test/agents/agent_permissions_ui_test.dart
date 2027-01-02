// Single-agent multi-backend permission UI:
// - Honest ApprovalCard (3 distinct external actions + real allowAlwaysLabel + DSH native preserved)
// - ToolGroupRow per-request offersAllowAlways gating
// - Always-visible AgentModeCapsule (calm default vs highlighted bypass with one-tap reset)
// - Honest _ModeSheet (inline error, auto-close, asleep hint, Codex phone hint, synthetic note, risky default confirm)
// - AgentConversationPanel watching agentChatControlsProvider for new & asleep chats
// - AgentSettingsPage requiring fullAccess risk confirmation before saving risky default mode.
import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_settings_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/engine_settings_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/model_channels_state.dart';
import 'package:dsh_app/state/risk_notice_store.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/chat/agent/agent_mode_sheet.dart';
import 'package:dsh_app/ui/chat/agent_chat_list.dart';
import 'package:dsh_app/ui/chat/agent_chat_screen.dart';
import 'package:dsh_app/ui/chat/tool_view.dart';
import 'package:dsh_app/ui/chat/widgets/approval_card.dart';
import 'package:dsh_app/ui/remote/agent_inventory_pages.dart';
import 'package:dsh_app/ui/remote/agent_settings_page.dart';
import 'package:dsh_app/ui/session/agent_conversation_panel.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';

class _TestRiskStore implements RiskNoticeStore {
  @override
  Future<bool> silenced(String id) async => false;

  @override
  Future<void> silence(String id) async {}
}

class _NoEngineSettings extends EngineSettingsController {
  @override
  Future<EngineSettings?> build() async => null;
}

class _FixedHost extends ActiveHostController {
  _FixedHost(this._host);
  final HostRef _host;
  @override
  HostRef build() => _host;
}

class _FixedChoice extends AgentBackendChoiceController {
  _FixedChoice(this._backend);
  final String? _backend;
  @override
  String? build() => _backend;
}

class _ScriptedAgentChat extends AgentChatController {
  _ScriptedAgentChat(this.initial, {this.setModeError});

  AgentChatView initial;
  String? setModeError;
  final setModeCalls = <String>[];
  final pendingModeCalls = <String?>[];
  final allowForSessionCalls = <String>[];

  @override
  AgentChatView build() {
    ref.keepAlive();
    return initial;
  }

  void emit(AgentChatView next) => state = next;

  @override
  Future<String?> setMode(String mode) async {
    setModeCalls.add(mode);
    if (setModeError != null) return setModeError;
    final nextCaps = state.capabilities.copyWith(mode: mode);
    state = state.withCapabilities(nextCaps);
    return null;
  }

  @override
  void setPendingMode(String? mode) {
    pendingModeCalls.add(mode);
    state = AgentChatView(
      backendId: state.backendId,
      transcript: state.transcript,
      saved: state.saved,
      pendingMode: mode,
      capabilities: state.capabilities,
    );
  }

  @override
  Future<String?> allowForSession(ApprovalRequest request) async {
    allowForSessionCalls.add(request.eventId);
    return setModeError;
  }
}

ApprovalRequest _extApproval(
  String id, {
  String? callId,
  String toolName = 'bash',
  bool allowAlways = true,
  String allowAlwaysLabel = 'Always allow git status',
}) => ApprovalRequest(
  eventId: id,
  sessionId: 's1',
  callId: callId,
  toolName: toolName,
  raw: {
    'options': [
      {'id': 'once', 'kind': 'allow-once', 'label': 'Allow once'},
      if (allowAlways) {'id': 'always', 'kind': 'allow-always', 'label': allowAlwaysLabel},
      {'id': 'reject', 'kind': 'reject', 'label': 'Reject'},
    ],
  },
);

AgentChatView _liveView(
  String backendId, {
  String mode = 'default',
  bool syntheticBypass = false,
}) => AgentChatView(
  backendId: backendId,
  session: AgentLiveSession(
    key: '$backendId/s1',
    backendId: backendId,
    sessionId: 's1',
    cwd: '/work/dsh',
    status: 'idle',
  ),
  capabilities: AgentSessionCapabilities(
    mode: mode,
    modes: agentKnownModes(backendId),
    syntheticBypass: syntheticBypass,
  ),
);

void main() {
  setUpAll(loadTestFonts);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    debugDesktop = false;
  });

  testWidgets('narrow agent approval exposes the entire tool and rule scope at large text size', (tester) async {
    usePhoneView(tester);
    tester.view.physicalSize = const Size(640, 1080);
    const tool = 'mcp__workspace__inspect_public_release_candidate_configuration';
    const rule = 'read /workspace/release/candidates/only/README.public.md';
    final request = _extApproval('long-rule', toolName: tool, allowAlwaysLabel: 'Always allow $rule');
    var approved = 0;
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
            child: ListView(
              children: [
                ApprovalCard(
                  request: request,
                  onRespond: (_, _) async {},
                  onAllowAlways: (_) async => approved++,
                  onAllowForSession: (_) async => null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await pumpFrames(tester);
    expect(tester.takeException(), isNull);
    for (final text in [tool, rule]) {
      final target = find.textContaining(text);
      expect(tester.widget<Text>(target).maxLines, isNull);
      expect(tester.getSize(target).height, greaterThan(38));
    }
    final button = find.byKey(const ValueKey('approval-allow-always'));
    await tester.ensureVisible(button);
    await tester.tap(button);
    await pumpFrames(tester);
    expect(approved, 1);
  });

  for (final backend in ['acp:agy', 'acp:custom-review', 'codex']) {
    testWidgets('inventory distinguishes supplied servers from a full list for $backend (#4191)', (tester) async {
      usePhoneView(tester);
      final acp = backend.startsWith('acp:');
      await tester.pumpWidget(
        testApp(
          overrides: [
            agentBackendsProvider.overrideWith((ref) async => null),
            agentChatProvider.overrideWith(() => _ScriptedAgentChat(_liveView(backend))),
            agentInventoryProvider.overrideWith(
              (ref, id) async => const AgentInventory(
                mcpServers: [(name: 'peers', status: 'pending', toolCount: null, scope: null)],
              ),
            ),
          ],
          Scaffold(body: AgentInventoryCard(backendId: backend)),
        ),
      );
      await pumpFrames(tester);
      expect(find.text('未读取'), acp ? findsNWidgets(2) : findsNothing);
      expect(find.text('没有'), acp ? findsNothing : findsNWidgets(2));
      expect(find.textContaining('只列出 DSH Go'), acp ? findsOneWidget : findsNothing);
      await tester.tap(find.text('MCP 服务器'));
      await pumpFrames(tester);
      expect(find.text('peers'), findsOneWidget);
      expect(find.text('已提供'), acp ? findsOneWidget : findsNothing);
      expect(find.text('连接中'), acp ? findsNothing : findsOneWidget);
      await tester.binding.handlePopRoute();
      await pumpFrames(tester);
      await tester.tap(find.text('指令文件'));
      await pumpFrames(tester);
      expect(find.text('没有指令文件'), acp ? findsNothing : findsOneWidget);
      expect(find.textContaining('只列出 DSH Go'), acp ? findsOneWidget : findsNothing);
    });
  }

  testWidgets('ApprovalCard preserves DSH native behavior and splits external actions honestly', (tester) async {
    usePhoneView(tester);

    // 1) DSH native card keeps legacy "本对话都允许" without external buttons.
    var nativeAllowAll = 0;
    const dshReq = ApprovalRequest(eventId: 'd1', sessionId: 's1', toolName: 'bash');
    await tester.pumpWidget(
      testApp(
        overrides: [riskNoticeStoreProvider.overrideWithValue(_TestRiskStore())],
        Scaffold(
          body: ApprovalCard(
            request: dshReq,
            onRespond: (_, _) async {},
            onAllowAll: (_) async => nativeAllowAll++,
          ),
        ),
      ),
    );
    expect(find.text('允许本次'), findsOneWidget);
    expect(find.text('本对话都允许'), findsOneWidget);
    expect(find.text('本对话全部放行'), findsNothing);
    expect(find.byKey(const ValueKey('approval-allow-always')), findsNothing);
    await tester.tap(find.text('本对话都允许'));
    await pumpFrames(tester);
    await tester.tap(find.byKey(const ValueKey('risk-confirm')));
    await pumpFrames(tester);
    expect(nativeAllowAll, 1);

    // 2) External agent card with offersAllowAlways shows real rule scope + session bypass with error SnackBar.
    var alwaysCount = 0;
    var sessionCount = 0;
    final extReq = _extApproval('e1', allowAlways: true, allowAlwaysLabel: 'Always allow git status');
    final toolView = ToolView.of(
      const ToolChatItem(
        callId: 'c1',
        name: 'bash',
        arguments: '{"command":"git status -sb","description":"查看工作区状态"}',
        status: ToolStatus.awaitingApproval,
      ),
    );
    await tester.pumpWidget(
      testApp(
        overrides: [riskNoticeStoreProvider.overrideWithValue(_TestRiskStore())],
        Scaffold(
          body: ApprovalCard(
            request: extReq,
            view: toolView,
            onRespond: (_, _) async {},
            onAllowAlways: (_) async => alwaysCount++,
            onAllowForSession: (_) async {
              sessionCount++;
              return 'sandbox policy refused';
            },
          ),
        ),
      ),
    );
    expect(find.text('允许本次'), findsOneWidget);
    expect(find.text('允许此类 · git status'), findsOneWidget);
    expect(find.text('本对话全部放行'), findsOneWidget);
    expect(find.text('本对话都允许'), findsNothing);

    // Tapping narrow "允许此类" does NOT open full-chat confirmation.
    await tester.tap(find.text('允许此类 · git status'));
    await pumpFrames(tester);
    expect(alwaysCount, 1);
    expect(find.byKey(const ValueKey('risk-confirm')), findsNothing);

    // Tapping "本对话全部放行" confirms via RiskNotices.allowForChat and surfaces error in SnackBar.
    await tester.tap(find.text('本对话全部放行'));
    await pumpFrames(tester);
    expect(find.byKey(const ValueKey('risk-confirm')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('risk-confirm')));
    await pumpFrames(tester);
    expect(sessionCount, 1);
    expect(find.text('sandbox policy refused'), findsOneWidget);

    // 3) External agent card WITHOUT offersAllowAlways hides "允许此类" even when callback is non-null.
    final noAlwaysReq = _extApproval('e2', allowAlways: false);
    await tester.pumpWidget(
      testApp(
        overrides: [riskNoticeStoreProvider.overrideWithValue(_TestRiskStore())],
        Scaffold(
          body: ApprovalCard(
            request: noAlwaysReq,
            onRespond: (_, _) async {},
            onAllowAlways: (_) async {},
            onAllowForSession: (_) async => null,
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('approval-allow-always')), findsNothing);
    expect(find.text('允许本次'), findsOneWidget);
    expect(find.text('本对话全部放行'), findsOneWidget);
  });

  testWidgets('ToolGroupRow gates onAllowAlways per request on offersAllowAlways', (tester) async {
    usePhoneView(tester);
    final reqNoAlways = _extApproval('p1', callId: 'c1', allowAlways: false);
    final reqWithAlways = _extApproval('p3', callId: 'c3', allowAlways: true, allowAlwaysLabel: 'Always allow npm test');
    final items = <ChatItem>[
      ToolChatItem(
        callId: 'c1',
        name: 'bash',
        arguments: '{"command":"rm -rf tmp"}',
        status: ToolStatus.awaitingApproval,
        pendingApproval: reqNoAlways,
      ),
      const ToolChatItem(
        callId: 'c2',
        name: 'read',
        arguments: '{"file_path":"README.md"}',
        status: ToolStatus.succeeded,
      ),
      ToolChatItem(
        callId: 'c3',
        name: 'bash',
        arguments: '{"command":"npm test"}',
        status: ToolStatus.awaitingApproval,
        pendingApproval: reqWithAlways,
      ),
    ];

    await tester.pumpWidget(
      testApp(
        overrides: [
          settingsProvider.overrideWith(() => TestSettings()),
          agentChatProvider.overrideWith(() => _ScriptedAgentChat(_liveView('claude'))),
        ],
        Scaffold(
          body: AgentChatList(
            items: items,
            turns: const [],
            running: true,
            onRespond: (_, _) async {},
            onAllowAlways: (_) async {},
            onAllowForSession: (_) async => null,
          ),
        ),
      ),
    );
    await pumpFrames(tester);

    // Two approval cards rendered inside the ToolGroup, but ONLY the one offering allow-always shows it.
    expect(find.byType(ApprovalCard), findsNWidgets(2));
    expect(find.byKey(const ValueKey('approval-allow-always')), findsOneWidget);
    expect(find.text('允许此类 · npm test'), findsOneWidget);
    expect(find.byKey(const ValueKey('approval-allow-session')), findsNWidgets(2));
  });

  testWidgets('AgentChatScreen always shows permission capsule and one-tap resets bypass', (tester) async {
    usePhoneView(tester);
    final controller = _ScriptedAgentChat(_liveView('claude', mode: 'default'));

    await tester.pumpWidget(
      testApp(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(HostRef.local)),
          activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(fakeConnection)),
          localConnectionProvider.overrideWith(NoLocalEngine.new),
          sessionsProvider.overrideWith(() => FakeSessions()),
          engineSettingsProvider.overrideWith(_NoEngineSettings.new),
          agentBackendsProvider.overrideWith((ref) async => null),
          agentBackendChoiceProvider.overrideWith(() => _FixedChoice('claude')),
          agentChatProvider.overrideWith(() => controller),
          settingsProvider.overrideWith(() => TestSettings()),
          riskNoticeStoreProvider.overrideWithValue(_TestRiskStore()),
        ],
        const AgentChatScreen(),
      ),
    );
    await pumpFrames(tester);

    // Default mode still shows the calm permission capsule (no longer hidden).
    final capsule = find.byType(AgentModeCapsule);
    expect(capsule, findsOneWidget);
    expect(find.descendant(of: capsule, matching: find.text('默认')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-mode-quick-reset')), findsNothing);

    // Switch live view into bypassPermissions -> warning capsule + one-tap quick reset appears.
    controller.emit(_liveView('claude', mode: 'bypassPermissions', syntheticBypass: true));
    await pumpFrames(tester);
    expect(find.descendant(of: capsule, matching: find.text('跳过权限')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-mode-quick-reset')), findsOneWidget);

    // Tapping quick-reset immediately switches back to default in one tap.
    await tester.tap(find.byKey(const ValueKey('agent-mode-quick-reset')));
    await pumpFrames(tester);
    expect(controller.setModeCalls, ['default']);
    expect(find.byKey(const ValueKey('agent-mode-quick-reset')), findsNothing);
  });

  test('local Codex starts with the two phone options and preserves an explicit host list', () async {
    debugDesktop = false;
    final local = await readAgentChatDefaults(HostRef.local, 'codex');
    expect(local.modes.map((option) => option.id), ['auto', 'full-access']);
    expect(local.mode, isNull);
    final pc = await readAgentChatDefaults(const HostRef.ssh('pc'), 'codex');
    expect(pc.modes.map((option) => option.id), ['read-only', 'auto', 'full-access']);

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('agent_defaults.local.local.codex', jsonEncode({
      'learned': true,
      'mode': 'read-only',
      'modes': [
        {'id': 'read-only', 'label': 'Explicit'},
      ],
    }));
    final learned = await readAgentChatDefaults(HostRef.local, 'codex');
    expect(learned.mode, 'read-only');
    expect(learned.modes.single.label, 'Explicit');
  });

  testWidgets('a phone shows the remote Codex host’s description of auto', (tester) async {
    usePhoneView(tester);
    debugDesktop = false;
    final view = _liveView('codex', mode: 'auto').withCapabilities(
      const AgentSessionCapabilities(
        mode: 'auto',
        modes: [AgentOption(id: 'auto', label: 'Auto', description: 'Remote workspace policy')],
      ),
    );
    await tester.pumpWidget(
      testApp(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(const HostRef.computer('pc'))),
          agentBackendsProvider.overrideWith((ref) async => null),
          agentChatProvider.overrideWith(() => _ScriptedAgentChat(view)),
        ],
        Builder(
          builder: (context) => Scaffold(
            body: FilledButton(onPressed: () => unawaited(showAgentModeSheet(context)), child: const Text('open-pc')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-pc'));
    await pumpFrames(tester);
    expect(find.text('Remote workspace policy'), findsOneWidget);
    expect(find.textContaining('手机上没有沙箱'), findsNothing);
  });

  testWidgets('_ModeSheet shows inline error on failure, auto-closes on success, and renders phone/synthetic hints', (
    tester,
  ) async {
    usePhoneView(tester);
    debugDesktop = false;

    // Codex on phone + synthetic bypass + inline error then auto-close on retry.
    final codexController = _ScriptedAgentChat(
      _liveView('codex', mode: 'full-access', syntheticBypass: true),
      setModeError: 'agent refused mode switch',
    );
    await tester.pumpWidget(
      testApp(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(HostRef.local)),
          agentBackendsProvider.overrideWith((ref) async => null),
          agentChatProvider.overrideWith(() => codexController),
          riskNoticeStoreProvider.overrideWithValue(_TestRiskStore()),
        ],
        Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => unawaited(showAgentModeSheet(context)),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await pumpFrames(tester);

    expect(find.text('手机上没有沙箱，运行命令前会问你'), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-mode-synthetic-note')), findsOneWidget);

    // Switching while failing keeps sheet open and shows inline error INSIDE the sheet.
    await tester.tap(find.text('只读'));
    await pumpFrames(tester);
    expect(find.byKey(const ValueKey('agent-mode-error')), findsOneWidget);
    expect(find.text('agent refused mode switch'), findsOneWidget);

    // Clear error and retry -> auto-closes the sheet cleanly.
    codexController.setModeError = null;
    await tester.tap(find.text('只读'));
    await pumpFrames(tester);
    expect(find.byKey(const ValueKey('agent-mode-error')), findsNothing);
    expect(find.text('手机上没有沙箱，运行命令前会问你'), findsNothing);
    expect(codexController.setModeCalls, ['read-only', 'read-only']);
  });

  testWidgets('_ModeSheet clarifies asleep-chat scope and confirms risky default save', (tester) async {
    usePhoneView(tester);
    const host = HostRef.ssh('pc-asleep-ui');
    SharedPreferences.setMockInitialValues({
      'agent_defaults.ssh.pc-asleep-ui.claude': jsonEncode({'mode': 'default'}),
    });
    final asleepController = _ScriptedAgentChat(
      AgentChatView(
        backendId: 'claude',
        saved: (sessionId: 's-sleep', cwd: '/work', title: 'Asleep'),
        pendingMode: 'bypassPermissions',
      ),
    );
    await tester.pumpWidget(
      testApp(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(host)),
          agentBackendsProvider.overrideWith((ref) async => null),
          agentChatProvider.overrideWith(() => asleepController),
          riskNoticeStoreProvider.overrideWithValue(_TestRiskStore()),
        ],
        Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => unawaited(showAgentModeSheet(context)),
                child: const Text('open-asleep'),
              ),
            ),
          ),
        ),
      ),
    );
    await pumpFrames(tester);
    await tester.tap(find.text('open-asleep'));
    await pumpFrames(tester);

    expect(find.byKey(const ValueKey('agent-mode-asleep-hint')), findsOneWidget);
    // Tapping "设为新对话默认" while current is bypassPermissions requires RiskNotices.fullAccess confirmation.
    await tester.tap(find.byKey(const ValueKey('agent-mode-set-default')));
    await pumpFrames(tester);
    expect(find.byKey(const ValueKey('risk-confirm')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('risk-confirm')));
    await pumpFrames(tester);
    final container = ProviderScope.containerOf(tester.element(find.text('open-asleep')));
    expect(container.read(agentChatDefaultsProvider('claude')).mode, 'bypassPermissions');
  });

  testWidgets('AgentConversationPanel displays and opens mode sheet on new and asleep chats', (tester) async {
    usePhoneView(tester);
    final asleepController = _ScriptedAgentChat(
      AgentChatView(
        backendId: 'claude',
        saved: (sessionId: 's-sleep', cwd: '/work', title: 'Asleep chat'),
        pendingMode: 'plan',
      ),
    );

    await tester.pumpWidget(
      testApp(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(HostRef.local)),
          activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(fakeConnection)),
          agentBackendsProvider.overrideWith((ref) async => null),
          agentChatProvider.overrideWith(() => asleepController),
          riskNoticeStoreProvider.overrideWithValue(_TestRiskStore()),
        ],
        const Scaffold(body: AgentConversationPanel()),
      ),
    );
    await pumpFrames(tester);

    final modeRow = find.byKey(const ValueKey('agent-overview-mode'));
    expect(modeRow, findsOneWidget);
    expect(find.descendant(of: modeRow, matching: find.text('计划模式')), findsOneWidget);
    await tester.tap(modeRow);
    await pumpFrames(tester);
    expect(find.byKey(const ValueKey('agent-mode-asleep-hint')), findsOneWidget);

    // Tapping the already-active mode pops the sheet cleanly without calling setMode.
    await tester.tap(find.text('计划模式').last);
    await pumpFrames(tester);
    expect(find.byKey(const ValueKey('agent-mode-asleep-hint')), findsNothing);
    expect(asleepController.setModeCalls, isEmpty);
  });

  testWidgets('AgentSettingsPage requires RiskNotices.fullAccess before saving bypass default', (tester) async {
    usePhoneView(tester);
    const host = HostRef.ssh('pc-settings-risk');
    SharedPreferences.setMockInitialValues({
      'agent_defaults.ssh.pc-settings-risk.claude': jsonEncode({'mode': 'default'}),
    });
    const snapshot = AgentBackendsSnapshot(
      backends: [
        AgentBackendInfo(
          id: 'claude',
          label: 'Claude Agent',
          acp: false,
          installed: true,
          auth: 'ok',
          version: '2.1.0',
        ),
      ],
      live: [],
    );

    await tester.pumpWidget(
      testApp(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(host)),
          activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(fakeConnection)),
          agentBackendsProvider.overrideWith((ref) async => snapshot),
          modelChannelsProvider.overrideWith((ref) async => null),
          agentApiKeysProvider.overrideWith((ref, id) async => null),
          agentInventoryProvider.overrideWith((ref, id) async => null),
          agentBackendChoiceProvider.overrideWith(() => _FixedChoice('claude')),
          riskNoticeStoreProvider.overrideWithValue(_TestRiskStore()),
        ],
        const AgentSettingsPage(backendId: 'claude'),
      ),
    );
    await pumpFrames(tester);

    await tester.scrollUntilVisible(find.text('权限模式'), 200);
    await tester.tap(find.text('权限模式'));
    await pumpFrames(tester);

    await tester.tap(find.text('跳过权限'));
    await pumpFrames(tester);

    // Must pop RiskNotices.fullAccess before saving.
    expect(find.byKey(const ValueKey('risk-confirm')), findsOneWidget);
    final container = ProviderScope.containerOf(tester.element(find.byType(AgentSettingsPage)));
    expect(container.read(agentChatDefaultsProvider('claude')).mode, 'default');

    // Confirming saves bypassPermissions.
    await tester.tap(find.byKey(const ValueKey('risk-confirm')));
    await pumpFrames(tester);
    expect(container.read(agentChatDefaultsProvider('claude')).mode, 'bypassPermissions');
  });
}

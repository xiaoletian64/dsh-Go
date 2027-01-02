// The channel center end to end against a fake Host: the official sign-in
// first and switching to and from a channel (gateway hot switch, restart
// prompt), the form (editable presets, several protocol addresses, typed
// models, the connection test, the advanced part, what is saved), the quick
// switch sheet, and every view laid out without overflow on a 375 phone and
// a 1280 window, light and dark.

import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_live_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/model_channels_state.dart';
import 'package:dsh_app/ui/remote/agent_api_key_form_page.dart';
import 'package:dsh_app/ui/remote/channels/agent_channel_sheet.dart';
import 'package:dsh_app/ui/remote/channels/channel_bits.dart';
import 'package:dsh_app/ui/remote/channels/channel_draft.dart';
import 'package:dsh_app/ui/remote/model_channel_page.dart';
import 'package:dsh_app/ui/remote/model_channels_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart' show goldenApp, loadGoldenFonts;

const _codex = ModelChannelTarget(backend: 'codex', label: 'Codex', installed: true, account: 'missing');

const _deepseek = ModelChannel(
  id: 'ds',
  name: 'DeepSeek',
  endpoints: {'anthropic': 'https://api.deepseek.com/anthropic', 'openai': 'https://api.deepseek.com'},
  models: ['deepseek-chat'],
  keyTail: '9f3c',
  fits: {'claude', 'codex'},
  transport: 'gateway',
  note: '按量计费',
);

const _relay = ModelChannel(
  id: 'relay',
  name: 'My Relay',
  endpoints: {'openai': 'https://relay.example.com/v1'},
  models: ['gpt-x'],
  keyTail: 'abcd',
  fits: {'codex'},
  transport: 'direct',
);

ModelChannels _state({String? claudeOn, String claudeAccount = 'ok'}) => ModelChannels(
  channels: [
    for (final channel in [_deepseek, _relay])
      ModelChannel(
        id: channel.id,
        name: channel.name,
        endpoints: channel.endpoints,
        models: channel.models,
        keyTail: channel.keyTail,
        fits: channel.fits,
        uses: {if (claudeOn == channel.id) 'claude'},
        transport: channel.transport,
        note: channel.note,
      ),
  ],
  targets: [
    ModelChannelTarget(
      backend: 'claude',
      label: 'Claude Code',
      installed: true,
      account: claudeAccount,
      active: claudeOn,
      liveCount: 1,
    ),
    _codex,
  ],
  gateway: const AgentGatewayStatus(
    running: true,
    port: 47821,
    routes: [AgentGatewayRoute(backend: 'claude', channelId: 'ds', channelName: 'DeepSeek', requests: 3)],
  ),
);

/// What the fake Host was asked, and what it answers.
class _Host {
  ModelChannels state = _state();
  bool hot = true;
  bool restart = false;
  bool catalogRestart = false;
  Map<String, String>? restartInstances;
  final switches = <(String backend, String? channel)>[];
  final saves = <Map<String, Object?>>[];
  final listed = <String?>[];
  final tested = <String?>[];
  Completer<List<String>>? pendingModels;
  Map<String, DiscoveredModel> details = const {};
  Completer<ModelChannel>? pendingSave;
  final dshLinks = <String>[];
  final removed = <String>[];
}

class _FakeActions extends ModelChannelActions {
  _FakeActions(this.ref, this.host) : super(ref);

  final Ref ref;
  final _Host host;

  @override
  Future<ModelChannelUseResult> switchChannel({required String backend, String? channelId, String? current}) async {
    host.switches.add((backend, channelId));
    host.state = _state(claudeOn: channelId);
    // As the real one: the listing is read again after a change.
    ref.invalidate(modelChannelsProvider);
    return ModelChannelUseResult(
      state: host.state,
      hotSwitched: host.hot,
      restartRequired: host.restart,
      catalogRestartRequired: host.catalogRestart,
      restartInstances: host.restartInstances,
    );
  }

  @override
  Future<ModelChannel> save({
    String? id,
    required String name,
    required Map<String, String> endpoints,
    required List<String> models,
    Map<String, DiscoveredModel>? modelDetails,
    String? key,
    String? piProvider,
    String note = '',
    Map<String, String> modelSlots = const {},
    String authHeader = 'auto',
    Map<String, String> headers = const {},
    Map<String, String> extraEnv = const {},
    String transport = 'gateway',
    List<String> fallbackIds = const [],
  }) async {
    host.saves.add({
      'name': name,
      'endpoints': endpoints,
      'models': models,
      'modelDetails': ?modelDetails,
      'key': key,
      'piProvider': piProvider,
      'note': note,
      'transport': transport,
      'authHeader': authHeader,
      'modelSlots': modelSlots,
      'extraEnv': extraEnv,
    });
    if (host.pendingSave case final pending?) return pending.future;
    return ModelChannel(
      id: id ?? 'new',
      name: name,
      endpoints: endpoints,
      models: models,
      modelDetails: modelDetails ?? const {},
      transport: transport,
    );
  }

  @override
  Future<void> remove(ModelChannel channel) async => host.removed.add(channel.id);

  @override
  Future<ModelChannel> giveToDsh(ModelChannel channel, String key) async {
    host.dshLinks.add(channel.id);
    return channel;
  }

  @override
  Future<ChannelModelCatalog> models(
    Map<String, String> endpoints, {
    String? key,
    String? channelId,
    String? authHeader,
    Map<String, String>? headers,
  }) async {
    host.listed.add(channelId ?? key);
    final models = await host.pendingModels?.future ?? ['deepseek-chat', 'deepseek-reasoner'];
    return (models: models, modelDetails: host.details);
  }

  @override
  Future<ModelChannelTestResult> test({
    String? channelId,
    String? protocol,
    String? baseUrl,
    String? key,
    String? model,
    String? authHeader,
    Map<String, String>? headers,
  }) async {
    host.tested.add(model);
    return const ModelChannelTestResult(ok: true, latencyMs: 128, method: 'models', modelCount: 12);
  }
}

List<Override> _overrides(_Host host, {List<AgentLiveSession> live = const []}) => [
  modelChannelsProvider.overrideWith((ref) async => host.state),
  modelChannelActionsProvider.overrideWith((ref) => _FakeActions(ref, host)),
  agentLiveProvider.overrideWith((ref) async => live),
  agentBackendsProvider.overrideWith(
    (ref) async => AgentBackendsSnapshot(
      backends: [
        AgentBackendInfo(
          id: 'claude',
          label: 'Claude Code',
          acp: false,
          installed: true,
          auth: 'ok',
          oauth: 'ok',
          activeChannel: host.state.targets.first.active == null
              ? null
              : const AgentActiveChannelSummary(id: 'ds', name: 'DeepSeek'),
        ),
      ],
      live: live,
    ),
  ),
];

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
}

/// Scrolls [finder] to the middle of the page, clear of the form's bottom bar.
Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await Scrollable.ensureVisible(tester.element(finder), alignment: 0.5);
  await _settle(tester);
}

Future<void> _pump(
  WidgetTester tester,
  Widget home,
  List<Override> overrides, {
  Size size = const Size(375, 1400),
  Brightness brightness = Brightness.light,
}) async {
  await tester.runAsync(loadGoldenFonts);
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = size * 2;
  tester.view.padding = const FakeViewPadding(top: 64, bottom: 48);
  tester.view.viewPadding = const FakeViewPadding(top: 64, bottom: 48);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(goldenApp(home: home, brightness: brightness, overrides: overrides));
  await _settle(tester);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('logic', () {
    const pi = ModelChannelTarget(backend: 'acp:pi', label: 'Pi', installed: true, many: true);
    test('pi through the gateway needs a model named; directly its provider name will do', () {
      const endpoints = {'anthropic': 'https://api.anthropic.com'};
      expect(
        channelCouldServe(pi, endpoints: endpoints, transport: 'gateway', models: const [], piProvider: 'anthropic'),
        isFalse,
      );
      expect(
        channelCouldServe(
          pi,
          endpoints: endpoints,
          transport: 'gateway',
          models: const [],
          modelSlots: {'default': 'm'},
        ),
        isTrue,
      );
      expect(
        channelCouldServe(pi, endpoints: endpoints, transport: 'direct', models: const [], piProvider: 'anthropic'),
        isTrue,
      );
      // Claude directly needs an Anthropic address; through the gateway any will do.
      expect(
        channelCouldServe(
          _state().targets.first,
          endpoints: {'openai': 'https://x.example/v1'},
          transport: 'direct',
          models: const ['m'],
        ),
        isFalse,
      );
      expect(
        channelCouldServe(
          _state().targets.first,
          endpoints: {'openai': 'https://x.example/v1'},
          transport: 'gateway',
          models: const ['m'],
        ),
        isTrue,
      );
    });

    test('DSH\'s own adapter has no channels; machine words for the sign-in are not shown', () {
      const dsh = AgentBackendInfo(id: 'acp:dsh', label: 'DSH', acp: true, installed: true, oauth: 'unknown');
      const claude = AgentBackendInfo(id: 'claude', label: 'Claude', acp: false, installed: true, oauth: 'ok');
      expect(agentHasChannels(dsh), isFalse);
      expect(agentHasChannels(claude), isTrue);
      expect(channelOauthSource(appL10n, 'keychain'), appL10n.channelOauthFromKeychain);
      expect(channelOauthSource(appL10n, 'credentials-file'), appL10n.channelOauthFromFile);
      expect(channelOauthSource(appL10n, 'something-new'), isNull);
    });
  });

  group('one agent', () {
    testWidgets('the official sign-in comes first; a gateway channel switches at once', (tester) async {
      final host = _Host();
      await _pump(tester, const ModelChannelsPage(backendId: 'claude'), _overrides(host));
      expect(find.text('Claude Code 的模型渠道'), findsWidgets);
      final official = find.byKey(const ValueKey('channel-official'));
      expect(official, findsOneWidget);
      expect(find.descendant(of: official, matching: find.text('官方登录（OAuth）')), findsOneWidget);
      expect(find.descendant(of: official, matching: find.text('已登录')), findsOneWidget);
      expect(find.descendant(of: official, matching: find.text('使用中')), findsOneWidget);
      // Only what fits Claude: the direct relay speaks OpenAI, so it is not offered.
      expect(find.byKey(const ValueKey('channel-row-ds')), findsOneWidget);
      expect(find.byKey(const ValueKey('channel-row-relay')), findsNothing);
      expect(find.text('网关'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('channel-row-ds')));
      await _settle(tester);
      expect(host.switches, [('claude', 'ds')]);
      expect(find.text('已切到 DeepSeek，下条消息生效'), findsOneWidget);
      expect(find.descendant(of: official, matching: find.text('使用中')), findsNothing);
    });

    testWidgets('Codex switches the gateway now and reloads model limits only after a restart', (tester) async {
      final host = _Host()
        ..hot = false
        ..restart = true
        ..catalogRestart = true;
      await _pump(
        tester,
        const ModelChannelsPage(backendId: 'codex'),
        _overrides(
          host,
          live: const [
            AgentLiveSession(key: 'codex/c1', backendId: 'codex', sessionId: 'c1', cwd: '/work', status: 'idle'),
          ],
        ),
      );
      await tester.tap(find.byKey(const ValueKey('channel-row-ds')));
      await _settle(tester);
      expect(host.switches, [('codex', 'ds')]);
      expect(find.text('重启 Codex 对话？'), findsOneWidget);
      expect(find.textContaining('已切到「DeepSeek」'), findsOneWidget);
      expect(find.text('仅新对话生效'), findsNothing);
      await tester.tap(find.text('稍后'));
      await _settle(tester);
      expect(find.text('网关已切换，重启 Codex 对话后更新上下文上限'), findsOneWidget);
      expect(host.switches, hasLength(1));
    });

    testWidgets('Codex restart only counts sessions still running with the previous catalog', (tester) async {
      final host = _Host()
        ..hot = false
        ..restart = true
        ..catalogRestart = true
        ..restartInstances = {'codex/old': 'first', 'codex/reopened': 'previous'};
      AgentLiveSession session(String id, String instance) => AgentLiveSession(
        key: 'codex/$id',
        instanceId: instance,
        backendId: 'codex',
        sessionId: id,
        cwd: '/work',
        status: 'running',
      );
      await _pump(
        tester,
        const ModelChannelsPage(backendId: 'codex'),
        _overrides(
          host,
          live: [session('old', 'first'), session('new', 'second'), session('reopened', 'replacement')],
        ),
      );
      await tester.tap(find.byKey(const ValueKey('channel-row-ds')));
      await _settle(tester);
      await tester.tap(find.text('立即重启'));
      await _settle(tester);
      expect(find.text('结束这个对话？'), findsOneWidget);
      expect(host.switches, [('codex', 'ds')]);
    });

    testWidgets('back to the official sign-in with sessions running asks about a restart', (tester) async {
      final host = _Host()
        ..state = _state(claudeOn: 'ds')
        ..hot = false
        ..restart = true;
      await _pump(
        tester,
        const ModelChannelsPage(backendId: 'claude'),
        _overrides(
          host,
          live: const [
            AgentLiveSession(key: 'claude/c1', backendId: 'claude', sessionId: 'c1', cwd: '/work', status: 'idle'),
          ],
        ),
      );
      await tester.tap(find.byKey(const ValueKey('channel-official')));
      await _settle(tester);
      expect(host.switches, [('claude', null)]);
      expect(find.text('重启正在进行的对话？'), findsOneWidget);
      expect(find.text('立即重启'), findsOneWidget);
      await tester.tap(find.text('仅新对话生效'));
      await _settle(tester);
      expect(find.text('已切到 官方登录，新对话生效'), findsOneWidget);
    });

    testWidgets('not signed in but on a channel: the official row still takes it back', (tester) async {
      final host = _Host()..state = _state(claudeOn: 'ds', claudeAccount: 'missing');
      await _pump(tester, const ModelChannelsPage(backendId: 'claude'), _overrides(host));
      final official = find.byKey(const ValueKey('channel-official'));
      expect(find.descendant(of: official, matching: find.text('登录')), findsOneWidget);
      await tester.tap(find.descendant(of: official, matching: find.text('官方登录（OAuth）')));
      await _settle(tester);
      expect(host.switches, [('claude', null)]);
    });

    testWidgets('a channel\'s ⋯ edits, tests and removes it', (tester) async {
      final host = _Host();
      await _pump(tester, const ModelChannelsPage(backendId: 'claude'), _overrides(host));
      await tester.tap(find.byKey(const ValueKey('channel-more-ds')));
      await _settle(tester);
      expect(find.text('编辑'), findsOneWidget);
      expect(find.text('测速'), findsOneWidget);
      expect(find.text('删除渠道'), findsOneWidget);
      await tester.tap(find.text('测速'));
      await _settle(tester);
      expect(find.text('128 ms · /models 返回 12 个模型'), findsOneWidget);
    });
  });

  testWidgets('all channels: each agent\'s route, then the gateway; an agent opens its choice', (tester) async {
    final host = _Host()..state = _state(claudeOn: 'ds');
    await _pump(tester, const ModelChannelsPage(), _overrides(host));
    expect(find.text('全部渠道'), findsOneWidget);
    expect(find.text('DeepSeek · 网关'), findsOneWidget);
    expect(find.text('2 种协议'), findsOneWidget);
    expect(find.text('本地网关'), findsOneWidget);
    expect(find.textContaining('127.0.0.1:47821'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('channel-target-claude')));
    await _settle(tester);
    expect(find.byKey(const ValueKey('channel-official')), findsOneWidget);
  });

  group('form', () {
    const pastedAccount = '{"private_key": "synthetic", "type": "service_account"}';

    testWidgets('a service account cannot be used as the standalone Gemini key', (tester) async {
      await _pump(
        tester,
        AgentApiKeyFormPage(
          backend: 'acp:agy',
          saved: AgentApiKeys.fromJson({'backend': 'acp:agy', 'keys': const <Object?>[]}),
        ),
        [agentBackendsConnectionProvider.overrideWithValue(null)],
      );
      await tester.enterText(find.byType(TextField), pastedAccount);
      await tester.tap(find.text(appL10n.commonSave));
      await _settle(tester);
      expect(find.text(appL10n.stateProviderKeyServiceAccount), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'sample-key');
      await tester.tap(find.text(appL10n.commonSave));
      await _settle(tester);
      expect(find.text(appL10n.stateProviderKeyServiceAccount), findsNothing);
    });

    for (final action in ['models-fetch', 'probe', 'user-dsh', 'save']) {
      testWidgets('a service account never goes to the host on channel $action', (tester) async {
        final host = _Host();
        await _pump(
          tester,
          ModelChannelPage(all: host.state, existing: _relay),
          _overrides(host),
          size: const Size(375, 2400),
        );
        final key = find.byKey(const ValueKey('channel-key'));
        await tester.enterText(key, pastedAccount);
        await _settle(tester);
        final button = find.byKey(ValueKey('channel-$action'));
        await tester.tap(action == 'user-dsh' ? find.descendant(of: button, matching: find.byType(Switch)) : button);
        await _settle(tester);
        expect(host.listed, isEmpty);
        expect(host.tested, isEmpty);
        expect(host.dshLinks, isEmpty);
        expect(host.saves, isEmpty);
        expect(find.textContaining(appL10n.stateProviderKeyServiceAccount, findRichText: true), findsOneWidget);
        if (action == 'models-fetch') {
          await tester.enterText(key, '');
          await _settle(tester);
          await tester.tap(button);
          await _settle(tester);
          expect(host.listed, ['relay'], reason: 'clearing the input restores the saved key');
        }
      });
    }

    testWidgets('a preset fills everything and locks nothing; several addresses, typed models, a test, saved whole', (
      tester,
    ) async {
      final host = _Host();
      await _pump(tester, ModelChannelPage(all: host.state, forBackend: 'claude'), _overrides(host));
      // DeepSeek's addresses, editable.
      final anthropic = find.byKey(const ValueKey('channel-url-anthropic'));
      expect(tester.widget<TextField>(anthropic).enabled, isTrue);
      expect(tester.widget<TextField>(anthropic).controller!.text, 'https://api.deepseek.com/anthropic');
      await tester.enterText(find.byKey(const ValueKey('channel-name')), '公司 DeepSeek');
      await tester.enterText(anthropic, 'https://relay.example.com/anthropic');

      // A custom relay starting from one address, then a second protocol.
      await tester.tap(find.byKey(const ValueKey('channel-preset-custom')));
      await _settle(tester);
      expect(find.byKey(const ValueKey('channel-url-openai')), findsNothing);
      await tester.enterText(find.byKey(const ValueKey('channel-url-anthropic')), 'https://relay.example.com');
      await tester.tap(find.byKey(const ValueKey('channel-endpoint-add-openai')));
      await _settle(tester);
      await tester.enterText(find.byKey(const ValueKey('channel-url-openai')), 'https://relay.example.com/v1');
      await tester.enterText(find.byKey(const ValueKey('channel-key')), 'sk-test-1234');

      // The relay won't list models: typed by hand instead.
      await tester.enterText(
        find.byKey(const ValueKey('channel-model-typed')),
        'claude-relay-1, claude-relay-1，claude-relay-1',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _settle(tester);
      expect(find.byKey(const ValueKey('channel-model-claude-relay-1')), findsOneWidget);

      await _reveal(tester, find.byKey(const ValueKey('channel-probe')));
      await tester.tap(find.byKey(const ValueKey('channel-probe')));
      await _settle(tester);
      expect(find.text('128 ms · /models 返回 12 个模型'), findsOneWidget);

      await _reveal(tester, find.byKey(const ValueKey('channel-advanced')));
      await tester.tap(find.byKey(const ValueKey('channel-advanced')));
      await _settle(tester);
      expect(find.text('本地网关（推荐）'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('channel-slot-opus')), 'claude-relay-opus');

      await tester.tap(find.byKey(const ValueKey('channel-save')));
      await _settle(tester);
      expect(host.saves, hasLength(1));
      final saved = host.saves.single;
      expect(saved['name'], '公司 DeepSeek');
      expect(saved['endpoints'], {'anthropic': 'https://relay.example.com', 'openai': 'https://relay.example.com/v1'});
      expect(saved['models'], ['claude-relay-1']);
      expect(saved['key'], 'sk-test-1234');
      expect(saved['transport'], 'gateway');
      expect(saved['modelSlots'], {'opus': 'claude-relay-opus'});
    });

    testWidgets('a local gateway accepts a LAN URL and its validation explains HTTP support', (tester) async {
      final host = _Host();
      await _pump(tester, ModelChannelPage(all: host.state, existing: _deepseek), _overrides(host));
      final url = find.byKey(const ValueKey('channel-url-anthropic'));
      final save = find.byKey(const ValueKey('channel-save'));
      await tester.enterText(url, 'not-an-address');
      await tester.tap(save);
      await _settle(tester);
      expect(find.textContaining('本机和内网可用 HTTP'), findsOneWidget);
      expect(host.saves, isEmpty);
      const endpoint = 'http://192.168.1.50:11434/v1';
      await tester.enterText(url, endpoint);
      await _settle(tester);
      expect(find.textContaining('本机和内网可用 HTTP'), findsNothing);
      await tester.tap(save);
      await _settle(tester);
      expect((host.saves.single['endpoints'] as Map)['anthropic'], endpoint);
      expect(host.saves.single['transport'], 'gateway');
    });

    testWidgets('editing keeps every model tier, fast and ones the form has no field for', (tester) async {
      final host = _Host();
      const tiered = ModelChannel(
        id: 'tiered',
        name: 'Tiered',
        endpoints: {'anthropic': 'https://relay.example.com'},
        models: ['m', 'backup', 'm'],
        keyTail: '1111',
        transport: 'gateway',
        modelSlots: {'opus': 'big', 'fast': 'quick', 'future-tier': 'x'},
      );
      await _pump(tester, ModelChannelPage(all: host.state, existing: tiered), _overrides(host));
      await tester.enterText(find.byKey(const ValueKey('channel-note')), '改个备注');
      await tester.tap(find.byKey(const ValueKey('channel-save')));
      await _settle(tester);
      expect(host.saves.single['models'], ['m', 'backup']);
      expect(host.saves.single['modelSlots'], {'future-tier': 'x', 'opus': 'big', 'fast': 'quick'});
      expect(host.saves.single['key'], isNull);
    });

    testWidgets('a preset whose address was edited is no longer that preset', (tester) async {
      final host = _Host();
      await _pump(tester, ModelChannelPage(all: host.state), _overrides(host));
      final chip = find.byKey(const ValueKey('channel-preset-deepseek'));
      expect(tester.widget<ChoiceChip>(find.descendant(of: chip, matching: find.byType(ChoiceChip))).selected, isTrue);
      await tester.enterText(
        find.byKey(const ValueKey('channel-url-anthropic')),
        'https://relay.example.com/anthropic',
      );
      await _settle(tester);
      expect(tester.widget<ChoiceChip>(find.descendant(of: chip, matching: find.byType(ChoiceChip))).selected, isFalse);
      await tester.enterText(find.byKey(const ValueKey('channel-key')), 'sk-test-1234');
      await tester.tap(find.byKey(const ValueKey('channel-save')));
      await _settle(tester);
      expect(host.saves.single['piProvider'], isNull);
    });

    testWidgets('a channel whose key the Host lost asks for it again', (tester) async {
      final host = _Host();
      const lost = ModelChannel(
        id: 'lost',
        name: 'Lost',
        endpoints: {'anthropic': 'https://relay.example.com'},
        models: ['m'],
        keyTail: '',
        hasKey: false,
      );
      await _pump(tester, ModelChannelPage(all: host.state, existing: lost), _overrides(host));
      expect(find.text('缺少 API Key'), findsOneWidget);
      expect(find.text('主机上找不到这条渠道的 Key，请重新填写'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('channel-save')));
      await _settle(tester);
      expect(host.saves, isEmpty);
    });

    testWidgets('an existing channel fetches its models with its saved key', (tester) async {
      final host = _Host();
      await _pump(tester, ModelChannelPage(all: host.state, existing: _deepseek), _overrides(host));
      await _reveal(tester, find.byKey(const ValueKey('channel-models-fetch')));
      await tester.tap(find.byKey(const ValueKey('channel-models-fetch')));
      await _settle(tester);
      expect(host.listed, ['ds']);
    });

    testWidgets('#4547 pending and saved model details keep explicit false and only selected IDs', (tester) async {
      const row = DiscoveredModel(
        id: 'deepseek-chat',
        name: 'Example Chat',
        contextWindow: 65536,
        maxTokens: 32768,
        tools: false,
        inputModalities: ['text', 'image'],
        outputModalities: ['text'],
        efforts: ['none', 'high'],
        defaultEffort: 'high',
      );
      final host = _Host()
        ..details = {row.id: row, 'deepseek-reasoner': const DiscoveredModel(id: 'deepseek-reasoner', tools: true)};
      await _pump(
        tester,
        ModelChannelPage(all: host.state, existing: _deepseek),
        _overrides(host),
        size: const Size(375, 2100),
      );
      await tester.tap(find.byKey(const ValueKey('channel-models-fetch')));
      await _settle(tester);
      expect(find.textContaining('Example Chat'), findsOneWidget);
      expect(find.textContaining(appL10n.channelModelNoTools), findsOneWidget);
      await tester.tap(find.text(appL10n.modelChannelModelsUse(1)));
      await _settle(tester);
      final details = find.byKey(const ValueKey('channel-model-details'));
      final summary = tester.widget<Text>(details).data!;
      expect(summary, contains(appL10n.channelModelDeclared));
      expect(summary, contains(appL10n.engineModelMaxOutput));
      expect(summary, contains('text/image'));
      expect(summary, contains('none/high (${appL10n.commonDefault})'));
      await tester.tap(find.byKey(const ValueKey('channel-save')));
      await _settle(tester);
      expect(host.saves.single['modelDetails'], {row.id: row});
      await tester.pumpWidget(const SizedBox.shrink());
      final saved = ModelChannel(
        id: 'ds',
        name: 'DeepSeek',
        endpoints: _deepseek.endpoints,
        models: [row.id],
        modelDetails: host.saves.single['modelDetails']! as Map<String, DiscoveredModel>,
      );
      await _pump(
        tester,
        ModelChannelPage(all: host.state, existing: saved),
        _overrides(host),
        size: const Size(375, 2100),
      );
      expect(tester.widget<Text>(details).data, summary);
    });

    testWidgets('#4495 unlisted channel models can be filtered and removed without clearing returned ones', (
      tester,
    ) async {
      const saved = ModelChannel(
        id: 'ds',
        name: 'DeepSeek',
        endpoints: {'openai': 'https://api.deepseek.com'},
        keyTail: '9f3c',
        models: ['retired', 'deepseek-chat', 'manual'],
        modelSlots: {'default': 'retired'},
        modelDetails: {'retired': DiscoveredModel(id: 'retired', name: 'Old model')},
      );
      final host = _Host();
      await _pump(
        tester,
        ModelChannelPage(all: host.state, existing: saved),
        _overrides(host),
        size: const Size(375, 2100),
      );
      await tester.tap(find.byKey(const ValueKey('channel-models-fetch')));
      await _settle(tester);
      final filter = find.text('${appL10n.engineModelsNotListed} (2)');
      expect(filter, findsOneWidget);
      expect(find.text('deepseek-reasoner'), findsOneWidget);
      await tester.tap(filter);
      await _settle(tester);
      expect(find.text('deepseek-reasoner'), findsNothing);
      await tester.tap(find.text(appL10n.engineProviderDeselectAll));
      await _settle(tester);
      await tester.tap(find.text(appL10n.modelChannelModelsUse(1)));
      await _settle(tester);
      expect(find.byKey(const ValueKey('channel-model-retired')), findsNothing);
      expect(find.byKey(const ValueKey('channel-model-deepseek-chat')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('channel-save')));
      await _settle(tester);
      final result = host.saves.single;
      expect(result['models'], ['deepseek-chat']);
      expect(result['modelSlots'], isEmpty);
      expect(result['modelDetails'] ?? const {}, isEmpty);
    });

    testWidgets('#4547 an ID-only refresh drops stale declarations and keeps manual settings', (tester) async {
      const old = DiscoveredModel(id: 'deepseek-chat', name: 'Retired label', tools: true);
      const custom = DiscoveredModel(id: 'manual', name: 'Custom model');
      const saved = ModelChannel(
        id: 'ds',
        name: 'DeepSeek',
        endpoints: {'openai': 'https://api.deepseek.com'},
        keyTail: '9f3c',
        models: ['deepseek-chat', 'manual'],
        modelDetails: {'deepseek-chat': old, 'manual': custom},
        extraEnv: {'DSH_GO_CODEX_MODEL_WINDOWS': '{"deepseek-chat":20000}'},
      );
      final host = _Host();
      await _pump(
        tester,
        ModelChannelPage(all: host.state, existing: saved),
        _overrides(host),
        size: const Size(375, 2100),
      );
      final details = find.byKey(const ValueKey('channel-model-details'));
      expect(tester.widget<Text>(details).data, contains('Retired label'));
      await tester.tap(find.byKey(const ValueKey('channel-models-fetch')));
      await _settle(tester);
      // The form behind the picker keeps its saved value until confirmation.
      expect(tester.widget<Text>(find.textContaining('Retired label')), same(tester.widget<Text>(details)));
      expect(find.textContaining('Custom model'), findsOneWidget);
      await tester.tap(find.text(appL10n.modelChannelModelsUse(2)));
      await _settle(tester);
      expect(details, findsNothing);
      await tester.tap(find.byKey(const ValueKey('channel-save')));
      await _settle(tester);
      final result = host.saves.single;
      expect(result['models'], ['deepseek-chat', 'manual']);
      expect(result['modelDetails'], {'manual': custom});
      expect((result['extraEnv'] as Map)['DSH_GO_CODEX_MODEL_WINDOWS'], '{"deepseek-chat":20000}');
    });

    test('#4547 changed endpoints hide old declarations and keep manual model windows', () {
      const row = DiscoveredModel(id: 'ds', contextWindow: 10000);
      final draft = ChannelDraft(
        const ModelChannel(
          id: 'custom',
          name: 'Custom',
          endpoints: {'openai': 'https://old.example'},
          models: ['ds'],
          modelDetails: {'ds': row},
          extraEnv: {'DSH_GO_CODEX_MODEL_WINDOWS': '{"ds":20000}'},
        ),
      );
      addTearDown(draft.dispose);
      expect(draft.modelDetails['ds'], row);
      draft.endpoints.single.url.text = 'https://next.example';
      expect(draft.modelDetails, isEmpty);
      draft.endpoints.single.url.text = 'https://old.example';
      expect(draft.modelDetails['ds'], row);
      expect(draft.codexWindows, {'ds': 20000});
    });

    testWidgets('a pending channel deletion only applies to the original host', (tester) async {
      final host = _Host();
      await _pump(tester, ModelChannelPage(all: host.state, existing: _deepseek), _overrides(host));
      final app = ProviderScope.containerOf(tester.element(find.byType(ModelChannelPage)));
      final remove = find.byKey(const ValueKey('channel-remove'));
      await _reveal(tester, remove);
      await tester.tap(remove);
      await _settle(tester);
      app.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
      await _settle(tester);
      await tester.tap(find.widgetWithText(FilledButton, appL10n.commonDelete));
      await _settle(tester);
      expect(host.removed, isEmpty);
    });

    testWidgets('a host switch during save never hands the typed key to the next engine', (tester) async {
      const channel = ModelChannel(
        id: 'linked',
        name: 'Linked',
        endpoints: {'responses': 'https://gw.example.com/v1'},
        models: ['first'],
        dsh: 'custom-linked',
      );
      final host = _Host()..pendingSave = Completer<ModelChannel>();
      await _pump(
        tester,
        ModelChannelPage(all: host.state, existing: channel),
        _overrides(host),
        size: const Size(375, 2200),
      );
      final app = ProviderScope.containerOf(tester.element(find.byType(ModelChannelPage)));
      await tester.enterText(find.byKey(const ValueKey('channel-key')), 'fixture-key');
      final save = find.byKey(const ValueKey('channel-save'));
      await tester.tap(save);
      await tester.pump();
      expect(host.saves, hasLength(1));
      final first = app.read(activeHostProvider);
      app.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
      await tester.pump();
      host.pendingSave!.complete(channel);
      await _settle(tester);
      expect(host.dshLinks, isEmpty);
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      app.read(activeHostProvider.notifier).select(first);
      await _settle(tester);
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
      expect(find.text('fixture-key'), findsOneWidget);
    });

    test('clearing a Codex limit restores discovery and preserves unrelated raw settings', () {
      final draft = ChannelDraft(null);
      addTearDown(draft.dispose);
      draft.setCodexWindow('alpha', 128000);
      draft.setCodexWindow('beta', 1000000);
      draft.setCodexWindow('alpha', null);
      expect(draft.codexWindows, {'beta': 1000000});
      draft.setCodexWindow('beta', null);
      expect(draft.extraEnv, isEmpty);
      draft.addPair(draft.extraEnv);
      draft.extraEnv.single.name.text = 'DSH_GO_CODEX_MODEL_WINDOWS';
      for (final raw in ['{unfinished', '[]']) {
        draft.extraEnv.single.value.text = raw;
        expect(draft.codexWindows, isNull);
        draft.setCodexWindow('beta', 500000);
        expect(draft.extraEnv.single.value.text, raw);
      }
    });

    testWidgets('editing a Codex limit preserves the model order, other limits and custom environment', (tester) async {
      const channel = ModelChannel(
        id: 'custom',
        name: 'Custom',
        endpoints: {'responses': 'https://gw.example.com/v1'},
        models: ['first', 'second'],
        modelSlots: {'default': 'slot-model'},
        extraEnv: {'NOTE': 'keep', 'DSH_GO_CODEX_MODEL_WINDOWS': '{"unlisted":500000,"first":128000}'},
        keyTail: 'abcd',
      );
      final host = _Host();
      await _pump(tester, ModelChannelPage(all: host.state, existing: channel), _overrides(host));
      final limit = find.byKey(const ValueKey('channel-limit-second'));
      await _reveal(tester, limit);
      expect(find.byKey(const ValueKey('channel-limit-slot-model')), findsOneWidget);
      expect(find.text('first · 128000'), findsOneWidget);
      await tester.tap(limit);
      await _settle(tester);
      final field = find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField));
      final apply = find.descendant(of: find.byType(AlertDialog), matching: find.byType(FilledButton));
      await tester.enterText(field, '0');
      await tester.tap(apply);
      await _settle(tester);
      expect(find.textContaining('请填写正整数'), findsOneWidget);
      await tester.enterText(field, '1000000');
      await tester.tap(apply);
      await _settle(tester);
      expect(find.text('second · 1000000'), findsOneWidget);
      final save = find.byKey(const ValueKey('channel-save'));
      await _reveal(tester, save);
      await tester.tap(save);
      await _settle(tester);
      expect(host.saves.single['models'], ['first', 'second']);
      expect(host.saves.single['modelSlots'], {'default': 'slot-model'});
      expect(host.saves.single['extraEnv'], {
        'NOTE': 'keep',
        'DSH_GO_CODEX_MODEL_WINDOWS': '{"unlisted":500000,"first":128000,"second":1000000}',
      });
    });

    testWidgets('the selected channel model and probe honor an explicit default slot', (tester) async {
      const channel = ModelChannel(
        id: 'custom',
        name: 'Custom',
        endpoints: {'responses': 'https://gw.example.com/v1'},
        models: ['first', 'second'],
        modelSlots: {'default': 'second'},
        keyTail: 'abcd',
      );
      final host = _Host();
      await _pump(
        tester,
        ModelChannelPage(all: host.state, existing: channel),
        _overrides(host),
        size: const Size(375, 2200),
      );
      await tester.tap(find.byKey(const ValueKey('channel-probe')));
      await _settle(tester);
      expect(host.tested, ['second']);
      await tester.tap(find.byKey(const ValueKey('channel-model-first')));
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('channel-probe')));
      await _settle(tester);
      expect(host.tested, ['second', 'first']);
      await tester.tap(find.byKey(const ValueKey('channel-save')));
      await _settle(tester);
      expect(host.saves.single['modelSlots'], {'default': 'first'});
    });

    testWidgets('a listing from before an address round trip cannot replace a newer request', (tester) async {
      final old = Completer<List<String>>(), fresh = Completer<List<String>>();
      final host = _Host()..pendingModels = old;
      await _pump(
        tester,
        ModelChannelPage(all: host.state, existing: _deepseek),
        _overrides(host),
        size: const Size(375, 2200),
      );
      final fetch = find.byKey(const ValueKey('channel-models-fetch'));
      final url = find.byKey(const ValueKey('channel-url-anthropic'));
      await tester.tap(fetch);
      await _settle(tester);
      await tester.enterText(url, 'https://new.example.com');
      await _settle(tester);
      await tester.enterText(url, _deepseek.endpoints['anthropic']!);
      await _settle(tester);
      host.pendingModels = fresh;
      await tester.tap(fetch);
      await _settle(tester);
      old.complete(['old-model']);
      await _settle(tester);
      expect(find.text('old-model'), findsNothing);
      fresh.complete(['fresh-model']);
      await _settle(tester);
      expect(find.text('fresh-model'), findsOneWidget);
    });

    testWidgets('changing the channel address discards the previous probe and late model listing', (tester) async {
      final host = _Host()..pendingModels = Completer<List<String>>();
      await _pump(
        tester,
        ModelChannelPage(all: host.state, existing: _deepseek),
        _overrides(host),
        size: const Size(375, 2200),
      );
      await tester.tap(find.byKey(const ValueKey('channel-probe')));
      await _settle(tester);
      expect(find.text('128 ms · /models 返回 12 个模型'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('channel-models-fetch')));
      await _settle(tester);
      expect(host.listed, ['ds']);

      await tester.enterText(find.byKey(const ValueKey('channel-url-anthropic')), 'https://new.example.com');
      await _settle(tester);
      host.pendingModels!.complete(['old-model']);
      await _settle(tester);
      expect(find.text('old-model'), findsNothing);
      expect(find.text('128 ms · /models 返回 12 个模型'), findsNothing);

      host.pendingModels = null;
      await tester.tap(find.byKey(const ValueKey('channel-models-fetch')));
      await _settle(tester);
      expect(find.text('deepseek-reasoner'), findsOneWidget);
    });

    testWidgets('an address that is not one keeps the form from saving', (tester) async {
      final host = _Host();
      await _pump(tester, ModelChannelPage(all: host.state), _overrides(host));
      await tester.tap(find.byKey(const ValueKey('channel-preset-custom')));
      await _settle(tester);
      await tester.enterText(find.byKey(const ValueKey('channel-url-anthropic')), 'not a url');
      await tester.tap(find.byKey(const ValueKey('channel-save')));
      await _settle(tester);
      expect(host.saves, isEmpty);
      expect(find.text('至少要一个模型：拉取或手动添加'), findsOneWidget);
    });
  });

  testWidgets('the quick sheet switches and closes', (tester) async {
    final host = _Host();
    await _pump(
      tester,
      Consumer(
        builder: (context, ref, _) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => showAgentChannelSheet(context, ref, 'claude'),
              child: const Text('open'),
            ),
          ),
        ),
      ),
      _overrides(host),
    );
    await tester.tap(find.text('open'));
    await _settle(tester);
    expect(find.text('Claude Code 走哪条路'), findsOneWidget);
    expect(find.byKey(const ValueKey('channel-official')), findsOneWidget);
    expect(find.byKey(const ValueKey('channel-more-ds')), findsNothing);
    expect(find.text('管理与新增渠道'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('channel-row-ds')));
    await _settle(tester);
    expect(host.switches, [('claude', 'ds')]);
    expect(find.text('Claude Code 走哪条路'), findsNothing);
  });

  group('no overflow', () {
    for (final (name, size) in [('phone 375', const Size(375, 812)), ('desktop 1280', const Size(1280, 800))]) {
      for (final brightness in Brightness.values) {
        testWidgets('$name ${brightness.name}', (tester) async {
          final host = _Host()..state = _state(claudeOn: 'ds');
          for (final home in <Widget>[
            const ModelChannelsPage(),
            const ModelChannelsPage(backendId: 'claude'),
            ModelChannelPage(all: host.state, existing: _deepseek),
            ModelChannelPage(all: host.state),
          ]) {
            await _pump(tester, home, _overrides(host), size: size, brightness: brightness);
            expect(tester.takeException(), isNull);
          }
        });
      }
    }
  });
}

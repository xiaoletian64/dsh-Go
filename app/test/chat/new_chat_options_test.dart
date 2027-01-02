// The new chat's preset and permission chips: what they show before any
// pick, what a pick holds, and that the first send applies both to the new
// session before its prompt — and does not send under defaults the person
// did not choose when applying fails, not even after a restart.

import 'dart:async';

import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart' show currentSessionProvider;
import 'package:dsh_app/state/models_state.dart' show pendingModelProvider;
import 'package:dsh_app/state/new_chat_modes.dart';
import 'package:dsh_app/state/features_state.dart'
    show PermissionOption, PermissionState, agentPresetsProvider, permissionStateProvider;
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/empty_actions.dart';
import 'package:dsh_app/ui/chat/model_sheet.dart' show ModelChip;
import 'package:dsh_app/ui/chat/new_chat_options.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/composer_fakes.dart' show FakeRpcCarrier;
import 'support/harness.dart';

/// A Host with three presets (one hidden from new chats) and three
/// permission presets; commands succeed unless [failPermission] says not.
class _Host {
  _Host({bool companionDefault = false, bool defaultGone = false})
    : presets = [
        {'id': 'standard', 'isDefault': !companionDefault && !defaultGone},
        {'id': 'minimal'},
        {'id': 'dsh-go-companion-full', 'name': 'Companion', 'isDefault': companionDefault},
      ];

  /// What `agentPresets/list` answers (a test may change it).
  List<Map<String, Object?>> presets;
  var failPermission = false;
  late final carrier = FakeRpcCarrier({
    'agentPresets/list': (_) => {'presets': presets},
    'permissionPresets/catalog': (_) => {
      'options': [
        {'value': 'read-only', 'name': 'Read only'},
        {'value': 'workspace-write', 'name': 'Workspace write'},
        {'value': 'danger-full-access', 'name': 'Full access'},
      ],
      'defaultPreset': 'workspace-write',
    },
    'settings/describe': (_) => {'namespaces': <Object?>[]},
    'agentPresets/select': (args) => args['agentPreset'],
    'commands/execute': (args) => {
      'commandId': 'c1',
      'result': {'kind': failPermission ? 'error' : 'success', 'text': failPermission ? 'refused' : 'ok'},
    },
  });
  late final connection = HostConnection(client: DshClient.withCarrier(carrier), isLocal: true);

  List<Map<String, Object?>> calls(String endpoint) => carrier.argsOf(endpoint);
}

Future<void> _pump(WidgetTester tester, ChatHarness harness, _Host host) async {
  usePhoneView(tester);
  mockClipboard(tester);
  await tester.pumpWidget(
    testApp(
      const ChatScreen(),
      overrides: [
        activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(host.connection)),
        ...harness.overrides.skip(1),
      ],
    ),
  );
  await pumpFrames(tester, 8);
}

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(ChatScreen)), listen: false);

Future<void> _pick(WidgetTester tester, String chip, String row) async {
  await tester.tap(find.text(chip));
  await pumpFrames(tester, 6);
  await tester.tap(find.text(row).last);
  await pumpFrames(tester, 6);
}

Future<void> _send(WidgetTester tester, String text) async {
  await tester.enterText(find.byType(TextField), text);
  await tester.pump();
  await tester.tap(find.byIcon(AppIcons.send));
  await pumpFrames(tester, 8);
}

class _SafeRuntime extends StaticRuntime {
  @override
  LocalRuntimeState build() => const LocalRuntimeState(
    loaded: true,
    status: RuntimeStatus(phase: RuntimePhase.running, mode: EngineMode.safe),
  );
}

Future<void> _failCreate(WidgetTester tester, ChatHarness harness, {String invalid = 'standard'}) async {
  final gate = harness.sessions.gate = Completer<void>();
  await _send(tester, '保留草稿');
  gate.completeError(DshRemoteException('agent-preset/invalid', 'plugin not loaded', {'agentPreset': invalid}));
  harness.sessions.gate = null;
  await pumpFrames(tester, 8);
}

class _SshTarget extends ActiveHostController {
  @override
  HostRef build() => const HostRef.ssh('pc');
}

class _Connection extends Notifier<HostConnection> {
  @override
  HostConnection build() => _Host().connection;

  void use(_Host host) =>
      state = HostConnection(client: host.connection.client, isLocal: false, kind: HostKind.ssh, hostId: 'pc');
}

final _connection = NotifierProvider<_Connection, HostConnection>(_Connection.new);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  setUpAll(() async {
    await loadTestFonts();
    tipStart = (_) => 0;
  });

  testWidgets('an SSH permission chip and its picker use only the remote preset', (tester) async {
    final host = _Host();
    final connection = HostConnection(client: host.connection.client, isLocal: false, kind: HostKind.ssh, hostId: 'pc');
    addTearDown(connection.client.close);
    await tester.pumpWidget(
      testApp(
        const Scaffold(body: NewChatOptions()),
        overrides: [
          activeConnectionProvider.overrideWithValue(AsyncData(connection)),
          activeHostProvider.overrideWith(_SshTarget.new),
          for (final item in ChatHarness(newChatCatalogs: true).overrides)
            if (item.origin != activeConnectionProvider && item.origin != activeHostProvider) item,
        ],
      ),
    );
    await pumpFrames(tester, 6);
    final chip = find.byKey(const ValueKey('new-chat-permission'));
    final container = ProviderScope.containerOf(tester.element(chip), listen: false);
    await tester.tap(chip);
    await pumpFrames(tester, 6);
    expect(find.text('完全权限'), findsOneWidget);
    expect(container.exists(localRuntimeProvider), isFalse);
  });

  testWidgets('an edited SSH account cannot inherit the old permission or its receipt', (tester) async {
    usePhoneView(tester);
    mockClipboard(tester);
    final harness = ChatHarness(session: 'same');
    final bob = _Host();
    bob.carrier.handlers['permissionPresets/set'] = (args) => {'currentValue': 'danger-full-access'};
    await tester.pumpWidget(
      testApp(
        const ChatScreen(),
        overrides: [
          activeConnectionProvider.overrideWith((ref) => AsyncData<HostConnection?>(ref.watch(_connection))),
          for (final item in harness.overrides)
            if (item.origin != activeConnectionProvider && item.origin != activeHostProvider) item,
          activeHostProvider.overrideWith(_SshTarget.new),
        ],
      ),
    );
    await pumpFrames(tester);
    final scope = _container(tester);
    final hosts = scope.read(hostsProvider.notifier);
    const config = SshHostConfig(id: 'pc', name: 'pc', host: 'fixture.invalid', user: 'alice');
    await hosts.saveSsh(config);
    scope.read(_connection.notifier).use(_Host());
    await pumpFrames(tester);
    final alice = scope.read(chatDraftOwnerProvider);
    final setups = scope.read(owedSetupsProvider.notifier);
    await setups.ready;
    const owed = OwedSetup(permission: 'danger-full-access');
    setups.put(alice, 'same', owed);
    await hosts.saveSsh(config.copyWith(user: 'bob'));
    scope.read(_connection.notifier).use(bob);
    await pumpFrames(tester);
    final current = scope.read(chatDraftOwnerProvider);
    expect(current.sshTarget, isNot(alice.sshTarget));
    expect(scope.read(currentSessionProvider), 'same');
    await _send(tester, '仅发文字');
    expect(bob.calls('permissionPresets/set'), isEmpty);
    expect(bob.calls('commands/execute'), isEmpty);
    expect(harness.controllers['same']!.sent, ['仅发文字']);
    expect(setups.of(alice, 'same'), owed);

    setups.put(current, 'same', owed);
    setups.settled(alice, 'same', permission: owed.permission);
    expect(setups.of(current, 'same'), owed);
    expect(setups.of(alice, 'same'), isNull);
  });

  testWidgets('invalid preset in safe mode: change this draft only and send once on user request', (tester) async {
    final host = _Host();
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true, runtime: _SafeRuntime.new);
    await _pump(tester, harness, host);
    final scope = _container(tester);
    const model = ModelSelection(provider: 'deepseek', model: 'deepseek-flash');
    scope.read(pendingModelProvider.notifier).select(model);
    tester
        .state<EditableTextState>(find.descendant(of: find.byType(TextField), matching: find.byType(EditableText)))
        .insertContent(KeyboardInsertedContent(mimeType: 'image/png', uri: 'content://test/image', data: tinyPng));
    await tester.pump();
    await _failCreate(tester, harness);
    expect(find.text('新建对话失败：当前预设里有插件没加载成功'), findsOneWidget);
    await tester.tap(find.text('更改'));
    await pumpFrames(tester, 6);
    expect(find.text('这次对话的预设'), findsOneWidget);
    expect(find.text('不可用'), findsOneWidget);
    expect(find.text('Companion'), findsNothing);
    await tester.tap(find.text('极简模式').last);
    await pumpFrames(tester, 6);
    expect(scope.read(pendingNewChatModesProvider).preset, 'minimal');
    expect(scope.read(pendingModelProvider), same(model));
    expect(find.text('保留草稿'), findsOneWidget);
    expect(find.text('更改'), findsNothing);
    expect(harness.sessions.createdPresets, [null]);
    expect(harness.controllers, isEmpty);
    await tester.tap(find.byIcon(AppIcons.send));
    await pumpFrames(tester, 8);
    expect(harness.sessions.createdPresets, [null, 'minimal']);
    final chat = harness.controllers['fresh']!;
    expect(chat.sent, ['保留草稿']);
    expect(chat.sentAttachments.single, hasLength(1));
    expect(chat.models.single.model, model.model);
    expect(host.calls('settings/update'), isEmpty);
    expect(host.calls('agentPresets/select'), isEmpty);
    expect(host.calls('commands/execute'), isEmpty);
    expect(scope.read(pendingNewChatModesProvider).isEmpty, isTrue);
  });

  testWidgets('invalid preset recovery ignores cancellation and late picks in another new chat', (tester) async {
    final harness = ChatHarness(newChatCatalogs: true);
    await _pump(tester, harness, _Host());
    await _failCreate(tester, harness);
    final scope = _container(tester);
    await tester.tap(find.text('更改'));
    await pumpFrames(tester, 6);
    await tester.tapAt(const Offset(10, 100));
    await pumpFrames(tester, 6);
    expect(find.text('保留草稿'), findsOneWidget);
    expect(scope.read(pendingNewChatModesProvider).isEmpty, isTrue);
    await tester.tap(find.text('更改'));
    await pumpFrames(tester, 6);
    scope.read(currentSessionProvider.notifier)
      ..select('other')
      ..select(null);
    await tester.tap(find.text('极简模式').last);
    await pumpFrames(tester, 6);
    expect(scope.read(pendingNewChatModesProvider).isEmpty, isTrue);
    expect(harness.sessions.creates, 1);
    expect(find.text('更改'), findsNothing);
  });

  testWidgets('invalid preset without an available alternative keeps the original diagnosis', (tester) async {
    final host = _Host();
    host.presets[1]['broken'] = 'missing';
    final harness = ChatHarness(newChatCatalogs: true);
    await _pump(tester, harness, host);
    await _failCreate(tester, harness);
    expect(find.text('新建对话失败：当前预设里有插件没加载成功'), findsOneWidget);
    expect(find.text('更改'), findsNothing);
    expect(harness.sessions.creates, 1);
  });

  testWidgets('after a rejected host default the chosen replacement is always sent by name', (tester) async {
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    await _pump(tester, harness, _Host());
    await _failCreate(tester, harness, invalid: 'previous-default');
    await _pick(tester, '更改', '标准模式');
    expect(harness.sessions.creates, 1);
    await tester.tap(find.byIcon(AppIcons.send));
    await pumpFrames(tester, 8);
    expect(harness.sessions.createdPresets, [null, 'standard']);
    expect(harness.controllers['fresh']!.sent, ['保留草稿']);
  });

  testWidgets('invalid preset picker cannot follow a different host that shares the same client', (tester) async {
    final harness = ChatHarness(newChatCatalogs: true);
    await _pump(tester, harness, _Host());
    await _failCreate(tester, harness);
    final scope = _container(tester);
    await tester.tap(find.text('更改'));
    await pumpFrames(tester, 6);
    scope.read(activeHostProvider.notifier).select(const HostRef.ssh('gone'));
    await tester.tap(find.text('极简模式').last);
    await pumpFrames(tester, 6);
    expect(scope.read(pendingNewChatModesProvider).isEmpty, isTrue);
    expect(harness.sessions.creates, 1);
    expect(find.text('更改'), findsNothing);
  });

  testWidgets('chips name the Host defaults; companion preset is not offered', (tester) async {
    final host = _Host();
    await _pump(tester, ChatHarness(newChatCatalogs: true), host);
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('new-chat-preset')), findsOneWidget);
    expect(find.text('标准模式'), findsOneWidget);
    expect(find.text('工作区内修改'), findsOneWidget);

    await tester.tap(find.text('标准模式'));
    await pumpFrames(tester, 6);
    expect(find.text('这次对话的预设'), findsOneWidget);
    expect(find.text('极简模式'), findsOneWidget);
    expect(find.text('Companion'), findsNothing);
  });

  testWidgets('a withdrawn permission asks again without creating or sending under the fallback', (tester) async {
    final host = _Host();
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    await _pump(tester, harness, host);
    await _pick(tester, '工作区内修改', '仅可查看');
    host.carrier.handlers['permissionPresets/catalog'] = (_) => {
      'options': [
        {'value': 'workspace-write', 'name': 'Workspace write'},
      ],
      'defaultPreset': 'workspace-write',
    };
    final c = _container(tester);
    c.invalidate(permissionStateProvider(null));
    await pumpFrames(tester);
    expect(find.text('仅可查看'), findsOneWidget);
    await _send(tester, '先不要写入');
    expect(harness.sessions.creates, 0);
    expect(harness.controllers, isEmpty);
    expect(c.read(pendingNewChatModesProvider).permission, 'read-only');
    await tester.tap(find.text('工作区内修改').last);
    await pumpFrames(tester, 6);
    expect(c.read(pendingNewChatModesProvider).permission, isNull);
    expect(harness.sessions.creates, 0);
    expect(find.text('先不要写入'), findsOneWidget);
    await tester.tap(find.byIcon(AppIcons.send));
    await pumpFrames(tester, 8);
    expect(harness.controllers['fresh']!.sent, ['先不要写入']);
  });

  testWidgets('initial permission selection keeps the command timeline clear on a current Host', (tester) async {
    final host = _Host();
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    host.carrier.handlers['permissionPresets/set'] = (args) {
      expect(args, {
        'request': {'sessionId': 'fresh', 'preset': 'read-only'},
      });
      return {'currentValue': 'read-only'};
    };
    await _pump(tester, harness, host);
    await _pick(tester, '工作区内修改', '仅可查看');
    expect(host.calls('permissionPresets/set'), isEmpty);
    await _send(tester, '你好');
    expect(host.calls('permissionPresets/set'), hasLength(1));
    expect(host.calls('commands/execute'), isEmpty);
    expect(harness.controllers['fresh']!.sent, ['你好']);
  });

  testWidgets('a pick holds until the first send, which applies it before the prompt', (tester) async {
    final host = _Host();
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    await _pump(tester, harness, host);

    await _pick(tester, '标准模式', '极简模式');
    await _pick(tester, '工作区内修改', '仅可查看');
    expect(
      _container(tester).read(pendingNewChatModesProvider),
      const NewChatModes(preset: 'minimal', permission: 'read-only'),
    );
    expect(find.text('极简模式'), findsOneWidget);
    expect(find.text('仅可查看'), findsOneWidget);
    expect(host.calls('agentPresets/select'), isEmpty, reason: 'nothing is applied before a session exists');

    await _send(tester, '你好');
    expect(harness.sessions.creates, 1);
    expect(harness.sessions.createdPresets, ['minimal'], reason: 'the preset goes with the create');
    expect(host.calls('agentPresets/select'), isEmpty);
    expect(host.calls('commands/execute').map((a) => (a['agentId'], a['line'])), [('fresh', '/permission read-only')]);
    expect(harness.controllers['fresh']!.sent, ['你好']);
    expect(_container(tester).read(pendingNewChatModesProvider).isEmpty, isTrue);
  });

  testWidgets('a pick changed while the session is being made is switched to before the prompt', (tester) async {
    final host = _Host();
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    final gate = harness.sessions.gate = Completer<void>();
    await _pump(tester, harness, host);
    await _pick(tester, '标准模式', '极简模式');
    await _send(tester, '你好');
    expect(harness.sessions.createdPresets, ['minimal']);

    await _pick(tester, '极简模式', '标准模式');
    gate.complete();
    await pumpFrames(tester, 8);
    expect(host.calls('agentPresets/select'), [
      {'agentId': 'fresh', 'agentPreset': 'standard'},
    ]);
    expect(harness.controllers['fresh']!.sent, ['你好']);
    expect(_container(tester).read(pendingNewChatModesProvider).isEmpty, isTrue);
  });

  testWidgets('picking the default again keeps the default (nothing to apply)', (tester) async {
    final host = _Host();
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    await _pump(tester, harness, host);
    await _pick(tester, '标准模式', '极简模式');
    await _pick(tester, '极简模式', '标准模式');
    expect(_container(tester).read(pendingNewChatModesProvider).isEmpty, isTrue);

    await _send(tester, '你好');
    expect(harness.sessions.createdPresets, [null]);
    expect(host.calls('agentPresets/select'), isEmpty);
    expect(host.calls('commands/execute'), isEmpty);
    expect(harness.controllers['fresh']!.sent, ['你好']);
  });

  testWidgets('a permission that does not apply holds the message; the retry applies only what is owed', (
    tester,
  ) async {
    final host = _Host()..failPermission = true;
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    await _pump(tester, harness, host);
    await _pick(tester, '标准模式', '极简模式');
    await _pick(tester, '工作区内修改', '仅可查看');

    await _send(tester, '你好');
    expect(harness.controllers['fresh']?.sent ?? const <String>[], isEmpty, reason: 'never under the default');
    expect(find.textContaining('没能设置预设或权限'), findsOneWidget);
    expect(harness.sessions.createdPresets, ['minimal']);

    host.failPermission = false;
    // The notice sits over the composer for a moment; the message waits in it.
    await tester.pump(const Duration(seconds: 5));
    await pumpFrames(tester, 4);
    expect(find.byType(SnackBar), findsNothing);
    await tester.tap(find.byIcon(AppIcons.send));
    await pumpFrames(tester, 8);
    expect(harness.sessions.createdPresets, ['minimal']);
    expect(host.calls('agentPresets/select'), isEmpty, reason: 'the preset came with the session');
    expect(host.calls('commands/execute'), hasLength(2));
    expect(harness.controllers['fresh']!.sent, ['你好']);
  });

  testWidgets('a failed setup keeps the model with the session; the retry applies it before the prompt', (
    tester,
  ) async {
    final host = _Host()..failPermission = true;
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    await _pump(tester, harness, host);
    await _pick(tester, '工作区内修改', '仅可查看');
    _container(tester).read(pendingModelProvider.notifier).select(_flash);
    await tester.pump();

    await _send(tester, '你好');
    expect(harness.controllers['fresh']?.sent ?? const <String>[], isEmpty);
    expect(harness.controllers['fresh']?.models ?? const <ModelSelection>[], isEmpty, reason: 'after the permission');
    expect(_container(tester).read(pendingModelProvider), isNull, reason: 'it went to the session, not a later chat');

    host.failPermission = false;
    await tester.pump(const Duration(seconds: 5));
    await pumpFrames(tester, 4);
    await tester.tap(find.byIcon(AppIcons.send));
    await pumpFrames(tester, 8);
    expect(host.calls('commands/execute'), hasLength(2));
    expect(harness.controllers['fresh']!.models.single.model, 'deepseek-flash');
    expect(harness.controllers['fresh']!.sent, ['你好']);
  });

  testWidgets('what a failed setup still owes survives a restart and goes before the kept message', (tester) async {
    final host = _Host()..failPermission = true;
    await _pump(tester, ChatHarness(created: 'fresh', newChatCatalogs: true), host);
    await _pick(tester, '工作区内修改', '仅可查看');
    await _send(tester, '你好');
    expect(host.calls('commands/execute'), hasLength(1));
    await tester.pump(const Duration(seconds: 5));
    await pumpFrames(tester, 4);

    // The app starts again on the session that was created.
    await tester.pumpWidget(const SizedBox());
    await pumpFrames(tester, 2);
    host.failPermission = false;
    final again = ChatHarness(session: 'fresh', newChatCatalogs: true);
    await _pump(tester, again, host);
    await _send(tester, '你好');
    expect(host.calls('commands/execute').map((a) => a['line']), ['/permission read-only', '/permission read-only']);
    expect(again.controllers['fresh']!.sent, ['你好']);
    expect(_container(tester).read(owedSetupsProvider), isEmpty, reason: 'settled once the Host confirmed it');
  });

  testWidgets('a Host whose default is the hidden companion preset gets the offered default', (tester) async {
    final host = _Host(companionDefault: true);
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    await _pump(tester, harness, host);
    expect(find.text('标准模式'), findsOneWidget);

    await _send(tester, '你好');
    expect(harness.sessions.createdPresets, ['standard'], reason: 'what the chip shows, not the hidden preset');
    expect(harness.controllers['fresh']!.sent, ['你好']);
  });

  testWidgets('a Host default gone with its plugin (#3685): the create names the preset the chip shows', (
    tester,
  ) async {
    final host = _Host(defaultGone: true);
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    await _pump(tester, harness, host);
    expect(find.text('标准模式'), findsOneWidget);

    await _send(tester, '你好');
    expect(harness.sessions.createdPresets, ['standard'], reason: 'a create under the gone default fails');
    expect(harness.controllers['fresh']!.sent, ['你好']);
  });

  testWidgets('a pick the Host no longer offers falls back to the default it shows', (tester) async {
    final host = _Host()..presets.add({'id': 'ptc'});
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    await _pump(tester, harness, host);
    await _pick(tester, '标准模式', '极简模式');
    host.presets = [
      for (final preset in host.presets)
        if (preset['id'] != 'minimal') preset,
    ];
    _container(tester).invalidate(agentPresetsProvider);
    await pumpFrames(tester, 6);
    expect(find.text('标准模式'), findsOneWidget);

    await _send(tester, '你好');
    expect(harness.sessions.createdPresets, [null]);
    expect(harness.controllers['fresh']!.sent, ['你好']);
  });

  testWidgets('the model is picked from the header before typing and goes with the first message', (tester) async {
    final host = _Host();
    final harness = ChatHarness(created: 'fresh', newChatCatalogs: true);
    await _pump(tester, harness, host);
    // On a phone too: the new chat's header has room for the model chip.
    expect(find.byType(ModelChip), findsOneWidget);
    expect(find.byKey(const ValueKey('new-chat-model')), findsNothing);

    await tester.tap(find.byType(ModelChip));
    await pumpFrames(tester, 6);
    expect(find.text('选择模型'), findsOneWidget);
    await tester.tap(find.text('V41 Flash'));
    await pumpFrames(tester, 2);
    expect(_container(tester).read(pendingModelProvider)?.model, 'deepseek-flash');
    await tester.tapAt(const Offset(20, 120)); // dismiss the sheet
    await pumpFrames(tester, 4);
    expect(find.descendant(of: find.byType(ModelChip), matching: find.textContaining('V41 Flash')), findsOneWidget);

    await _send(tester, '你好');
    expect(harness.controllers['fresh']!.models.single.model, 'deepseek-flash');
    expect(harness.controllers['fresh']!.sent, ['你好']);
  });

  test('what a new session gets: the pick while offered, the offered default over a hidden one', () {
    const standard = AgentPresetInfo(id: 'standard', isDefault: true);
    const minimal = AgentPresetInfo(id: 'minimal');
    const companion = AgentPresetInfo(id: 'dsh-go-companion-full', isDefault: true);
    const broken = AgentPresetInfo(id: 'broken', broken: 'missing');
    expect(newChatPresetToApply([standard, minimal], null), isNull);
    expect(newChatPresetToApply([standard, minimal], 'minimal'), 'minimal');
    expect(newChatPresetToApply([standard, minimal], 'gone'), isNull);
    expect(newChatPresetToApply([standard, broken], 'broken'), isNull);
    expect(newChatPresetToApply(null, 'minimal'), 'minimal', reason: 'nothing known to check against');
    expect(newChatPresetToApply([const AgentPresetInfo(id: 'standard'), minimal, companion], null), 'standard');
    expect(
      newChatPresetToApply([const AgentPresetInfo(id: 'standard'), minimal], null),
      'standard',
      reason: 'no listed preset is the Host default: it went with its plugin',
    );
    expect(newChatPresetToApply(const [], null), isNull, reason: 'a Host without presets');

    const state = PermissionState(
      options: [PermissionOption('read-only', 'Read only')],
      hostDefault: 'workspace-write',
    );
    expect(newChatPermissionMissing(state, 'read-only'), isFalse);
    expect(newChatPermissionMissing(state, 'gone'), isTrue);
    expect(newChatPermissionMissing(state, null), isFalse);
    expect(newChatPermissionMissing(null, 'read-only'), isFalse);
  });

  test('defaults: the marked preset, else the first; full access only where creation switches to it', () {
    const a = AgentPresetInfo(id: 'a');
    const b = AgentPresetInfo(id: 'b', isDefault: true);
    expect(defaultPreset([a, b])?.id, 'b');
    expect(defaultPreset([a])?.id, 'a');
    expect(defaultPreset(const []), isNull);
    expect(
      newChatPresets([
        a,
        const AgentPresetInfo(id: 'dsh-go-companion-full'),
        const AgentPresetInfo(id: 'dsh-go-diagnostics'),
      ]).map((p) => p.id),
      ['a'],
    );

    const state = PermissionState(options: [], hostDefault: 'workspace-write');
    String effective({bool local = true, bool autoApprove = true, bool safeMode = false}) =>
        effectiveNewChatPermission(state, local: local, autoApprove: autoApprove, safeMode: safeMode);
    expect(effective(), 'danger-full-access');
    expect(effective(autoApprove: false), 'workspace-write');
    expect(effective(safeMode: true), 'workspace-write');
    expect(effective(local: false), 'workspace-write');
  });
}

const _flash = ModelSelection(provider: 'deepseek-official', model: 'deepseek-flash');

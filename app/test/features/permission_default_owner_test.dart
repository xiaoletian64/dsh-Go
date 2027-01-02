import 'dart:async';

import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/pets/pet_overlay_actions.dart';
import 'package:dsh_app/pets/pet_state.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/features_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/new_chat_modes.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/session_modes.dart';
import 'package:dsh_app/ui/chat/widgets/plus_panel.dart';
import 'package:dsh_app/ui/features/permission_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import '../plugins/support/fake_plugin_host.dart';
import '../shell/golden_harness.dart' show FakeRuntime, runningStatus;

class _RestoreSettings extends SettingsController {
  @override
  AppSettings build() => const AppSettings(autoApproveCommands: true);
}

class _UnreachableRuntime extends LocalRuntimeController {
  @override
  LocalRuntimeState build() => throw StateError('localRuntimeProvider must not be read on desktop');
}

class _PermissionChat extends ChatController {
  _PermissionChat(super.sessionId);

  @override
  ChatState build() {
    ref.keepAlive();
    return const ChatState(loading: false);
  }
}

class _Accounts extends HostsController {
  @override
  HostsState build() => account('me');

  HostsState account(String user) => HostsState(
    loaded: true,
    ssh: [SshHostConfig(id: 'pc', name: 'Work', host: 'pc.test', user: user)],
  );

  void changeAccount() => state = account('other');
}

void main() {
  for (final surface in ['settings', 'session']) {
    for (final scenario in [
      'confirmed',
      'rejected',
      'new pick',
      'changed account',
      'changed client',
      'changed host',
      'changed session',
      if (surface == 'session') 'reselect',
      if (surface == 'session') 'account switched during write',
      if (surface == 'session') 'session switched during write',
    ]) {
      testWidgets('manual permission: $surface / $scenario', (tester) async {
        SharedPreferences.setMockInitialValues({});
        usePhoneView(tester);
        final carrier = FakePluginCarrier();
        final other = FakePluginCarrier();
        final ack = Completer<void>();
        carrier.handlers['commands/execute'] = (_) async {
          await ack.future;
          return {
            'commandId': 'permission-1',
            'result': {'kind': scenario == 'rejected' ? 'failure' : 'success'},
          };
        };
        final first = DshClient.withCarrier(carrier);
        final second = DshClient.withCarrier(other);
        addTearDown(first.close);
        addTearDown(second.close);
        var client = first;
        final accounts = _Accounts();
        final session = ValueNotifier('s1');
        addTearDown(session.dispose);
        await tester.pumpWidget(
          testApp(
            ValueListenableBuilder(
              valueListenable: session,
              builder: (context, id, _) => surface == 'settings'
                  ? PermissionPage(sessionId: id)
                  : Scaffold(body: SessionPermissionPage(sessionId: id)),
            ),
            overrides: [
              hostsProvider.overrideWith(() => accounts),
              chatProvider.overrideWith2(_PermissionChat.new),
              sessionModesProvider.overrideWith((ref, id) => const SessionModes(preset: 'workspace-write')),
              permissionStateProvider.overrideWith(
                (ref, id) => const PermissionState(
                  options: [
                    PermissionOption('workspace-write', 'workspace-write'),
                    PermissionOption('danger-full-access', 'danger-full-access'),
                  ],
                  current: 'workspace-write',
                  hostDefault: 'workspace-write',
                  defaultRevision: 3,
                ),
              ),
              activeConnectionProvider.overrideWith(
                (ref) => AsyncData(HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc')),
              ),
              localRuntimeProvider.overrideWith(
                () => FakeRuntime(LocalRuntimeState(loaded: true, status: runningStatus)),
              ),
            ],
          ),
        );
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(surface == 'settings' ? PermissionPage : SessionPermissionPage)),
        );
        scope.read(activeHostProvider.notifier).select(const HostRef.ssh('pc'));
        final setups = scope.read(owedSetupsProvider.notifier);
        await tester.pumpAndSettle();
        final owner = scope.read(chatDraftOwnerProvider);
        const model = ModelSelection(provider: 'p', model: 'm');
        const original = OwedSetup(preset: 'minimal', permission: 'auto', model: model);
        setups.put(owner, 's1', original);
        setups.put(owner, 's2', original);
        if (scenario == 'reselect') {
          // A failed attempt left the server on the value the user now wants.
          await tester.tap(find.text('工作区内修改').first);
          await tester.pumpAndSettle();
          expect(carrier.argsOf('commands/execute').single['line'], '/permission workspace-write');
          expect(setups.of(owner, 's1'), same(original));
          ack.complete();
          await tester.pumpAndSettle();
          expect(setups.of(owner, 's1')!.permission, isNull);
          await tester.tap(find.text('工作区内修改').first);
          await tester.pumpAndSettle();
          expect(carrier.argsOf('commands/execute'), hasLength(1));
          return;
        }
        await tester.tap(find.text('完全权限').first);
        await tester.pumpAndSettle();
        expect(find.text('开启完全权限？'), findsOneWidget);
        if (scenario == 'changed account') accounts.changeAccount();
        if (scenario == 'changed host') scope.read(activeHostProvider.notifier).select(HostRef.local);
        if (scenario == 'changed session') session.value = 's2';
        if (scenario == 'changed client') {
          client = second;
          scope.invalidate(activeConnectionProvider);
        }
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '开启完全权限'));
        await tester.pumpAndSettle();
        expect(setups.of(owner, 's1'), same(original));
        if (scenario == 'new pick') {
          setups.put(owner, 's1', const OwedSetup(preset: 'minimal', permission: 'read-only', model: model));
        }
        final switched = scenario.endsWith('during write');
        if (switched) {
          expect(find.text('设为新对话默认'), findsOneWidget);
          if (scenario.startsWith('account')) {
            accounts.changeAccount();
            setups.put(scope.read(chatDraftOwnerProvider), 's1', original);
          } else {
            session.value = 's2';
          }
          await tester.pumpAndSettle();
        }
        ack.complete();
        await tester.pumpAndSettle();
        expect(other.argsOf('commands/execute'), isEmpty);
        final commands = carrier.argsOf('commands/execute');
        if (scenario.startsWith('changed')) {
          expect(commands, isEmpty);
        } else {
          expect(commands.single['agentId'], 's1');
          expect(commands.single['line'], '/permission danger-full-access');
        }
        final left = setups.of(owner, 's1')!;
        expect(left.permission, switch (scenario) {
          'confirmed' || 'account switched during write' || 'session switched during write' => null,
          'new pick' => 'read-only',
          _ => 'auto',
        });
        expect(left.model, same(model));
        expect(left.preset, 'minimal');
        expect(setups.of(owner, 's2'), same(original));
        if (switched) {
          expect(setups.of(scope.read(chatDraftOwnerProvider), session.value), same(original));
          expect(find.text('设为新对话默认'), findsNothing);
        }
      });
    }

    for (final scenario in [
      'switch to local',
      'same remote',
      'same local',
      if (surface == 'session') 'restore local',
    ]) {
      testWidgets('permission default confirmation: $surface / $scenario', (tester) async {
        final restoreLocal = scenario == 'restore local';
        final preset = restoreLocal ? 'workspace-write' : 'danger-full-access';
        SharedPreferences.setMockInitialValues({if (restoreLocal) 'auto_approve_commands': true});
        usePhoneView(tester);
        final remoteCarrier = FakePluginCarrier();
        final localCarrier = FakePluginCarrier();
        final remote = DshClient.withCarrier(remoteCarrier);
        final local = DshClient.withCarrier(localCarrier);
        addTearDown(remote.close);
        addTearDown(local.close);
        for (final carrier in [remoteCarrier, localCarrier]) {
          carrier.handlers['settings/describe'] = (_) => {
            'writable': true,
            'namespaces': [
              {'ns': 'permission', 'value': <String, Object?>{}, 'revision': 4},
            ],
          };
          carrier.handlers['permissionPresets/catalog'] = (_) => {
            'options': [
              {'value': 'workspace-write', 'name': 'workspace-write'},
              {'value': 'danger-full-access', 'name': 'danger-full-access'},
            ],
            'defaultPreset': 'workspace-write',
          };
          carrier.handlers['session/projections'] = (_) => {
            'kind': 'sequenced',
            'asOfSeq': 1,
            'values': {
              'permissions': {'currentValue': preset},
            },
          };
          carrier.handlers['settings/mutate'] = (_) => {
            'ns': 'permission',
            'value': {'defaultPreset': preset},
            'revision': 5,
          };
        }
        await tester.pumpWidget(
          testApp(
            surface == 'settings'
                ? const PermissionPage()
                : const Scaffold(body: SessionPermissionPage(sessionId: 's1')),
            overrides: [
              if (restoreLocal) settingsProvider.overrideWith(_RestoreSettings.new),
              sessionModesProvider.overrideWith((ref, id) => SessionModes(preset: preset)),
              activeConnectionProvider.overrideWith((ref) {
                final host = ref.watch(activeHostProvider);
                return AsyncData(
                  host.kind == HostKind.local
                      ? HostConnection(client: local, isLocal: true)
                      : HostConnection(client: remote, isLocal: false, kind: HostKind.ssh, hostId: 'pc'),
                );
              }),
              localRuntimeProvider.overrideWith(
                () => FakeRuntime(LocalRuntimeState(loaded: true, status: runningStatus)),
              ),
              petHostChoicesProvider.overrideWithValue(const [PetHostChoice(HostRef.local, '本机')]),
            ],
          ),
        );
        final container = ProviderScope.containerOf(
          tester.element(find.byType(surface == 'settings' ? PermissionPage : SessionPermissionPage)),
        );
        if (scenario == 'switch to local' || scenario == 'same remote') {
          container.read(activeHostProvider.notifier).select(const HostRef.ssh('pc'));
        }
        await tester.pumpAndSettle();
        expect(container.read(settingsProvider).autoApproveCommands, restoreLocal);
        final setups = container.read(owedSetupsProvider.notifier);
        final owner = container.read(chatDraftOwnerProvider);
        setups.put(owner, 's1', const OwedSetup(permission: 'auto'));
        if (restoreLocal) {
          expect(find.text('新对话默认：完全权限'), findsOneWidget);
          await tester.tap(find.text('设为新对话默认'));
          await tester.pumpAndSettle();
          expect(find.text('新对话默认：工作区内修改'), findsOneWidget);
          expect(find.text('设为新对话默认'), findsNothing);
          expect(container.read(settingsProvider).autoApproveCommands, isFalse);
          expect(localCarrier.argsOf('settings/mutate'), hasLength(1));
          expect(tester.takeException(), isNull);
          return;
        }
        await tester.tap(find.text(surface == 'settings' ? '完全权限' : '设为新对话默认').last);
        await tester.pumpAndSettle();
        expect(find.text('开启完全权限？'), findsOneWidget);
        if (scenario == 'switch to local') {
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
          expect(
            await container
                .read(petOverlayActionsProvider)
                .handle(MethodCall('switchHost', {'host': HostRef.local.encode()})),
            isTrue,
          );
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          await tester.pumpAndSettle();
          expect(find.text('开启完全权限？'), findsOneWidget);
          expect(container.read(activeConnectionProvider).value!.client, same(local));
        }
        await tester.tap(find.widgetWithText(FilledButton, '开启完全权限'));
        await tester.pumpAndSettle();
        final prefs = await SharedPreferences.getInstance();
        expect(setups.of(owner, 's1')?.permission, 'auto');
        expect(
          [container.read(settingsProvider).autoApproveCommands, prefs.getBool('auto_approve_commands') ?? false],
          [scenario == 'same local', scenario == 'same local'],
        );
        expect(remoteCarrier.argsOf('settings/mutate').length, scenario == 'same remote' ? 1 : 0);
        expect(localCarrier.argsOf('settings/mutate'), isEmpty);
        if (surface == 'session' && scenario == 'same local') {
          expect(find.text('新对话默认：完全权限'), findsOneWidget);
          expect(find.text('设为新对话默认'), findsNothing);
        }
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('desktop never reads localRuntimeProvider on agents-only or DSH hosts', (tester) async {
    debugDesktop = true;
    addTearDown(() => debugDesktop = false);
    final carrier = FakePluginCarrier();
    carrier.handlers['settings/describe'] = (_) => {
      'writable': true,
      'namespaces': [
        {'ns': 'permission', 'value': <String, Object?>{}, 'revision': 1},
      ],
    };
    carrier.handlers['permissionPresets/catalog'] = (_) => {
      'options': [
        {'value': 'workspace-write', 'name': 'workspace-write'},
        {'value': 'danger-full-access', 'name': 'danger-full-access'},
      ],
      'defaultPreset': 'workspace-write',
    };
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    usePhoneView(tester);

    // Agents-only host (hasDsh: false): renders offline message without calling permission RPCs or mobile runtime.
    await tester.pumpWidget(
      testApp(
        const PermissionPage(),
        overrides: [
          activeConnectionProvider.overrideWithValue(
            AsyncData(
              HostConnection(
                client: client,
                isLocal: false,
                kind: HostKind.computer,
                hostId: HostRef.thisComputer.id,
                hasDsh: false,
              ),
            ),
          ),
          localRuntimeProvider.overrideWith(_UnreachableRuntime.new),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('没能连上引擎'), findsOneWidget);
    expect(carrier.argsOf('permissionPresets/catalog'), isEmpty);
    expect(tester.takeException(), isNull);

    // Connected DSH host on desktop with autoApproveCommands: never forces mobile safe-mode rules or reads runtime.
    await tester.pumpWidget(
      KeyedSubtree(
        key: const ValueKey('desktop-dsh'),
        child: testApp(
          const PermissionPage(),
          overrides: [
            settingsProvider.overrideWith(_RestoreSettings.new),
            activeConnectionProvider.overrideWithValue(AsyncData(HostConnection(client: client, isLocal: true))),
            localRuntimeProvider.overrideWith(_UnreachableRuntime.new),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('工作区内修改'), findsOneWidget);
    expect(find.text('完全权限'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

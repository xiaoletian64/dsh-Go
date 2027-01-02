import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/session_attention_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/shell/home_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../drawer/support.dart';
import '../shell/golden_harness.dart';
import '../workspace/support.dart';

class _PendingSession extends MemorySecretStore {
  final ready = Completer<void>();

  @override
  Future<void> write(String key, String value) async {
    await ready.future;
    await super.write(key, value);
  }
}

class _Loading extends WorkspacesController {
  @override
  WorkspacesState build() => const WorkspacesState(status: WorkspacesStatus.loading);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const first = SshHostConfig(
    id: 'pc',
    name: 'Lab',
    host: 'gateway.invalid',
    user: 'user',
    auth: SshAuthMethod.none,
    dshMode: SshDshMode.attachOnly,
    remoteHost: 'first.invalid',
  );
  const host = HostRef.ssh('pc');
  const oldWorkspace = WorkspacePrefs(
    selected: 'first-workspace',
    recent: ['/first/project'],
    pinned: ['first-workspace'],
  );
  const oldDrawer = DrawerView(
    folders: [
      DrawerFolder(id: 'f', name: 'Work', sessionIds: ['one']),
    ],
    pinOrder: ['two', 'one'],
  );

  final choice = FutureProvider<String?>(workspaceForNewSession);

  setUp(() {
    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([first.toJson()]),
      ActiveHostController.prefsKey: host.encode(),
      WorkspacePrefsController.keyFor(host): jsonEncode(oldWorkspace.toJson()),
      DrawerViewController.keyFor(host): jsonEncode(oldDrawer.toJson()),
    });
  });

  Future<ProviderContainer> open() async {
    final scope = ProviderContainer.test(
      overrides: [
        secretStoreProvider.overrideWithValue(MemorySecretStore()),
        workspacesProvider.overrideWith(_Loading.new),
      ],
    );
    await scope.read(activeHostProvider.notifier).ready;
    expect(scope.read(activeHostProvider), host);
    return scope;
  }

  Future<void> original(ProviderContainer scope) async {
    await scope.read(workspacePrefsProvider.notifier).selection();
    await scope.read(drawerViewProvider.notifier).ready();
    expect(scope.read(workspacePrefsProvider).toJson(), oldWorkspace.toJson());
    expect(scope.read(drawerViewProvider).toJson(), oldDrawer.toJson());
  }

  for (final change in {
    'DSH address': first.copyWith(remoteHost: 'second.invalid'),
    'DSH port': first.copyWith(remotePort: 4000),
    'SSH account': first.copyWith(user: 'other'),
    'SSH server': first.copyWith(host: 'another.invalid'),
  }.entries) {
    test('changing the ${change.key} isolates workspace selection, history, folders and pins', () async {
      final scope = await open();
      await original(scope);
      final hosts = scope.read(hostsProvider.notifier);
      expect(await hosts.saveSsh(change.value), isTrue);
      expect(await scope.read(choice.future), isNull);
      expect(scope.read(workspacePrefsProvider).recent, isEmpty);
      expect(scope.read(workspacePrefsProvider).pinned, isEmpty);
      final drawer = scope.read(drawerViewProvider.notifier);
      await drawer.ready();
      expect(scope.read(drawerViewProvider).folders, isEmpty);
      expect(scope.read(drawerViewProvider).pinOrder, isEmpty);
      await drawer.forgetMissing({'on-second'});
      await scope.read(workspacePrefsProvider.notifier).remember('/second/project');
      expect(await hosts.saveSsh(first), isTrue);
      await original(scope);
    });
  }

  test('retargeting before the first view read preserves both views through a cold restart', () async {
    final scope = await open();
    final other = first.copyWith(remoteHost: 'second.invalid');
    expect(await scope.read(hostsProvider.notifier).saveSsh(other), isTrue);
    expect(await scope.read(choice.future), isNull);
    await scope.read(workspacePrefsProvider.notifier).remember('/second');
    await scope.read(drawerViewProvider.notifier).swapPins(['three', 'four'], 0, 1);

    final restart = await open();
    expect(restart.exists(hostsProvider), isFalse);
    final pending = restart.read(workspacePrefsProvider.notifier).select('second-workspace');
    await restart.read(drawerViewProvider.notifier).ready();
    await pending;
    expect(restart.read(workspacePrefsProvider).recent, ['/second']);
    expect(restart.read(drawerViewProvider).pinOrder, ['four', 'three']);
    final hosts = restart.read(hostsProvider.notifier);
    expect(await hosts.saveSsh(first), isTrue);
    await original(restart);
    expect(await hosts.saveSsh(other), isTrue);
    expect(await restart.read(workspacePrefsProvider.notifier).selection(), 'second-workspace');
  });

  test('renaming, compression and confirming or resetting trust keep the original view', () async {
    final scope = await open();
    await original(scope);
    final hosts = scope.read(hostsProvider.notifier);
    final edited = first.copyWith(name: 'New label', compression: false);
    expect(await hosts.saveSsh(edited), isTrue);
    await original(scope);
    expect(await hosts.pinHostKey(edited, const PresentedHostKey('ssh-ed25519', 'fixture')), isTrue);
    await original(scope);
    expect(await hosts.resetHostKey(scope.read(hostsProvider).ssh.single), isTrue);
    await original(scope);
  });
  testWidgets('a retained session list cannot prune the destination before it connects', (tester) async {
    final prep = await open();
    final originalHost = first.copyWith(hostKeyType: () => 'ssh-ed25519', hostKeyFingerprint: () => 'fixture');
    final other = originalHost.copyWith(remoteHost: 'second.invalid');
    expect(await prep.read(hostsProvider.notifier).saveSsh(other), isTrue);
    await prep.read(drawerViewProvider.notifier).createFolder('Other', sessionIds: ['only-on-second', 'removed']);

    final server = DrawerHost()..seedSession('only-on-second', 'Second', DateTime.now());
    final connected = workspaceHost(server, local: false);
    addTearDown(connected.client.close);
    final secrets = _PendingSession();
    usePhoneSurface(tester);
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        home: HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
        overrides: [
          secretStoreProvider.overrideWithValue(secrets),
          activeConnectionProvider.overrideWith((ref) {
            final active = ref.watch(hostsProvider).sshById(host.id);
            return active?.remoteHost == other.remoteHost
                ? AsyncData(connected)
                : const AsyncLoading<HostConnection?>();
          }),
          ...workspaceOverrides(server, livePrefs: true, current: null, connection: connected).skip(1),
          pendingInteractionsProvider.overrideWith(() => FixedPending({})),
        ],
      ),
    );
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump(const Duration(milliseconds: 450));
    }

    await settle();
    final scope = ProviderScope.containerOf(tester.element(find.byType(HomeShell)));
    expect(scope.read(sessionsProvider).requireValue.single.sessionId, 'only-on-second');
    expect(scope.read(drawerViewProvider).folders.single.sessionIds, ['only-on-second']);
    final switching = scope
        .read(hostsProvider.notifier)
        .saveSsh(originalHost, secrets: const SshSecrets(attachToken: 'fixture'));
    await settle();
    secrets.ready.complete();
    expect(await switching, isTrue);
    await settle();
    expect(scope.read(activeConnectionProvider).isLoading, isTrue);
    expect(scope.read(sessionsProvider).requireValue, isEmpty);
    await original(scope);
    await tester.pumpWidget(const SizedBox());
    await settle();
  });
}

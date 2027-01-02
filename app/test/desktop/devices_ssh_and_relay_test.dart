// Desktop DevicesPage SSH hosts card (empty & populated states, unjoined non-dial guard,
// TOFU-gated Hive join/leave, edit/add form wiring), zero-login self-hosted RelayCard
// badges & deploy note, and optional DSH Remote card clarity.

import 'dart:convert';

import 'package:dsh_app/desktop/this_computer.dart';
import 'package:dsh_app/desktop/ui/devices_page.dart';
import 'package:dsh_app/desktop/ui/ssh_hosts_card.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/common/status_dot.dart';
import 'package:dsh_app/ui/remote/ssh_host_form.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import '../remote/support/fake_ssh.dart';
import '../shell/adaptive/support.dart';
import 'support.dart';

Future<void> _settle(WidgetTester tester, [int frames = 30]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

class _Retry extends RemoteConnectionController {
  _Retry(super.host, this.retries);
  final List<HostRef> retries;

  @override
  Future<HostConnection?> build() async => null;

  @override
  void retry() => retries.add(host);
}

void main() {
  setUpAll(loadDesktopFonts);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    freezeClocks();
  });

  tearDown(thawClocks);

  testWidgets('empty SshHostsCard is compact, dual action strip & cross-network cards show clear badges', (
    tester,
  ) async {
    useDesktop(tester, const Size(1200, 1080));
    mockClipboard(tester);

    final fake = FakeComputer(
      ThisComputer(
        phase: ThisComputerPhase.ready,
        gateway: sampleGateway(pairing: samplePairing(), relay: const GatewayRelayState()),
        remoteAccount: const RemoteAccountState(serverUrl: 'https://dsh.r2049.cn', signedIn: false),
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: desktopOverrides(fake: fake),
        child: testApp(const DevicesPage()),
      ),
    );
    await _settle(tester);

    // One way to add each: a computer under the list, an SSH host on its own card.
    expect(find.text('加入另一台电脑'), findsOneWidget);

    // Compact empty SSH card (~72px calm row, not a giant empty box).
    final sshCard = find.byKey(const ValueKey('devices-ssh-card'));
    expect(sshCard, findsOneWidget);
    expect(find.text('SSH 主机'), findsOneWidget);
    expect(find.text('直连自己的服务器，不装 DSH 也行'), findsOneWidget);
    expect(find.byKey(const ValueKey('devices-ssh-add')), findsOneWidget);
    expect(tester.getSize(sshCard).height, lessThan(110));

    // Section eyebrow & zero-login self-hosted relay clarity.
    expect(find.text('跨网连接'), findsOneWidget);
    expect(find.text('自建中继'), findsOneWidget);
    expect(find.byKey(const ValueKey('devices-relay-nologin-badge')), findsOneWidget);
    expect(find.text('免登录'), findsOneWidget);
    expect(find.text('填自己的中继地址，在外也能连'), findsOneWidget);

    // Opening relay editor shows standalone deploy note above actions.
    await tester.ensureVisible(find.byKey(const ValueKey('devices-relay-configure')));
    await tester.tap(find.byKey(const ValueKey('devices-relay-configure')));
    await _settle(tester);
    expect(find.byKey(const ValueKey('devices-relay-deploy-note')), findsOneWidget);
    expect(find.text('可以用 Docker 或 Cloudflare Worker 部署'), findsOneWidget);

    // Optional DSH Remote card clarity.
    expect(find.byKey(const ValueKey('devices-remote-account-card')), findsOneWidget);
    expect(find.text('DSH Remote'), findsOneWidget);
    expect(find.byKey(const ValueKey('devices-remote-server-badge')), findsOneWidget);
    expect(find.text('dsh.r2049.cn'), findsOneWidget);
    expect(find.byKey(const ValueKey('devices-remote-optional-badge')), findsOneWidget);
    expect(find.text('可选'), findsOneWidget);
    expect(find.text('用同一账号跨网连多台电脑'), findsOneWidget);

    // Clicking "添加 SSH 主机" pushes SshHostFormPage defaulting to agentHost + joinHive on.
    await tester.ensureVisible(find.byKey(const ValueKey('devices-ssh-add')));
    await tester.tap(find.byKey(const ValueKey('devices-ssh-add')));
    await _settle(tester);
    expect(find.byType(SshHostFormPage), findsOneWidget);
    final joinSwitch = tester.widget<SettingsSwitchTile>(find.byKey(const ValueKey('ssh-form-join-hive')));
    expect(joinSwitch.value, isTrue);
    expect(find.text('启动命令'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a narrow SSH card offers reconnect only on a retryable active host', (tester) async {
    useDesktop(tester, const Size(340, 540));
    const active = HostRef.ssh('gpu');
    SshHostConfig saved(String id) => SshHostConfig(
      id: id,
      name: 'A very long computer name - $id',
      host: '$id.invalid',
      user: 'dev',
      joinHive: true,
      hostKeyType: 'ssh-ed25519',
      hostKeyFingerprint: 'SHA256:pinned-$id',
    );
    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([saved('gpu').toJson(), saved('lab').toJson()]),
      ActiveHostController.prefsKey: active.encode(),
    });
    var status = const HostLinkStatus(HostLinkPhase.reconnecting);
    final retries = <HostRef>[];
    final server = FakeSshServer();
    await tester.pumpWidget(testApp(
      const Scaffold(body: SshHostsCard()),
      overrides: [
        sshTransportFactoryProvider.overrideWithValue(server.connect),
        hostLinkStatusProvider.overrideWith((ref, host) => Stream.value(status)),
        remoteConnectionProvider.overrideWith2((host) => _Retry(host, retries)),
      ],
    ));
    await _settle(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(SshHostsCard)));
    expect(container.read(activeHostProvider), active);
    expect(tester.takeException(), isNull);
    final button = find.byTooltip('重新连接');
    expect(button, findsOneWidget);
    expect(retries, isEmpty);
    await tester.tap(button);
    await _settle(tester);
    expect(retries, [active]);

    for (final (next, available) in const [
      (HostLinkStatus(HostLinkPhase.failed, error: HostLinkError(HostLinkErrorKind.other, 'down', retryable: true)), true),
      (HostLinkStatus(HostLinkPhase.failed, error: HostLinkError(HostLinkErrorKind.hostKeyMismatch, 'changed')), false),
      (HostLinkStatus(HostLinkPhase.connected), false),
    ]) {
      status = next;
      container.invalidate(hostLinkStatusProvider(active));
      await _settle(tester);
      expect(button, available ? findsOneWidget : findsNothing);
    }
    expect(retries, [active]);
    expect(server.transports, isEmpty);
  });

  testWidgets('populated SshHostsCard guards unjoined auto-dial, gates joinHive with TOFU, and supports edit/leave', (
    tester,
  ) async {
    useDesktop(tester, const Size(1200, 1080));
    mockClipboard(tester);

    const joinedAgent = SshHostConfig(
      id: 'ssh-gpu',
      name: 'GPU 训练机',
      host: 'gpu.internal',
      user: 'dev',
      dshMode: SshDshMode.none,
      joinHive: true,
      hostKeyType: 'ssh-ed25519',
      hostKeyFingerprint: 'SHA256:pinned-gpu-key',
    );
    const unpinnedDsh = SshHostConfig(
      id: 'ssh-lab',
      name: '编译节点',
      host: 'build.internal',
      port: 2222,
      user: 'ops',
      dshMode: SshDshMode.managed,
      joinHive: false,
    );
    const joinedIdle = SshHostConfig(
      id: 'ssh-arm',
      name: 'ARM 测试机',
      host: 'arm.internal',
      user: 'ci',
      dshMode: SshDshMode.none,
      joinHive: true,
      hostKeyType: 'ssh-ed25519',
      hostKeyFingerprint: 'SHA256:pinned-arm-key',
    );

    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([joinedAgent.toJson(), unpinnedDsh.toJson(), joinedIdle.toJson()]),
    });

    final watchedHosts = <HostRef>{};
    final server = FakeSshServer();
    final secrets = MemorySecretStore({SshSecrets.passwordKey(unpinnedDsh.id): 'pw'});

    final fake = FakeComputer(
      ThisComputer(
        phase: ThisComputerPhase.ready,
        gateway: sampleGateway(pairing: samplePairing(), relay: const GatewayRelayState()),
        remoteAccount: const RemoteAccountState(serverUrl: 'https://dsh.r2049.cn', signedIn: false),
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...desktopOverrides(fake: fake),
          secretStoreProvider.overrideWithValue(secrets),
          sshTransportFactoryProvider.overrideWithValue(server.connect),
          hostLinkStatusProvider.overrideWith((ref, host) {
            watchedHosts.add(host);
            if (host == const HostRef.ssh('ssh-gpu')) {
              return Stream.value(const HostLinkStatus(HostLinkPhase.connected));
            }
            return Stream.value(HostLinkStatus.idle);
          }),
        ],
        child: testApp(const DevicesPage()),
      ),
    );
    await _settle(tester);

    final container = ProviderScope.containerOf(tester.element(find.byType(DevicesPage)));

    // Unjoined inactive host must NOT watch hostLinkStatusProvider (no auto-dial).
    expect(watchedHosts, contains(const HostRef.ssh('ssh-gpu')));
    expect(watchedHosts, contains(const HostRef.ssh('ssh-arm')));
    expect(watchedHosts, isNot(contains(const HostRef.ssh('ssh-lab'))));

    // Subtitles & status dots match mode + Hive state.
    expect(find.byKey(const ValueKey('devices-ssh-row-ssh-gpu')), findsOneWidget);
    expect(find.text('dev@gpu.internal · 仅 Agent · 已加入蜂巢'), findsOneWidget);
    final gpuDot = tester.widget<StatusDot>(
      find.descendant(of: find.byKey(const ValueKey('devices-ssh-row-ssh-gpu')), matching: find.byType(StatusDot)),
    );
    expect(gpuDot.tone, StatusTone.ok);

    expect(find.text('ci@arm.internal · 仅 Agent · 已启用蜂巢'), findsOneWidget);
    expect(find.text('ops@build.internal:2222 · DSH'), findsOneWidget);
    final labDot = tester.widget<StatusDot>(
      find.descendant(of: find.byKey(const ValueKey('devices-ssh-row-ssh-lab')), matching: find.byType(StatusDot)),
    );
    expect(labDot.tone, StatusTone.idle);

    // TOFU-gated join: cancelling host key prompt aborts cleanly without enabling joinHive.
    await tester.ensureVisible(find.byKey(const ValueKey('devices-ssh-hive-ssh-lab')));
    await tester.tap(find.byKey(const ValueKey('devices-ssh-hive-ssh-lab')));
    await _settle(tester);
    expect(find.text('信任这台主机？'), findsOneWidget);
    expect(find.text(server.hostKey.fingerprint), findsOneWidget);
    await tester.tap(find.text('取消'));
    await _settle(tester);
    expect(container.read(hostsProvider).sshById('ssh-lab')!.joinHive, isFalse);
    expect(container.read(hostsProvider).sshById('ssh-lab')!.hostKeyFingerprint, isNull);

    // Accepting host key pins fingerprint and enables joinHive.
    await tester.tap(find.byKey(const ValueKey('devices-ssh-hive-ssh-lab')));
    await _settle(tester);
    expect(find.text('信任这台主机？'), findsOneWidget);
    await tester.tap(find.text('信任并连接'));
    await _settle(tester);
    expect(container.read(hostsProvider).sshById('ssh-lab')!.hostKeyFingerprint, server.hostKey.fingerprint);
    expect(container.read(hostsProvider).sshById('ssh-lab')!.joinHive, isTrue);
    expect(find.widgetWithText(TextButton, '移出蜂巢'), findsNWidgets(3));

    // Leaving Hive updates in place.
    await tester.tap(find.byKey(const ValueKey('devices-ssh-hive-ssh-gpu')));
    await _settle(tester);
    expect(container.read(hostsProvider).sshById('ssh-gpu')!.joinHive, isFalse);

    // Edit icon opens SshHostFormPage(existing: host).
    await tester.tap(find.byKey(const ValueKey('devices-ssh-edit-ssh-gpu')));
    await _settle(tester);
    expect(find.byType(SshHostFormPage), findsOneWidget);
    expect(tester.widget<SshHostFormPage>(find.byType(SshHostFormPage)).existing?.id, 'ssh-gpu');
    expect(tester.takeException(), isNull);
  });

  testWidgets('unpinned SSH host with joinHive=true never auto-dials and prompts TOFU verification to join Hive', (
    tester,
  ) async {
    useDesktop(tester, const Size(1200, 1080));
    mockClipboard(tester);

    const unpinnedJoinHive = SshHostConfig(
      id: 'ssh-unverified',
      name: '新节点',
      host: 'new.internal',
      user: 'ops',
      dshMode: SshDshMode.none,
      joinHive: true,
    );

    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([unpinnedJoinHive.toJson()]),
    });

    final watchedHosts = <HostRef>{};
    final server = FakeSshServer();
    final secrets = MemorySecretStore({SshSecrets.passwordKey(unpinnedJoinHive.id): 'pw'});
    final fake = FakeComputer(
      ThisComputer(
        phase: ThisComputerPhase.ready,
        gateway: sampleGateway(pairing: samplePairing(), relay: const GatewayRelayState()),
        remoteAccount: const RemoteAccountState(serverUrl: 'https://dsh.r2049.cn', signedIn: false),
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...desktopOverrides(fake: fake),
          secretStoreProvider.overrideWithValue(secrets),
          sshTransportFactoryProvider.overrideWithValue(server.connect),
          hostLinkStatusProvider.overrideWith((ref, host) {
            watchedHosts.add(host);
            return Stream.value(HostLinkStatus.idle);
          }),
        ],
        // DesktopFrame gives every section its own Navigator. The progress
        // and trust dialogs are on the root, not this navigator.
        child: testApp(
          HeroControllerScope.none(
            child: Navigator(
              onGenerateRoute: (_) => MaterialPageRoute<void>(builder: (_) => const DevicesPage()),
            ),
          ),
        ),
      ),
    );
    await _settle(tester);

    final container = ProviderScope.containerOf(tester.element(find.byType(DevicesPage)));

    // Unpinned joinHive=true host must NOT auto-dial or watch live link status.
    expect(watchedHosts, isNot(contains(const HostRef.ssh('ssh-unverified'))));
    expect(find.text('ops@new.internal · 仅 Agent · 待验证指纹'), findsOneWidget);
    expect(find.textContaining('已启用蜂巢'), findsNothing);
    expect(find.widgetWithText(FilledButton, '加入蜂巢'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '移出蜂巢'), findsNothing);

    // Tapping "加入蜂巢" runs TOFU verification; accepting pins fingerprint and activates Hive.
    await tester.ensureVisible(find.byKey(const ValueKey('devices-ssh-hive-ssh-unverified')));
    await tester.tap(find.byKey(const ValueKey('devices-ssh-hive-ssh-unverified')));
    await _settle(tester);
    expect(find.text('信任这台主机？'), findsOneWidget);
    await tester.tap(find.text('信任并连接'));
    await _settle(tester);

    expect(container.read(hostsProvider).sshById('ssh-unverified')!.hostKeyFingerprint, server.hostKey.fingerprint);
    expect(container.read(hostsProvider).sshById('ssh-unverified')!.joinHive, isTrue);
    expect(find.text('正在读取主机指纹…'), findsNothing);
    expect(watchedHosts, contains(const HostRef.ssh('ssh-unverified')));
    expect(find.text('ops@new.internal · 仅 Agent · 已启用蜂巢'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '移出蜂巢'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

// Interaction: switching hosts from the sheet (with the first-use host-key
// check), relay trust, saving an SSH host, and going back to 本机.

import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Tristate;

import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/remote/direct/direct_host.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/remote/ssh/ssh_link.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/app_info.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/direct_hosts_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/ssh_retention.dart';
import 'package:dsh_app/state/notify_state.dart' show appForegroundProvider;
import 'package:dsh_app/ui/remote/host_switcher.dart';
import 'package:dsh_app/ui/remote/remote_screen.dart';
import 'package:dsh_app/ui/remote/ssh_host_form.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import 'support/fake_relay.dart';
import 'support/fake_ssh.dart';

const _unpinned = SshHostConfig(id: 'ssh-lab', name: '实验室服务器', host: 'lab.example.com', user: 'root');

class _RetryConnection extends RemoteConnectionController {
  _RetryConnection(super.host, this.retries);
  final List<HostRef> retries;

  @override
  Future<HostConnection?> build() async => null;

  @override
  void retry() => retries.add(host);
}

void main() {
  late MemorySecretStore secrets;
  late FakeSshServer server;
  late FakeRelayBackend relay;
  HostLinkStatus linkStatus = HostLinkStatus.idle;

  setUp(() {
    linkStatus = HostLinkStatus.idle;
    secrets = MemorySecretStore();
    server = FakeSshServer();
    relay = FakeRelayBackend(
      user: sampleRelayUser,
      hosts: const [
        RelayHost(
          id: 'mac',
          name: '家里的 Mac',
          online: true,
          platform: 'darwin',
          fingerprint: '3F2A 9C41 07BE',
          trust: RelayTrust.unpinned,
        ),
      ],
    );
    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([sampleSsh.toJson(), _unpinned.toJson()]),
    });
  });

  List<Override> overrides() => [
    secretStoreProvider.overrideWithValue(secrets),
    networkKicksProvider.overrideWithValue(const Stream.empty()),
    relayBackendProvider.overrideWithValue(relay),
    sshTransportFactoryProvider.overrideWithValue(server.connect),
    // Keep links idle: these tests are about the UI, not connecting.
    hostLinkStatusProvider.overrideWith((ref, host) => Stream.value(linkStatus)),
    urlOpenerProvider.overrideWithValue((_) async => true),
    localRuntimeProvider.overrideWith(() => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus))),
  ];

  Future<ProviderContainer> pump(WidgetTester tester, Widget home, {List<HostRef>? retries}) async {
    usePhoneSurface(tester);
    final providers = overrides();
    if (retries != null) {
      providers.add(remoteConnectionProvider.overrideWith2((host) => _RetryConnection(host, retries)));
    }
    await tester.pumpWidget(goldenApp(home: home, brightness: Brightness.light, overrides: providers));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    return ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
  }

  Future<void> openSheet(WidgetTester tester) async {
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> frames(WidgetTester tester, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  for (final (status, canRetry) in const [
    (HostLinkStatus(HostLinkPhase.reconnecting), true),
    (
      HostLinkStatus(HostLinkPhase.failed, error: HostLinkError(HostLinkErrorKind.other, 'offline', retryable: true)),
      true,
    ),
    (HostLinkStatus(HostLinkPhase.connected), false),
    (
      HostLinkStatus(HostLinkPhase.failed, error: HostLinkError(HostLinkErrorKind.hostKeyMismatch, 'key changed')),
      false,
    ),
  ]) {
    testWidgets('host switcher reconnect for ${status.phase} (available: $canRetry)', (tester) async {
      final retries = <HostRef>[];
      linkStatus = status;
      final host = HostRef.ssh(sampleSsh.id);
      final c = await pump(tester, const _Launcher(), retries: retries);
      c.read(activeHostProvider.notifier).select(host);
      await openSheet(tester);
      final retry = find.byTooltip('重新连接');
      expect(retry, canRetry ? findsOneWidget : findsNothing);
      expect(retries, isEmpty);
      if (canRetry) {
        await tester.tap(retry);
        await tester.pump();
        expect(retries, [host]);
      }
      expect(c.read(activeHostProvider), host);
      expect(server.transports, isEmpty);
    });
  }

  testWidgets('expired relay login offers 重新登录 even after account sign-out', (tester) async {
    relay.user = null;
    linkStatus = const HostLinkStatus(
      HostLinkPhase.failed,
      error: HostLinkError(HostLinkErrorKind.notLoggedIn, '登录已失效'),
    );
    SharedPreferences.setMockInitialValues({ActiveHostController.prefsKey: const HostRef.relay('mac').encode()});
    await pump(tester, const RemoteScreen());
    await frames(tester, 3);
    expect(find.text('重新登录'), findsOneWidget);
    expect(find.text('登录 DSH Remote'), findsOneWidget);
  });

  testWidgets('signed-out card offers one button per sign-in provider, GitHub first', (tester) async {
    relay.user = null;
    await pump(tester, const RemoteScreen());
    await frames(tester, 3);
    expect(find.text(appL10n.remoteRelaySignInHelp(AppInfo.remotePluginPackage)), findsOneWidget);
    for (final provider in ['GitHub', '知乎', 'Google']) {
      expect(find.widgetWithText(FilledButton, '使用 $provider 登录'), findsOneWidget);
    }
    expect(tester.getTopLeft(find.text('使用 GitHub 登录')).dy, lessThan(tester.getTopLeft(find.text('使用 知乎 登录')).dy));
    await tester.tap(find.text('使用 GitHub 登录'));
    await tester.pump();
    expect(relay.loginProviderIds, ['github']);
    await frames(tester, 2);
    await tester.ensureVisible(find.text('重新打开浏览器'));
    await tester.tap(find.text('重新打开浏览器'));
    await tester.pump();
    expect(relay.loginProviderIds, ['github']);
    // Let the flow finish so nothing keeps the controller alive after teardown.
    relay.pendingLogin!.complete(sampleRelayUser);
    await frames(tester, 4);
    expect(relay.user?.provider, 'github');
  });

  testWidgets('an empty account identifies the host plugin and copies just its npm name', (tester) async {
    relay.hosts.clear();
    final messenger = tester.binding.defaultBinaryMessenger;
    final clipboard = <String>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard.add(call.arguments['text'] as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await pump(tester, const RemoteScreen());
    await frames(tester, 3);
    final help = find.textContaining('装 ds-harness-remote，登录同一账号');
    await tester.ensureVisible(help);
    await frames(tester);
    expect(clipboard, isEmpty);
    await tester.tap(help);
    await frames(tester);
    expect(clipboard, ['ds-harness-remote']);
    expect(find.text('已复制'), findsOneWidget);
  });

  testWidgets('host-list failure shows retry rather than the empty account copy', (tester) async {
    relay.listError = StateError('raw server error');
    await pump(tester, const RemoteScreen());
    await frames(tester, 3);
    expect(find.text('没能获取主机列表 · 轻点重试'), findsOneWidget);
    expect(find.text('还没有主机'), findsNothing);
    expect(find.textContaining('raw server'), findsNothing);
  });

  testWidgets('remote rows announce selection and align their status right edges', (tester) async {
    final semantics = tester.ensureSemantics();
    relay.hosts = [sampleRelayHosts.first, const RelayHost(id: 'second', name: '另一台主机', online: true)];
    SharedPreferences.setMockInitialValues({ActiveHostController.prefsKey: const HostRef.relay('mac').encode()});
    await pump(tester, const RemoteScreen());
    await frames(tester, 3);
    expect(
      tester.getSemantics(find.byKey(const ValueKey('remote-row-mac'))).flagsCollection.isSelected,
      Tristate.isTrue,
    );
    expect(
      tester.getSemantics(find.byKey(const ValueKey('remote-row-second'))).flagsCollection.isSelected,
      isNot(Tristate.isTrue),
    );
    final first = tester.getRect(find.byKey(const ValueKey('remote-status-mac')));
    final second = tester.getRect(find.byKey(const ValueKey('remote-status-second')));
    expect(first.right, closeTo(second.right, 0.1));
    semantics.dispose();
  });

  testWidgets('the signed-in account sits on top, on its own, above its hosts', (tester) async {
    await pump(tester, const RemoteScreen());
    await frames(tester, 3);
    final account = find.byKey(const ValueKey('remote-account'));
    expect(account, findsOneWidget);
    expect(find.descendant(of: account, matching: find.text('退出')), findsOneWidget);
    expect(find.descendant(of: account, matching: find.text('家里的 Mac')), findsNothing);
    expect(tester.getRect(account).bottom, lessThan(tester.getTopLeft(find.text('家里的 Mac')).dy));
    expect(find.byTooltip('刷新主机列表'), findsOneWidget, reason: 'refresh lives in the bar now');
  });

  testWidgets('opening the switcher refreshes a cached offline host without switching', (tester) async {
    final c = await pump(tester, const _Launcher());
    final online = relay.hosts;
    relay.hosts = const [RelayHost(id: 'mac', name: '家里的 Mac', online: false)];
    final initial = c.read(relayAccountProvider.future);
    await frames(tester);
    expect((await initial).hosts.single.online, isFalse);
    relay.hosts = online;
    await openSheet(tester);
    await frames(tester);
    expect(c.read(relayAccountProvider).requireValue.hosts.single.online, isTrue);
    expect(find.text(appL10n.remoteOnline), findsOneWidget);
    expect(c.read(activeHostProvider).isLocal, isTrue);
    expect(relay.connected, isEmpty);
  });

  testWidgets('presence updates while visible and on return, without polling in the background', (tester) async {
    final c = await pump(tester, const RemoteScreen());
    final online = relay.hosts;
    relay.hosts = const [RelayHost(id: 'mac', name: '家里的 Mac', online: false)];
    bool isOnline() => c.read(relayAccountProvider).requireValue.hosts.single.online;
    await tester.pump(const Duration(seconds: 31));
    await tester.pump();
    expect(isOnline(), isFalse);
    c.read(appForegroundProvider.notifier).set(false);
    await tester.pump();
    relay.hosts = online;
    await tester.pump(const Duration(minutes: 1));
    expect(isOnline(), isFalse);
    c.read(appForegroundProvider.notifier).set(true);
    await frames(tester);
    expect(isOnline(), isTrue);
    expect(relay.connected, isEmpty);
  });

  testWidgets('an offline host is checked again when tapped, then used once it is online', (tester) async {
    relay.hosts = [
      const RelayHost(
        id: 'nas',
        name: '书房 NAS',
        online: false,
        fingerprint: 'A1B2 C3D4 E5F6',
        trust: RelayTrust.unpinned,
      ),
    ];
    await pump(tester, const RemoteScreen());
    await frames(tester, 3);
    await tester.tap(find.text('书房 NAS'));
    await frames(tester);
    expect(find.text(appL10n.remoteHostOfflineHint('书房 NAS')), findsOneWidget);
    relay.hosts = [
      const RelayHost(
        id: 'nas',
        name: '书房 NAS',
        online: true,
        fingerprint: 'A1B2 C3D4 E5F6',
        trust: RelayTrust.unpinned,
      ),
    ];
    await tester.tap(find.text('书房 NAS'));
    await frames(tester);
    expect(find.text('信任这台主机？'), findsOneWidget);
  });

  testWidgets('host switcher exposes the active row as selected', (tester) async {
    final semantics = tester.ensureSemantics();
    await pump(tester, const _Launcher());
    await openSheet(tester);
    expect(
      tester.getSemantics(find.byKey(const ValueKey('host-row-local-local'))).flagsCollection.isSelected,
      Tristate.isTrue,
    );
    semantics.dispose();
  });

  for (final sheet in [true, false]) {
    testWidgets('showing saved SSH states does not dial a host (sheet: $sheet)', (tester) async {
      final c = await pump(tester, sheet ? const _Launcher() : const RemoteScreen());
      await c.read(retainSshProvider.notifier).set(true);
      if (sheet) await openSheet(tester);
      await frames(tester);
      expect(find.text('未连接'), findsAtLeastNWidgets(2));
      expect(c.exists(hostLinkProvider(HostRef.ssh(sampleSsh.id))), isFalse);
      expect(c.exists(hostLinkProvider(HostRef.ssh(_unpinned.id))), isFalse);
      expect(server.transports, isEmpty);
    });
  }

  testWidgets('managed SSH stop confirms before disconnecting and never redials', (tester) async {
    final host = HostRef.ssh(sampleSsh.id);
    final connector = FakeConnector();
    final link = SshHostLink(
      config: sampleSsh,
      loadSecrets: () async => const SshSecrets(password: 'pw'),
      transportFactory: server.connect,
      connectClient: connector.call,
    );
    addTearDown(link.close);
    await tester.runAsync(() => link.open());
    expect(link.status.isConnected, isTrue);
    linkStatus = link.status;
    final providers = overrides()..add(sshLinkFactoryProvider.overrideWithValue((_, _) => link));
    usePhoneSurface(tester);
    await tester.pumpWidget(goldenApp(home: const RemoteScreen(), brightness: Brightness.light, overrides: providers));
    await frames(tester);
    final c = ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
    c.read(activeHostProvider.notifier).select(host);
    await frames(tester);
    await tester.tap(find.widgetWithText(TextButton, '重启托管 DSH'));
    await frames(tester);
    expect(find.widgetWithText(FilledButton, '立即重启'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '取消'));
    await frames(tester);
    expect(server.remote.pid, 1001);
    final button = find.widgetWithText(TextButton, '停止托管 DSH');
    await tester.tap(button);
    await frames(tester);
    await tester.tap(find.widgetWithText(FilledButton, '取消'));
    await frames(tester);
    expect(c.read(activeHostProvider), host);
    expect(server.remote.pid, isNotNull);
    await tester.tap(button);
    await frames(tester);
    await tester.tap(find.widgetWithText(FilledButton, '停止'));
    await frames(tester);
    expect(c.read(activeHostProvider), HostRef.local);
    expect(server.remote.pid, isNull);
    expect(server.last.isClosed, isTrue);
    expect(server.transports, hasLength(1));
  });

  testWidgets('picking a host with a pinned key switches right away', (tester) async {
    final c = await pump(tester, const _Launcher());
    await openSheet(tester);
    await tester.tap(find.text('电脑'));
    await frames(tester);
    expect(c.read(activeHostProvider), HostRef.ssh(sampleSsh.id));
    expect(find.text('切换主机'), findsNothing, reason: 'sheet closed');
  });

  testWidgets('long pressing an SSH row removes only the confirmed host and keeps the sheet open', (tester) async {
    final c = await pump(tester, const _Launcher());
    final key = SshSecrets.passwordKey(_unpinned.id);
    secrets.values[key] = 'test-only';
    await openSheet(tester);
    await tester.longPress(find.text(_unpinned.name));
    await frames(tester);
    expect(find.text('删除「实验室服务器」？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await frames(tester);
    expect(secrets.values, contains(key));
    await tester.longPress(find.text(_unpinned.name));
    await frames(tester);
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await frames(tester);
    expect(c.read(hostsProvider).ssh.single.id, sampleSsh.id);
    expect(secrets.values, isNot(contains(key)));
    expect(c.read(activeHostProvider), HostRef.local);
    expect(find.byType(HostSheet), findsOneWidget);
    expect(find.text(_unpinned.name), findsNothing);
  });

  testWidgets('switcher confirms an offline relay removal, but keeps a host that came back online', (tester) async {
    relay.hosts = const [RelayHost(id: 'nas', name: 'Old NAS', online: false)];
    final c = await pump(tester, const _Launcher());
    await openSheet(tester);
    await tester.longPress(find.text('Old NAS'));
    await frames(tester);
    expect(find.text('移除「Old NAS」？'), findsOneWidget);
    relay.hosts = const [RelayHost(id: 'nas', name: 'Old NAS', online: true)];
    await c.read(relayAccountProvider.notifier).refresh();
    await frames(tester);
    await tester.tap(find.byType(FilledButton).last);
    await frames(tester);
    expect(relay.removedHosts, isEmpty);
    relay.hosts = const [RelayHost(id: 'nas', name: 'Old NAS', online: false)];
    await c.read(relayAccountProvider.notifier).refresh();
    await frames(tester);
    await tester.longPress(find.text('Old NAS'));
    await frames(tester);
    await tester.tap(find.byType(FilledButton).last);
    await frames(tester);
    expect(relay.removedHosts, ['nas']);
    expect(find.text('Old NAS'), findsNothing);
    expect(c.read(activeHostProvider), HostRef.local);
  });

  testWidgets('first use of an SSH host asks to trust its key, then pins it', (tester) async {
    final c = await pump(tester, const _Launcher());
    await openSheet(tester);
    await tester.tap(find.text('实验室服务器'));
    await frames(tester);
    expect(find.text('信任这台主机？'), findsOneWidget);
    expect(find.text(server.hostKey.fingerprint), findsOneWidget);
    await tester.tap(find.text('信任并连接'));
    await frames(tester);
    expect(c.read(hostsProvider).sshById('ssh-lab')!.hostKeyFingerprint, server.hostKey.fingerprint);
    expect(c.read(activeHostProvider), const HostRef.ssh('ssh-lab'));
  });

  testWidgets('declining the key keeps the current host', (tester) async {
    final c = await pump(tester, const _Launcher());
    await openSheet(tester);
    await tester.tap(find.text('实验室服务器'));
    await frames(tester);
    await tester.tap(find.text('取消'));
    await frames(tester);
    expect(c.read(activeHostProvider), HostRef.local);
    expect(c.read(hostsProvider).sshById('ssh-lab')!.hostKeyFingerprint, isNull);
  });

  testWidgets('a relay host seen for the first time is confirmed by fingerprint', (tester) async {
    final c = await pump(tester, const _Launcher());
    await c.read(relayAccountProvider.future);
    await openSheet(tester);
    await tester.tap(find.text('家里的 Mac'));
    await frames(tester);
    expect(find.text('信任这台主机？'), findsOneWidget);
    expect(find.text('3F2A 9C41 07BE'), findsOneWidget);
    await tester.tap(find.text('信任并连接'));
    await frames(tester);
    expect(relay.approved, {'mac'});
    expect(c.read(activeHostProvider), const HostRef.relay('mac'));
  });

  testWidgets('self-hosted server: email + password sign-in switches the server', (tester) async {
    relay.user = null;
    final c = await pump(tester, const RemoteScreen());
    await frames(tester, 3);
    await tester.tap(find.text('自建服务端 · 邮箱登录'));
    await frames(tester);
    await tester.enterText(find.byType(TextField).at(0), 'remote.example.com');
    await tester.enterText(find.byType(TextField).at(1), 'me@example.com');
    await tester.enterText(find.byType(TextField).at(2), 'pw');
    await tester.tap(find.widgetWithText(FilledButton, '登录'));
    await frames(tester);
    expect(relay.passwordLogins, [('me@example.com', 'pw')]);
    expect(c.read(relayServerProvider), 'https://remote.example.com');
    expect(find.text('自建服务器'), findsNothing, reason: 'sheet closed');
  });

  testWidgets('self-hosted server: a bad address is explained, nothing is sent', (tester) async {
    relay.user = null;
    await pump(tester, const RemoteScreen());
    await frames(tester, 3);
    await tester.tap(find.text('自建服务端 · 邮箱登录'));
    await frames(tester);
    await tester.enterText(find.byType(TextField).at(0), 'http://public.example.com');
    await tester.enterText(find.byType(TextField).at(1), 'me@example.com');
    await tester.enterText(find.byType(TextField).at(2), 'pw');
    await tester.tap(find.widgetWithText(FilledButton, '登录'));
    await frames(tester);
    expect(find.textContaining('服务器地址无效'), findsOneWidget);
    expect(relay.passwordLogins, isEmpty);
  });

  group('where the password is kept', () {
    final zh = lookupL10n(AppLocale.zhCN);
    Future<void> form(WidgetTester tester, String os) async {
      usePhoneSurface(tester);
      tester.view.physicalSize = const Size(390 * 2, 2400 * 2);
      await tester.pumpWidget(
        goldenApp(
          home: const SshHostFormPage(),
          brightness: Brightness.light,
          overrides: [...overrides(), operatingSystemProvider.overrideWithValue(os)],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('on HarmonyOS names no Android', (tester) async {
      await form(tester, 'ohos');
      expect(find.text(zh.harmonyPasswordStorageHelp), findsOneWidget);
      expect(find.textContaining('Android'), findsNothing);
    });

    testWidgets('on Android as ever', (tester) async {
      await form(tester, 'android');
      expect(find.text(zh.remotePasswordStorageHelp), findsOneWidget);
    });
  });

  testWidgets('paste an SSH destination without importing passwords or command arguments', (tester) async {
    var paste = 'ssh -p 2200 me@lab.example.org';
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': paste};
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await pump(tester, const SshHostFormPage());
    Future<void> fill() async {
      await tester.tap(find.text('粘贴 SSH 地址'));
      await frames(tester);
    }

    String field(int i) => tester.widget<TextField>(find.byType(TextField).at(i)).controller!.text;
    await fill();
    expect([field(1), field(2), field(3)], ['lab.example.org', 'me', '2200']);
    for (final value in [
      'ssh://me:secret@wrong',
      'ssh://me%3Asecret@wrong',
      'ssh a@wrong echo hello',
      'https://example.org/',
      'ssh -p 44 me@wrong:33',
      'ssh -C',
      'user@host:0',
      'ssh://host:-1',
      'host:',
      'ssh://%0Auser@host',
      'ssh -p 65536 user@host',
    ]) {
      paste = value;
      await fill();
      expect([field(1), field(2), field(3)], ['lab.example.org', 'me', '2200']);
      expect(field(4), isEmpty);
      expect(find.textContaining('user@host:2222'), findsOneWidget);
    }
    paste = 'ssh://bob@[2001:db8::1]:2022';
    await fill();
    expect([field(1), field(2), field(3)], ['2001:db8::1', 'bob', '2022']);
    expect(find.textContaining('user@host:2222'), findsNothing);
    paste = 'amy@work.local:8022';
    await fill();
    expect([field(1), field(2), field(3)], ['work.local', 'amy', '8022']);

    paste = '# office\r\nHost lab\r\n HostName = server.example.org # comment\r\n User "me"';
    await fill();
    expect([field(0), field(1), field(2), field(3)], ['lab', 'server.example.org', 'me', '8022']);
    paste = 'host lab\n HostName 2001:db8::5\n Port=2222\n Port 4444\n IdentityFile ~/.ssh/key';
    await fill();
    expect([field(1), field(2), field(3), field(4)], ['2001:db8::5', 'me', '2222', '']);
    expect(find.textContaining('~/.ssh/key'), findsNothing);
    for (final block in [
      'Host *\n HostName wrong',
      'Host !prod\n HostName wrong',
      'Host lab prod\n HostName wrong',
      'Host lab\n HostName wrong\n Host backup\n HostName other',
      'Host lab\n HostName wrong\n Port 0',
      'Host lab\n HostName wrong\n Port 65536',
      'Host lab\n HostName me:secret@wrong',
      'Host lab\n HostName wrong\n User me:secret',
      'Host lab\n HostName wrong\n Include other',
      'Host lab\n HostName wrong\n ProxyJump ops@jump',
      'Host lab\n HostName wrong\n ProxyCommand ignored',
      'Host lab\n HostName wrong\n Match host other',
    ]) {
      paste = block;
      await fill();
      expect([field(0), field(1), field(2), field(3), field(4)], ['lab', '2001:db8::5', 'me', '2222', '']);
      expect(find.textContaining('ProxyJump'), findsOneWidget);
    }
    paste = 'ops@new.example.org';
    await fill();
    expect([field(1), field(2), field(3)], ['new.example.org', 'ops', '22']);
    expect(find.textContaining('ProxyJump'), findsNothing);
  });

  testWidgets('saving a new SSH host keeps the password out of preferences', (tester) async {
    final c = await pump(tester, const SshHostFormPage());
    await tester.enterText(find.byType(TextField).at(0), '书房电脑');
    await tester.enterText(find.byType(TextField).at(1), '10.0.0.8');
    await tester.enterText(find.byType(TextField).at(2), 'me');
    await tester.enterText(find.byType(TextField).at(4), 's3cret');
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -2000));
    await frames(tester);
    await tester.tap(find.text('保存'));
    await frames(tester);
    final saved = c.read(hostsProvider).ssh.firstWhere((h) => h.name == '书房电脑');
    expect(saved.host, '10.0.0.8');
    expect(saved.user, 'me');
    expect(saved.launchCommand, 'dsh web');
    expect(secrets.values[SshSecrets.passwordKey(saved.id)], 's3cret');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(HostsController.prefsKey), isNot(contains('s3cret')));
  });

  testWidgets('moving a host to another address drops its pinned key', (tester) async {
    secrets.values[SshSecrets.passwordKey(sampleSsh.id)] = 'pw';
    final c = await pump(tester, const SshHostFormPage(existing: sampleSsh));
    await frames(tester, 3);
    await tester.enterText(find.byType(TextField).at(1), '10.0.0.99');
    await tester.pump();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -2000));
    await frames(tester);
    expect(find.text(sampleSsh.hostKeyFingerprint!), findsNothing);
    expect(find.textContaining('还没有确认'), findsOneWidget);
    await tester.tap(find.text('保存'));
    await frames(tester);
    final saved = c.read(hostsProvider).sshById(sampleSsh.id)!;
    expect(saved.host, '10.0.0.99');
    expect(saved.hostKeyFingerprint, isNull);
    final savedSecrets = await c.read(hostsProvider.notifier).loadSecrets(sampleSsh.id);
    expect(savedSecrets.password, 'pw', reason: 'stored secret loaded and kept');
    expect(secrets.values.values, ['pw'], reason: 'the previous credential set is retired');
  });

  testWidgets('the form keys sit on a solid bar: nothing scrolls through', (tester) async {
    usePhoneSurface(tester);
    await tester.pumpWidget(
      goldenApp(home: const SshHostFormPage(), brightness: Brightness.dark, overrides: overrides()),
    );
    await frames(tester);
    for (final label in ['测试连接', '保存']) {
      final key = tester.getRect(
        find.ancestor(of: find.text(label), matching: find.byWidgetPredicate((w) => w is ButtonStyleButton)),
      );
      final solid = find.ancestor(
        of: find.text(label),
        matching: find.byWidgetPredicate((w) => w is ColoredBox && w.color.a == 1),
      );
      expect(
        solid
            .evaluate()
            .map((e) => tester.getRect(find.byWidget(e.widget)))
            .where((r) => r.contains(key.topLeft) && r.contains(key.bottomRight)),
        isNotEmpty,
        reason: label,
      );
    }
  });

  testWidgets('the form explains what is missing', (tester) async {
    await pump(tester, const SshHostFormPage());
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -2000));
    await frames(tester);
    await tester.tap(find.text('保存'));
    await frames(tester);
    expect(find.text('填写主机地址（IP 或域名）'), findsOneWidget, reason: 'shown under the field it is about');
  });

  testWidgets('切回本机 from the remote page', (tester) async {
    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([sampleSsh.toJson()]),
      ActiveHostController.prefsKey: HostRef.ssh(sampleSsh.id).encode(),
    });
    final c = await pump(tester, const RemoteScreen());
    await frames(tester, 3);
    expect(c.read(activeHostProvider), HostRef.ssh(sampleSsh.id));
    await tester.tap(find.text('切回本机'));
    await tester.pump();
    expect(c.read(activeHostProvider), HostRef.local);
  });

  testWidgets('a direct-only setup offers host management from the switcher', (tester) async {
    relay = FakeRelayBackend();
    final host = DirectHost.create('Lab', Uri.parse('https://example.test/lab'));
    SharedPreferences.setMockInitialValues({
      DirectHosts.prefsKey: [jsonEncode(host)],
    });
    await pump(tester, const _Launcher());
    await openSheet(tester);
    await frames(tester);
    expect(find.text('Lab'), findsOneWidget);
    expect(find.text('管理远程主机'), findsOneWidget);
    expect(find.text('连接电脑或服务器'), findsNothing);
  });

  testWidgets('#3810 a relay nickname updates the row, active host and switcher without changing the connection', (
    tester,
  ) async {
    const host = HostRef.relay('mac', name: '家里的 Mac');
    SharedPreferences.setMockInitialValues({ActiveHostController.prefsKey: host.encode()});
    final c = await pump(tester, const RemoteScreen());
    await frames(tester);
    final row = find.byKey(const ValueKey('remote-row-mac'));
    final connected = List.of(relay.connected);
    await tester.ensureVisible(row);
    await tester.tap(find.byKey(const ValueKey('remote-alias-mac')));
    await frames(tester);
    await tester.enterText(find.byType(TextField), '  办公电脑  ');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await frames(tester);
    expect(find.descendant(of: row, matching: find.text('办公电脑')), findsOneWidget);
    expect(c.read(hostNameProvider(host)), '办公电脑');
    expect(c.read(activeHostProvider).name, host.name);
    expect(relay.hosts.single.name, host.name);
    expect(relay.connected, connected);
    final context = tester.element(find.byType(RemoteScreen));
    unawaited(showHostSheet(context, onManage: () {}));
    await frames(tester);
    expect(find.descendant(of: find.byType(HostSheet), matching: find.text('办公电脑')), findsOneWidget);
    Navigator.pop(tester.element(find.byType(HostSheet)));
    await frames(tester);
    await tester.longPress(find.descendant(of: row, matching: find.text('办公电脑')));
    await frames(tester);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '办公电脑');
    await tester.enterText(find.byType(TextField), '');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await frames(tester);
    expect(c.read(hostNameProvider(host)), host.name);
    expect(find.descendant(of: row, matching: find.text(host.name!)), findsOneWidget);
  });

  testWidgets('#3810 right-click edits cannot follow an account change', (tester) async {
    final c = await pump(tester, const RemoteScreen());
    await frames(tester);
    final title = find.text('家里的 Mac');
    await tester.ensureVisible(title);
    await tester.tap(title, buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
    await frames(tester);
    await tester.enterText(find.byType(TextField), '旧账号备注');
    relay.user = const RelayUser(id: 'new-user', displayName: 'New');
    c.invalidate(relayAccountProvider);
    await frames(tester);
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await frames(tester);
    expect(c.read(hostNameProvider(const HostRef.relay('mac'))), '家里的 Mac');
    expect(find.text('旧账号备注'), findsNothing);
    expect(relay.connected, isEmpty);
  });

  testWidgets('#3810 a nickname is shown in the chip, never in the host identity confirmation', (tester) async {
    final c = await pump(
      tester,
      Scaffold(
        body: Column(
          children: [
            HostChip(onTap: () {}),
            const Expanded(child: _Launcher()),
          ],
        ),
      ),
    );
    await c.read(relayAccountProvider.future);
    await openSheet(tester);
    expect(await c.read(relayHostAliasProvider('mac'))!.save('书房电脑'), isTrue);
    await frames(tester);
    await tester.tap(find.text('书房电脑'));
    await frames(tester);
    expect(find.textContaining('家里的 Mac'), findsOneWidget);
    expect(find.text('3F2A 9C41 07BE'), findsOneWidget);
    await tester.tap(find.text('信任并连接'));
    await frames(tester);
    expect(c.read(activeHostProvider).name, '家里的 Mac');
    expect(find.descendant(of: find.byType(HostChip), matching: find.textContaining('书房电脑')), findsOneWidget);
  });

  testWidgets('#3810 aliases stay with one account, server and device', (tester) async {
    const host = HostRef.relay('mac');
    relay.hosts.add(const RelayHost(id: 'other', name: '另一台', online: true));
    final c = await pump(tester, const RemoteScreen());
    await frames(tester);
    expect(await c.read(relayHostAliasProvider(host.id))!.save('本地名字'), isTrue);
    await frames(tester);
    expect(c.read(hostNameProvider(host)), '本地名字');
    expect(c.read(hostNameProvider(const HostRef.relay('other'))), '另一台');
    relay.user = const RelayUser(id: 'another', displayName: 'Another');
    c.invalidate(relayAccountProvider);
    await frames(tester);
    expect(c.read(hostNameProvider(host)), '家里的 Mac');
    relay.user = sampleRelayUser;
    await c.read(relayServerProvider.notifier).useServer('https://dsh.r2049.cn:8443');
    await frames(tester);
    expect(c.read(hostNameProvider(host)), '家里的 Mac');
    await c.read(relayServerProvider.notifier).useDefault();
    await frames(tester);
    expect(c.read(hostNameProvider(host)), '本地名字');
  });

  testWidgets('offline relay host exposes remove button, confirms, and revokes membership', (tester) async {
    relay.hosts = [
      const RelayHost(id: 'mac', name: '家里的 Mac', online: true, platform: 'darwin'),
      const RelayHost(id: 'stale-nas', name: '旧 NAS', online: false, platform: 'linux'),
    ];
    await pump(tester, const RemoteScreen());
    await frames(tester, 3);

    // Online host has no remove button; offline host shows one aligned cleanly on the row.
    expect(find.byKey(const ValueKey('remote-remove-mac')), findsNothing);
    expect(find.byKey(const ValueKey('remote-remove-stale-nas')), findsOneWidget);
    final onlineRect = tester.getRect(find.byKey(const ValueKey('remote-status-mac')));
    final offlineRect = tester.getRect(find.byKey(const ValueKey('remote-status-stale-nas')));
    expect(onlineRect.right, closeTo(offlineRect.right, 0.1));

    await tester.tap(find.byKey(const ValueKey('remote-remove-stale-nas')));
    await frames(tester, 3);
    expect(find.text('移除「旧 NAS」？'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, '移除'));
    await frames(tester, 4);
    expect(relay.removedHosts, ['stale-nas']);
    expect(find.byKey(const ValueKey('remote-row-stale-nas')), findsNothing);
    expect(find.text('已移除「旧 NAS」'), findsOneWidget);
  });

  for (final change in ['account', 'online', 'identity', 'active host']) {
    testWidgets('offline relay host removal cancels stale confirmation after $change changes', (tester) async {
      relay.hosts = [const RelayHost(id: 'nas', name: 'NAS', online: false, identityKey: 'original')];
      final c = await pump(tester, const RemoteScreen(), retries: []);
      await frames(tester, 3);
      await tester.tap(find.byKey(const ValueKey('remote-remove-nas')));
      await frames(tester, 3);
      if (change == 'account') {
        relay.user = const RelayUser(id: 'other', displayName: 'Other');
        c.invalidate(relayAccountProvider);
      } else if (change == 'active host') {
        c.read(activeHostProvider.notifier).select(HostRef.relay('nas'));
      } else {
        relay.hosts = [
          RelayHost(
            id: 'nas',
            name: 'NAS',
            online: change == 'online',
            identityKey: change == 'identity' ? 'new' : 'original',
          ),
        ];
        await c.read(relayAccountProvider.notifier).refresh();
      }
      await frames(tester, 3);
      await tester.tap(find.widgetWithText(FilledButton, '移除'));
      await frames(tester, 4);
      expect(relay.removedHosts, isEmpty);
      expect(find.byKey(const ValueKey('remote-row-nas')), findsOneWidget);
    });
  }

  testWidgets('offline relay host snackbar cannot open a removal dialog for a different account', (tester) async {
    relay.hosts = [const RelayHost(id: 'nas', name: 'NAS', online: false)];
    final c = await pump(tester, const RemoteScreen());
    await frames(tester, 3);
    await tester.tap(find.text('NAS'));
    await frames(tester, 3);
    relay.user = const RelayUser(id: 'other', displayName: 'Other');
    c.invalidate(relayAccountProvider);
    await frames(tester, 3);
    await tester.tap(find.byType(SnackBarAction));
    await frames(tester, 3);
    expect(find.text('移除「NAS」？'), findsNothing);
    expect(relay.removedHosts, isEmpty);
  });

  testWidgets('offline relay host removal surfaces unsupported server error with web console shortcut', (tester) async {
    relay.hosts = [const RelayHost(id: 'stale-nas', name: '旧 NAS', online: false, platform: 'linux')];
    relay.removeError = const HostLinkError(HostLinkErrorKind.unavailable, '当前服务器暂不支持直接移除设备，请前往网页控制台管理');
    await pump(tester, const RemoteScreen());
    await frames(tester, 3);

    await tester.tap(find.byKey(const ValueKey('remote-remove-stale-nas')));
    await frames(tester, 3);
    await tester.tap(find.widgetWithText(FilledButton, '移除'));
    await frames(tester, 4);

    // Host stays listed when server refuses; error snackbar offers Web Console shortcut.
    expect(find.byKey(const ValueKey('remote-row-stale-nas')), findsOneWidget);
    expect(find.text('当前服务器暂不支持直接移除设备，请前往网页控制台管理'), findsOneWidget);
    expect(find.text('网页控制台'), findsOneWidget);
  });
}

class _Launcher extends StatelessWidget {
  const _Launcher();

  @override
  Widget build(BuildContext context) {
    return AppBackdrop(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Center(
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () => showHostSheet(context, onManage: () {}),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
  }
}

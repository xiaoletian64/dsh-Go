import 'dart:convert';

import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/common/confirm_dialog.dart';
import 'package:dsh_app/ui/remote/ssh_host_form.dart';
import 'package:dsh_app/ui/remote/link_progress.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart' show SettingsTile;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import 'support/fake_ssh.dart';

void main() {
  Future<ProviderContainer> pump(
    WidgetTester tester,
    SshHostConfig config,
    FakeSshServer server, {
    String? savedToken,
  }) async {
    usePhoneSurface(tester);
    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([config.toJson()]),
    });
    final secrets = MemorySecretStore({
      SshSecrets.passwordKey(config.id): 'synthetic-password',
      SshSecrets.attachTokenKey(config.id): ?savedToken,
    });
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        overrides: [
          secretStoreProvider.overrideWithValue(secrets),
          sshTransportFactoryProvider.overrideWithValue(server.connect),
        ],
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () =>
                  Navigator.of(context)
                      .push<void>(MaterialPageRoute(builder: (_) => SshHostFormPage(existing: config))),
              child: const Text('Open host'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open host'));
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(tester.element(find.byType(SshHostFormPage)));
  }

  testWidgets('managed startup explains how to attach to a detached tmux process', (tester) async {
    await pump(tester, sampleSsh, FakeSshServer());
    final help = find.textContaining('用 tmux 的话');
    expect(help, findsNothing);
    final command = find.widgetWithText(TextField, 'dsh web');
    await tester.ensureVisible(command);
    await tester.enterText(command, "tmux new-session -d -s dsh 'dsh web'");
    await tester.pumpAndSettle();
    expect(help, findsOneWidget);
    final existing = find.text('已有 DSH');
    await Scrollable.ensureVisible(tester.element(existing), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(existing);
    await tester.pumpAndSettle();
    expect(help, findsNothing);
    expect(find.byTooltip('粘贴启动链接'), findsOneWidget);
  });

  testWidgets('no credentials is explicit, clears saved SSH secrets and still requires the DSH token', (tester) async {
    final server = FakeSshServer();
    final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: 4080);
    final container = await pump(tester, config, server);
    final none = find.text('免凭据');
    await tester.ensureVisible(none);
    await tester.tap(none);
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate((w) => w is TextField && w.keyboardType == TextInputType.visiblePassword),
      findsNothing,
    );
    await tester.tap(find.widgetWithText(FilledButton, '测试连接'));
    await tester.pumpAndSettle();
    expect(server.connects, isEmpty);
    expect(find.text('请填写有效的远端 DSH 端口和登录令牌'), findsOneWidget);
    final token = find.byWidgetPredicate((w) => w is TextField && w.obscureText);
    await tester.ensureVisible(token);
    await tester.enterText(token, 'synthetic-token');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    final saved = container.read(hostsProvider).ssh.single;
    expect(SshHostConfig.fromJson(saved.toJson())!.auth.name, 'none');
    final secrets = await container.read(hostsProvider.notifier).loadSecrets(config.id);
    expect(secrets.password, isNull);
    expect(secrets.privateKey, isNull);
    expect(secrets.passphrase, isNull);
    expect(secrets.attachToken, 'synthetic-token');
  });

  testWidgets('attach form validates token and saves port/compression without token in config', (tester) async {
    final server = FakeSshServer();
    final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: 4080);
    final container = await pump(tester, config, server);
    expect(find.text('启动命令'), findsNothing);
    expect(find.text('重启托管 DSH'), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, '测试连接'));
    await tester.pumpAndSettle();
    expect(server.connects, isEmpty);
    expect(find.text('请填写有效的远端 DSH 端口和登录令牌'), findsOneWidget);
    final token = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.obscureText && widget.keyboardType != TextInputType.visiblePassword,
    );
    await tester.ensureVisible(token);
    await tester.enterText(token, 'synthetic-token');
    final compression = find.byKey(const ValueKey('ssh-form-compression'));
    await tester.ensureVisible(compression);
    await tester.tap(compression);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    final saved = container.read(hostsProvider).ssh.single;
    expect(saved.dshMode, SshDshMode.attachOnly);
    expect(saved.remotePort, 4080);
    expect(saved.compression, isFalse);
    expect((await container.read(hostsProvider.notifier).loadSecrets(config.id)).attachToken, 'synthetic-token');
    final raw = (await SharedPreferences.getInstance()).getString(HostsController.prefsKey)!;
    expect(raw, isNot(contains('synthetic-token')));
  });

  testWidgets('changing the DSH destination requires its own token and preserves the old one until save', (
    tester,
  ) async {
    final server = FakeSshServer();
    final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: 4080);
    final container = await pump(tester, config, server, savedToken: 'old-token');
    final host = find.byKey(const ValueKey('ssh-dsh-host'));
    await tester.ensureVisible(host);
    await tester.enterText(host, ' DSH.lan ');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '测试连接'));
    await tester.pumpAndSettle();
    expect(server.connects, isEmpty);
    expect(find.text('请填写有效的远端 DSH 端口和登录令牌'), findsOneWidget);
    final store = container.read(hostsProvider.notifier);
    expect((await store.loadSecrets(config.id)).attachToken, 'old-token');
    final token = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.obscureText && widget.keyboardType != TextInputType.visiblePassword,
    );
    await tester.ensureVisible(token);
    await tester.enterText(token, 'new-token');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    final saved = container.read(hostsProvider).ssh.single;
    expect(saved.remoteHost, 'dsh.lan');
    expect(SshHostConfig.fromJson(saved.toJson()), saved);
    expect(saved.connectionKey, isNot(config.connectionKey));
    expect((await store.loadSecrets(config.id)).attachToken, 'new-token');
    expect(jsonEncode(saved.toJson()), isNot(contains('new-token')));
  });

  for (final change in [('4080', '4081'), ('192.168.1.20', 'other.example'), ('22', '2222')]) {
    testWidgets('changing the SSH or DSH endpoint (${change.$1}) never copies a saved instance token', (tester) async {
      final server = FakeSshServer();
      final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: 4080);
      final container = await pump(tester, config, server, savedToken: 'old-token');
      final field = find.widgetWithText(TextField, change.$1);
      await tester.ensureVisible(field);
      await tester.enterText(field, change.$2);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      expect(find.text('请填写有效的远端 DSH 端口和登录令牌'), findsOneWidget);
      expect(container.read(hostsProvider).ssh.single, config);
      expect(server.connects, isEmpty);
    });
  }

  Future<void> pasteLink(
    WidgetTester tester, [
    String clipboard = 'dsh web: http://127.0.0.1:4753/?token=demo%2Btest',
  ]) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': clipboard};
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final paste = find.byTooltip('粘贴启动链接');
    await Scrollable.ensureVisible(tester.element(paste), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(paste);
    await tester.pumpAndSettle();
  }

  testWidgets('pasting a running DSH URL splits the hidden token from the SSH target without starting another', (
    tester,
  ) async {
    final server = FakeSshServer();
    final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly);
    final container = await pump(tester, config, server);
    await pasteLink(tester, 'https://example.test/path/?token=ignored');
    expect(find.textContaining('HTTP 启动链接'), findsOneWidget);
    await pasteLink(tester);
    expect(find.widgetWithText(TextField, '4753'), findsOneWidget);
    expect(find.textContaining('HTTP 启动链接'), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    final saved = container.read(hostsProvider).ssh.single;
    expect(saved.remotePort, 4753);
    expect(saved.dshMode, SshDshMode.attachOnly);
    expect((await container.read(hostsProvider.notifier).loadSecrets(config.id)).attachToken, 'demo+test');
    expect(jsonEncode(saved.toJson()), isNot(contains('demo')));
    expect(server.connects, isEmpty);
  });

  for (final (from, to) in [
    ('4753', '4754'),
    ('127.0.0.1', 'dsh.lan'),
    (sampleSsh.host, 'other.example'),
    ('22', '2222'),
  ]) {
    testWidgets('a launch link token does not follow an edited destination ($from)', (tester) async {
      final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly);
      final server = FakeSshServer();
      final container = await pump(tester, config, server);
      await pasteLink(tester);
      final field = find.byWidgetPredicate((widget) => widget is TextField && widget.controller?.text == from);
      await tester.ensureVisible(field);
      await tester.enterText(field, to);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      expect(find.text('请填写有效的远端 DSH 端口和登录令牌'), findsOneWidget);
      expect(container.read(hostsProvider).ssh.single, config);
      expect(server.connects, isEmpty);
    });
  }

  testWidgets('a manually replaced token can be entered before its destination', (tester) async {
    final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly);
    final container = await pump(tester, config, FakeSshServer());
    await pasteLink(tester);
    final token = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.obscureText && widget.keyboardType != TextInputType.visiblePassword,
    );
    await tester.ensureVisible(token);
    await tester.enterText(token, 'manual-replacement');
    await tester.enterText(find.widgetWithText(TextField, '4753'), '4754');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(container.read(hostsProvider).ssh.single.remotePort, 4754);
    expect((await container.read(hostsProvider.notifier).loadSecrets(config.id)).attachToken, 'manual-replacement');
  });

  testWidgets('a launch link can be pasted before entering the SSH host', (tester) async {
    final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly);
    final container = await pump(tester, config, FakeSshServer());
    final address = tester.widget<TextField>(find.widgetWithText(TextField, sampleSsh.host)).controller;
    final field = find.byWidgetPredicate((widget) => widget is TextField && widget.controller == address);
    await tester.ensureVisible(field);
    await tester.enterText(field, '');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await pasteLink(tester);
    expect(find.widgetWithText(TextField, '4753'), findsOneWidget);
    await tester.ensureVisible(field);
    await tester.enterText(field, 'l');
    await tester.enterText(field, 'lab.example');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(container.read(hostsProvider).ssh.single.host, 'lab.example');
    expect((await container.read(hostsProvider.notifier).loadSecrets(config.id)).attachToken, 'demo+test');
  });

  testWidgets('switching to managed DSH ignores an invalid port left in the hidden attach form', (tester) async {
    final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: 4080);
    final container = await pump(tester, config, FakeSshServer());
    final port = find.widgetWithText(TextField, '4080');
    await tester.ensureVisible(port);
    await tester.enterText(port, '0');
    await tester.enterText(find.byKey(const ValueKey('ssh-dsh-host')), 'https://invalid/');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('托管 DSH'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('托管 DSH'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    final saved = container.read(hostsProvider).ssh.single;
    expect(saved.dshMode, SshDshMode.managed);
    expect(saved.remotePort, 3080);
    expect(SshHostConfig.fromJson(saved.toJson()), saved);
  });

  testWidgets('existing DSH can use a remote file without saving or requiring a manual token', (tester) async {
    final server = FakeSshServer();
    final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly);
    final container = await pump(tester, config, server);
    final option = find.text('远端文件');
    await tester.ensureVisible(option);
    await tester.pumpAndSettle();
    await tester.tap(option);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '测试连接'));
    await tester.pumpAndSettle();
    expect(server.connects, isEmpty);
    expect(find.text('请填写远端令牌文件路径'), findsOneWidget);

    const path = r'C:\Users\A B\dsh.token';
    await tester.enterText(find.byKey(const ValueKey('ssh-token-file')), path);
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    final saved = container.read(hostsProvider).ssh.single;
    expect(saved.attachTokenFile, path);
    expect(saved.connectionKey, isNot(config.connectionKey));
    expect(SshHostConfig.fromJson(jsonDecode(jsonEncode(saved))), saved);
    expect((await container.read(hostsProvider.notifier).loadSecrets(config.id)).attachToken, isNull);
    expect(saved.copyWith(attachTokenFile: () => null).connectionKey, config.connectionKey);
  });

  testWidgets('managed restart requires a separate confirmation and normal test never kills', (tester) async {
    final server = FakeSshServer();
    server.remote.dshInstalled = false;
    await pump(tester, sampleSsh, server);
    final restart = find.widgetWithText(SettingsTile, '重启托管 DSH');
    await tester.ensureVisible(restart);
    await tester.pumpAndSettle();
    await tester.tap(restart);
    await tester.pumpAndSettle();
    expect(find.byType(ConfirmDialog), findsOneWidget);
    expect(server.connects, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(server.connects, isEmpty);

    await tester.tap(find.widgetWithText(FilledButton, '测试连接'));
    await tester.pump();
    expect(server.connects, hasLength(1), reason: 'normal test reached the fake SSH transport');
    expect(server.last.scripts, hasLength(2), reason: 'normal test completed probe and start');
    expect(server.last.isClosed, isTrue, reason: 'nodsh terminated the SSH connection');
    final progress = tester.widget<LinkProgressCard>(find.byType(LinkProgressCard));
    expect(progress.status.phase, HostLinkPhase.failed, reason: 'last step: ${progress.status.step}');
    // Subscription cancellation resumes outside FakeAsync; yield a real event
    // turn, then verify the terminal UI rather than sleeping or skipping it.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(server.last.scripts.any((script) => script.contains(r'kill "$P"')), isFalse);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '测试连接')).onPressed, isNotNull);

    await tester.ensureVisible(restart);
    await tester.pumpAndSettle();
    await tester.tap(restart);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '立即重启'));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(server.last.scripts.single, contains(r'kill "$P"'));
  });

  testWidgets('agents-only mode hides DSH fields, tests SSH without scripts, and saves', (tester) async {
    final server = FakeSshServer();
    server.remote.dshInstalled = false;
    final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: 4080);
    final container = await pump(tester, config, server);
    final modePill = find.text('仅 Agent');
    await tester.ensureVisible(modePill);
    await tester.pumpAndSettle();
    await tester.tap(modePill);
    await tester.pumpAndSettle();
    expect(find.text('启动命令'), findsNothing);
    expect(find.text('重启托管 DSH'), findsNothing);
    expect(find.text('远端 DSH 端口'), findsNothing);
    expect(find.text('DSH 登录令牌'), findsNothing);
    expect(find.textContaining('npm i -g @deepseek-ai/dsh'), findsNothing);

    await tester.tap(find.widgetWithText(FilledButton, '测试连接'));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(server.connects, hasLength(1));
    expect(server.last.scripts, isEmpty);
    expect(server.last.tunnels, isEmpty);
    expect(tester.widget<LinkProgressCard>(find.byType(LinkProgressCard)).status.phase, HostLinkPhase.connected);

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    final saved = container.read(hostsProvider).ssh.single;
    expect(saved.dshMode, SshDshMode.none);
  });
}

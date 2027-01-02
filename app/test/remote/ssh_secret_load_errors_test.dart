import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/remote/ssh_host_form.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';

const _host = SshHostConfig(
  id: 'read-error',
  name: 'Original host',
  host: 'example.invalid',
  user: 'test',
  auth: SshAuthMethod.privateKey,
);
const _privateKey = 'synthetic-private-key';
const _passphrase = 'synthetic-passphrase';

class _Secrets extends MemorySecretStore {
  _Secrets()
    : super({SshSecrets.privateKeyKey(_host.id): _privateKey, SshSecrets.passphraseKey(_host.id): _passphrase});

  final gate = Completer<void>();
  String? failedKey;
  String failureCode = 'secrets_io';
  int mutations = 0;
  final reads = <String>[];

  @override
  Future<String?> read(String key) async {
    await gate.future;
    reads.add(key);
    if (key == failedKey) {
      throw PlatformException(code: failureCode, message: 'synthetic credential read failure');
    }
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    mutations++;
    await super.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    mutations++;
    await super.delete(key);
  }
}

class _Rig {
  final secrets = _Secrets();
  final returned = <SshHostConfig?>[];
  int connections = 0;

  Future<void> mount(WidgetTester tester) async {
    usePhoneSurface(tester);
    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([_host.toJson()]),
    });
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        overrides: [
          secretStoreProvider.overrideWithValue(secrets),
          sshTransportFactoryProvider.overrideWithValue((params, verifyHostKey) async {
            connections++;
            throw StateError('synthetic connection failure');
          }),
        ],
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () async {
                  final result = await Navigator.of(context)
                      .push<SshHostConfig>(MaterialPageRoute(builder: (_) => const SshHostFormPage(existing: _host)));
                  returned.add(result);
                },
                child: const Text('Edit host'),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.text('Edit host'));
    await tester.pumpAndSettle();
  }

  Finder get key => find.byWidgetPredicate(
    (widget) => widget is TextField && widget.decoration?.hintText?.startsWith('-----BEGIN') == true,
  );
  Finder get passphrase => find.byWidgetPredicate((widget) => widget is TextField && widget.obscureText);
  String text(WidgetTester tester, Finder field) => tester.widget<TextField>(field).controller!.text;

  Future<void> rename(WidgetTester tester, String from, String to) async {
    await tester.enterText(find.widgetWithText(TextField, from), to);
  }

  Future<void> save(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
  }
}

void main() {
  for (final auth in [SshAuthMethod.privateKey, SshAuthMethod.password]) {
    test('#4551 connection can retry an unreadable ${auth.name} without treating it as absent', () async {
      final host = _host.copyWith(auth: auth);
      SharedPreferences.setMockInitialValues({HostsController.prefsKey: jsonEncode([host.toJson()])});
      final secrets = _Secrets()..gate.complete();
      final password = SshSecrets.passwordKey(host.id);
      final privateKey = SshSecrets.privateKeyKey(host.id);
      secrets.values[password] = 'synthetic-password';
      secrets.failedKey = auth == SshAuthMethod.password ? password : privateKey;
      var connections = 0;
      final scope = ProviderContainer(overrides: [
        secretStoreProvider.overrideWithValue(secrets),
        networkKicksProvider.overrideWithValue(const Stream.empty()),
        sshTransportFactoryProvider.overrideWithValue((params, verify) async {
          connections++;
          throw const HostLinkError(HostLinkErrorKind.hostKeyRejected, 'fixture reached transport');
        }),
      ]);
      addTearDown(scope.dispose);
      await scope.read(hostsProvider.notifier).ready;
      final createLink = Provider((ref) => ref.read(sshLinkFactoryProvider)(ref, host));
      final link = scope.read(createLink);
      addTearDown(link.close);
      await expectLater(link.open(), throwsA(isA<HostLinkError>()));
      expect(link.status.error?.message, appL10n.remoteSshCredentialsReadFailed);
      expect(link.status.error?.detail, isNull);
      expect(connections, 0);
      secrets.reads.clear();
      secrets.failedKey = auth == SshAuthMethod.password ? privateKey : password;
      await expectLater(link.open(), throwsA(isA<HostLinkError>().having((e) => e.kind, 'kind', HostLinkErrorKind.hostKeyRejected)));
      expect(connections, 1);
      expect(secrets.reads, auth == SshAuthMethod.password ? [password] : [privateKey, SshSecrets.passphraseKey(host.id)]);
      expect(secrets.mutations, 0);
    });
  }

  TestWidgetsFlutterBinding.ensureInitialized();

  test('a saved replacement uses its own credentials and only DSH attach reads the token', () async {
    final host = _host.copyWith(auth: SshAuthMethod.password, dshMode: SshDshMode.attachOnly);
    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([
        {...host.toJson(), 'alternateCredentials': true},
      ]),
    });
    final slot = '${host.id}.alternate';
    final password = SshSecrets.passwordKey(slot);
    final token = SshSecrets.attachTokenKey(slot);
    final secrets = _Secrets()..gate.complete();
    secrets.values.addAll({password: 'saved', token: 'attach'});
    final scope = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(secrets)]);
    addTearDown(scope.dispose);
    final hosts = scope.read(hostsProvider.notifier);
    await hosts.ready;
    final saved = scope.read(hostsProvider).ssh.single;
    final loaded = await hosts.connectionSecrets(saved);
    expect(loaded.password, 'saved');
    expect(loaded.attachToken, 'attach');
    expect(secrets.reads, [password, token]);

    secrets.reads.clear();
    secrets.failedKey = token;
    final exec = await hosts.connectionSecrets(saved, includeAttachToken: false);
    expect(exec.password, 'saved');
    expect(exec.attachToken, isNull);
    final file = await hosts.connectionSecrets(saved.copyWith(attachTokenFile: () => '/tmp/dsh-token'));
    expect(file.attachToken, isNull);
    expect(secrets.reads, [password, password]);
    await expectLater(hosts.connectionSecrets(saved), throwsA(isA<HostLinkError>()));
    expect(secrets.mutations, 0);
  });

  testWidgets('a failed optional credential read cannot erase it during a name edit', (tester) async {
    final rig = _Rig();
    rig.secrets.failedKey = SshSecrets.passphraseKey(_host.id);
    rig.secrets.gate.complete();
    await rig.mount(tester);
    await rig.open(tester);
    expect(find.textContaining('synthetic credential read failure'), findsOneWidget);
    expect(rig.text(tester, rig.key), isEmpty, reason: 'an incomplete read must not populate a saveable form');
    expect(rig.text(tester, rig.passphrase), isEmpty);

    await rig.rename(tester, _host.name, 'Renamed host');
    await rig.save(tester);
    expect(find.byType(SshHostFormPage), findsOneWidget);
    expect(rig.returned, isEmpty);
    expect(rig.secrets.mutations, 0);
    expect(rig.secrets.values[SshSecrets.passphraseKey(_host.id)], _passphrase);
    expect(tester.takeException(), isNull);

    await rig.rename(tester, 'Renamed host', _host.name);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    rig.secrets.failedKey = null;
    await rig.open(tester);
    expect(rig.text(tester, rig.key), isEmpty);
    expect(rig.text(tester, rig.passphrase), isEmpty);
    expect(find.text('已保存私钥（留空保持不变）'), findsOneWidget);
    expect(find.text('已保存私钥密码（留空保持不变）'), findsOneWidget);
    await rig.rename(tester, _host.name, 'Renamed host');
    await rig.save(tester);
    expect(rig.returned.last?.name, 'Renamed host');
    expect(rig.secrets.values[SshSecrets.privateKeyKey(_host.id)], _privateKey);
    expect(rig.secrets.values[SshSecrets.passphraseKey(_host.id)], _passphrase);
    expect(tester.takeException(), isNull);
  });

  for (final failedKey in [SshSecrets.privateKeyKey(_host.id), SshSecrets.attachTokenKey(_host.id)]) {
    testWidgets('re-entering a private key after a failed read of $failedKey cannot erase other secrets', (
      tester,
    ) async {
      final rig = _Rig();
      rig.secrets.failedKey = failedKey;
      rig.secrets.gate.complete();
      await rig.mount(tester);
      await rig.open(tester);
      expect(find.textContaining('synthetic credential read failure'), findsOneWidget);

      await tester.ensureVisible(rig.key);
      await tester.pumpAndSettle();
      await tester.enterText(rig.key, _privateKey);
      final test = find.widgetWithText(FilledButton, '测试连接');
      await tester.ensureVisible(test);
      await tester.tap(test);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(rig.connections, 1);
      expect(find.textContaining('synthetic credential read failure'), findsOneWidget);
      await rig.save(tester);
      expect(find.byType(SshHostFormPage), findsOneWidget);
      expect(rig.returned, isEmpty);
      expect(rig.secrets.mutations, 0);
      expect(rig.secrets.values[SshSecrets.privateKeyKey(_host.id)], _privateKey);
      expect(rig.secrets.values[SshSecrets.passphraseKey(_host.id)], _passphrase);
      expect(find.textContaining('synthetic credential read failure'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final clear in [false, true]) {
    testWidgets('an optional passphrase can be ${clear ? 'explicitly cleared' : 'absent'} after a complete read', (
      tester,
    ) async {
      final rig = _Rig();
      if (!clear) rig.secrets.values.remove(SshSecrets.passphraseKey(_host.id));
      rig.secrets.gate.complete();
      await rig.mount(tester);
      await rig.open(tester);
      expect(rig.text(tester, rig.key), isEmpty);
      expect(rig.text(tester, rig.passphrase), isEmpty);
      expect(find.text('已保存私钥（留空保持不变）'), findsOneWidget);
      expect(find.byKey(const ValueKey('ssh-clear-passphrase')), clear ? findsOneWidget : findsNothing);
      await rig.rename(tester, _host.name, 'Renamed host');
      if (clear) {
        final clearButton = find.byKey(const ValueKey('ssh-clear-passphrase'));
        await tester.ensureVisible(clearButton);
        await tester.pumpAndSettle();
        await tester.tap(clearButton);
        await tester.pumpAndSettle();
      }
      await rig.save(tester);
      expect(rig.returned.single?.name, 'Renamed host');
      expect(rig.secrets.values[SshSecrets.privateKeyKey(_host.id)], _privateKey);
      expect(rig.secrets.values.containsKey(SshSecrets.passphraseKey(_host.id)), isFalse);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a failed credential read can be retried without saving or showing plugin details', (tester) async {
    final rig = _Rig();
    rig.secrets.failedKey = SshSecrets.privateKeyKey(_host.id);
    rig.secrets.failureCode = 'Exception encountered';
    rig.secrets.gate.complete();
    await rig.mount(tester);
    await rig.open(tester);
    expect(find.textContaining('synthetic credential read failure'), findsNothing);
    expect(find.text('无法读取这台主机的登录凭据。'), findsOneWidget);
    rig.secrets.failedKey = null;
    await tester.ensureVisible(find.text('重试'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('重新填写凭据'), findsNothing);
    expect(rig.secrets.mutations, 0);
    await rig.save(tester);
    expect(rig.returned.single?.id, _host.id);
    expect(rig.secrets.values[SshSecrets.privateKeyKey(_host.id)], _privateKey);
    expect(rig.secrets.values[SshSecrets.passphraseKey(_host.id)], _passphrase);
  });

  testWidgets('only explicit re-entry permits replacing an unreadable item and keeps the readable passphrase', (
    tester,
  ) async {
    final rig = _Rig();
    rig.secrets.failedKey = SshSecrets.privateKeyKey(_host.id);
    rig.secrets.gate.complete();
    await rig.mount(tester);
    await rig.open(tester);
    final reenter = find.widgetWithText(TextButton, '重新填写凭据');
    await tester.ensureVisible(reenter);
    await tester.pumpAndSettle();
    await tester.tap(reenter);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await rig.save(tester);
    expect(rig.returned, isEmpty);
    expect(rig.secrets.mutations, 0);
    await tester.tap(reenter);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '重新填写凭据'));
    await tester.pumpAndSettle();
    await rig.save(tester);
    expect(rig.returned, isEmpty);
    expect(rig.secrets.mutations, 0);
    await tester.enterText(rig.key, 'synthetic-new-key');
    await rig.save(tester);
    expect(rig.returned.single?.id, _host.id);
    expect(rig.secrets.values[SshSecrets.privateKeyKey(_host.id)], 'synthetic-new-key');
    expect(rig.secrets.values[SshSecrets.passphraseKey(_host.id)], _passphrase);
  });

  testWidgets('a credential read error after closing the form stays contained', (tester) async {
    final rig = _Rig();
    rig.secrets.failedKey = SshSecrets.passphraseKey(_host.id);
    await rig.mount(tester);
    await rig.open(tester);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    rig.secrets.gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('Edit host'), findsOneWidget);
    expect(find.textContaining('synthetic credential read failure'), findsNothing);
    expect(rig.secrets.mutations, 0);
    expect(rig.secrets.values[SshSecrets.passphraseKey(_host.id)], _passphrase);
    expect(tester.takeException(), isNull);
  });

  test('explicit credential re-entry can still recover the readable fields', () async {
    SharedPreferences.setMockInitialValues({});
    final secrets = _Secrets()..failedKey = SshSecrets.passphraseKey(_host.id);
    secrets.gate.complete();
    final container = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(secrets)]);
    addTearDown(container.dispose);
    final hosts = container.read(hostsProvider.notifier);
    await hosts.ready;
    final loaded = await hosts.loadSecrets(_host.id);
    expect(loaded.privateKey, _privateKey);
    expect(loaded.passphrase, isNull);
    expect(secrets.mutations, 0);
  });
}

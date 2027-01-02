// Hosts model: persistence (configs in prefs, secrets in the secret store),
// the active host, relay account flow, and activeConnectionProvider
// resolving to the right connection.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/remote/link_status.dart';
import 'package:dsh_app/remote/relay/dsh_remote_backend.dart';
import 'package:dsh_app/remote/relay/relay_backend.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/remote/ssh/ssh_link.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/hive_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/settings_state.dart' show settingsProvider;
import 'package:dsh_app/state/ssh_retention.dart';
import 'package:dsh_app/state/new_chat_modes.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_client/dsh_client.dart' show FileTransferActivity;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_relay.dart';
import 'support/fake_ssh.dart';
import 'support/wait.dart';

class _SlowRelay extends FakeRelayBackend {
  _SlowRelay() : super(user: sampleRelayUser);

  final delayed = Completer<List<RelayHost>>();
  bool delayNext = true;

  @override
  Future<List<RelayHost>> listHosts({bool refresh = false}) {
    if (refresh && delayNext) {
      delayNext = false;
      return delayed.future;
    }
    return super.listHosts(refresh: refresh);
  }
}

class _NoLocal extends LocalConnectionController {
  @override
  Future<HostConnection?> build() async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MemorySecretStore secrets;
  late FakeSshServer server;
  late FakeConnector connector;

  ProviderContainer container({FakeRelayBackend? relay, UrlOpener? opener}) {
    final c = ProviderContainer(
      overrides: [
        secretStoreProvider.overrideWithValue(secrets),
        localConnectionProvider.overrideWith(_NoLocal.new),
        networkKicksProvider.overrideWithValue(const Stream.empty()),
        relayBackendProvider.overrideWithValue(relay ?? FakeRelayBackend()),
        urlOpenerProvider.overrideWithValue(opener ?? (_) async => true),
        sshLinkFactoryProvider.overrideWithValue(
          (ref, config) => SshHostLink(
            config: config,
            loadSecrets: () => ref.read(hostsProvider.notifier).loadSecrets(config.id),
            pinHostKey: (key) => ref.read(hostsProvider.notifier).pinHostKey(config, key),
            transportFactory: server.connect,
            connectClient: connector.call,
            backoff: Backoff(initial: const Duration(milliseconds: 5), maxAttempts: 2),
          ),
        ),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  Future<void> loaded(ProviderContainer c) async {
    await c.read(hostsProvider.notifier).ready;
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    secrets = MemorySecretStore();
    server = FakeSshServer();
    connector = FakeConnector();
  });

  group('HostRef', () {
    test('round-trips and compares by kind + id', () {
      for (final ref in [HostRef.local, const HostRef.ssh('ssh-1'), const HostRef.relay('mac', name: '家里的 Mac')]) {
        expect(HostRef.decode(ref.encode()), ref);
      }
      expect(HostRef.decode(const HostRef.relay('mac', name: 'A').encode()).name, 'A');
      expect(const HostRef.relay('mac', name: 'A'), const HostRef.relay('mac', name: 'B'));
      expect(HostRef.decode(null), HostRef.local);
      expect(HostRef.decode('{oops'), HostRef.local);
      expect(HostRef.decode('{"kind":"ssh"}'), HostRef.local);
    });

    test('labels read well in the chat header', () {
      expect(hostLabel(HostKind.local, null), '本机');
      expect(hostLabel(HostKind.ssh, '电脑'), '电脑 · SSH');
      expect(hostLabel(HostKind.relay, '家里的 Mac'), '家里的 Mac · 远程');
      expect(hostLabel(HostKind.ssh, '一个名字特别特别特别特别长的服务器'), endsWith('… · SSH'));
    });
  });

  group('SshHostConfig', () {
    test('json round-trip, defaults and validation', () {
      final full = sampleSsh.copyWith(workingDirectory: () => '~/code', launchCommand: '~/.nvm/bin/dsh web');
      expect(SshHostConfig.fromJson(jsonDecode(jsonEncode(full.toJson()))), full);
      final min = SshHostConfig.fromJson({'id': 'ssh-x', 'host': 'h', 'user': 'u', 'port': 99999})!;
      expect(min.port, 22);
      expect(min.name, 'h');
      expect(min.launchCommand, 'dsh web');
      expect(min.auth, SshAuthMethod.password);
      expect(min.dshMode, SshDshMode.managed);
      expect(min.compression, isTrue);
      expect(SshHostConfig.fromJson({'host': 'h'}), isNull);
      expect(SshHostConfig.newId(), matches(RegExp(r'^ssh-[0-9a-f]{16}$')));
    });

    test('attach settings and compression round-trip without secrets', () {
      final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: 4080, compression: false);
      expect(SshHostConfig.fromJson(config.toJson()), config);
      expect(config.connectionKey, isNot(sampleSsh.connectionKey));
      expect(sampleSsh.copyWith(compression: false).connectionKey, isNot(sampleSsh.connectionKey));
      expect(config.toJson().containsKey('attachToken'), isFalse);
      expect(SshHostConfig.fromJson({...config.toJson(), 'remotePort': 0}), isNull);
    });

    test('only attach mode uses the DSH destination to distinguish saved hosts', () {
      final attached = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly);
      final moved = attached.copyWith(remoteHost: 'another.invalid');
      expect(moved, isNot(attached));
      expect(moved, isNot(moved.copyWith(remoteHost: 'other.invalid')));
      expect({attached, moved}, contains(SshHostConfig.fromJson(moved.toJson())));
      final managed = sampleSsh.copyWith(remoteHost: 'unused.invalid');
      expect(managed, sampleSsh);
      expect(managed.hashCode, sampleSsh.hashCode);
    });

    test('agents-only mode round-trips without requiring remotePort or attachToken', () {
      final config = sampleSsh.copyWith(dshMode: SshDshMode.none, remotePort: 0);
      expect(SshHostConfig.fromJson(config.toJson())?.dshMode, SshDshMode.none);
      expect(config.connectionKey, isNot(sampleSsh.connectionKey));
      expect(config.connectionKey, isNot(sampleSsh.copyWith(dshMode: SshDshMode.attachOnly).connectionKey));
    });

    test('moving to another machine forgets the pinned key; renaming does not', () {
      expect(sampleSsh.copyWith(name: '新名字').hostKeyFingerprint, isNotNull);
      expect(sampleSsh.copyWith(host: '10.0.0.9').hostKeyFingerprint, isNull);
      expect(sampleSsh.copyWith(port: 2222).hostKeyFingerprint, isNull);
      expect(sampleSsh.copyWith(name: 'x').connectionKey, sampleSsh.connectionKey);
      expect(sampleSsh.copyWith(launchCommand: 'dsh --profile w web').connectionKey, isNot(sampleSsh.connectionKey));
    });
  });

  group('HostsController', () {
    test('persists configs to prefs and secrets to the secret store only', () async {
      final c = container();
      await loaded(c);
      await c.read(hostsProvider.notifier).saveSsh(sampleSsh, secrets: const SshSecrets(password: 'hunter2'));

      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(HostsController.prefsKey)!;
      expect(raw, contains('192.168.1.20'));
      expect(raw, isNot(contains('hunter2')));
      expect(secrets.values[SshSecrets.passwordKey(sampleSsh.id)], 'hunter2');

      // A fresh container (app restart) reads the same host back.
      final again = container();
      await loaded(again);
      expect(again.read(hostsProvider).ssh.single, sampleSsh);
      expect((await again.read(hostsProvider.notifier).loadSecrets(sampleSsh.id)).password, 'hunter2');
    });

    test('attach token stays in secure storage and is removed with the host', () async {
      final c = container();
      await loaded(c);
      final hosts = c.read(hostsProvider.notifier);
      final config = sampleSsh.copyWith(dshMode: SshDshMode.attachOnly, remotePort: 4080);
      await hosts.saveSsh(
        config,
        secrets: const SshSecrets(password: 'pw', attachToken: 'synthetic-token'),
      );
      final raw = (await SharedPreferences.getInstance()).getString(HostsController.prefsKey)!;
      expect(raw, isNot(contains('synthetic-token')));
      expect((await hosts.loadSecrets(config.id)).attachToken, 'synthetic-token');
      expect(secrets.values[SshSecrets.attachTokenKey(config.id)], 'synthetic-token');
      await hosts.removeSsh(config.id);
      expect(secrets.values, isEmpty);
    });

    test('switching back to managed mode drops the attach token', () async {
      final c = container();
      await loaded(c);
      final hosts = c.read(hostsProvider.notifier);
      await hosts.saveSsh(
        sampleSsh.copyWith(dshMode: SshDshMode.attachOnly),
        secrets: const SshSecrets(password: 'pw', attachToken: 'synthetic-token'),
      );
      await hosts.saveSsh(sampleSsh, secrets: const SshSecrets(password: 'pw'));
      expect((await hosts.loadSecrets(sampleSsh.id)).attachToken, isNull);
    });

    test('switching to key auth drops the stored password', () async {
      final c = container();
      await loaded(c);
      final hosts = c.read(hostsProvider.notifier);
      await hosts.saveSsh(sampleSsh, secrets: const SshSecrets(password: 'pw'));
      await hosts.saveSsh(
        sampleSsh.copyWith(auth: SshAuthMethod.privateKey),
        secrets: const SshSecrets(privateKey: '-----BEGIN KEY-----', passphrase: 'pp'),
      );
      expect(
        secrets.values.keys,
        unorderedEquals([SshSecrets.privateKeyKey(sampleSsh.id), SshSecrets.passphraseKey(sampleSsh.id)]),
      );
    });

    test('a save before the initial load completes keeps what was on disk', () async {
      SharedPreferences.setMockInitialValues({
        HostsController.prefsKey: jsonEncode([sampleSsh.toJson()]),
      });
      final c = container();
      final other = sampleSsh.copyWith(name: '服务器', host: '10.0.0.2');
      final second = SshHostConfig.fromJson({...other.toJson(), 'id': 'ssh-other'})!;
      await c.read(hostsProvider.notifier).saveSsh(second);
      expect(c.read(hostsProvider).ssh.map((h) => h.id), [sampleSsh.id, 'ssh-other']);
    });

    test('removing a host while its account edit is binding drafts wins on disk and in memory', () async {
      final c = container();
      final hosts = c.read(hostsProvider.notifier);
      await hosts.saveSsh(sampleSsh);
      final edit = hosts.saveSsh(sampleSsh.copyWith(user: 'bob'));
      final remove = hosts.removeSsh(sampleSsh.id);
      await Future.wait([edit, remove]);
      expect(c.read(hostsProvider).ssh, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(HostsController.decodeSaved(prefs.getString(HostsController.prefsKey)), isEmpty);
    });

    test('a later Hive toggle uses the edited SSH account', () async {
      final c = container();
      final hosts = c.read(hostsProvider.notifier);
      await hosts.saveSsh(sampleSsh.copyWith(joinHive: false));
      await Future.wait([
        hosts.saveSsh(sampleSsh.copyWith(user: 'bob', joinHive: false)),
        hosts.setSshJoinHive(sampleSsh.id, true),
      ]);
      final host = c.read(hostsProvider).ssh.single;
      expect(host.user, 'bob');
      expect(host.joinHive, isTrue);
    });

    test('replacing an SSH account cannot inherit a permission awaiting confirmation before restart', () async {
      final oldKey = jsonEncode(['ssh', sampleSsh.id, 'same']);
      SharedPreferences.setMockInitialValues({
        HostsController.prefsKey: jsonEncode([sampleSsh.toJson()]),
        OwedSetups.preferenceKey: jsonEncode({
          oldKey: {'permission': 'danger-full-access', 'preset': 'minimal'},
        }),
      });
      final hosts = container().read(hostsProvider.notifier);
      await hosts.saveSsh(sampleSsh.copyWith(user: 'bob'));
      final prefs = await SharedPreferences.getInstance();
      final saved = jsonDecode(prefs.getString(OwedSetups.preferenceKey)!) as Map;
      expect(saved, isNot(contains(oldKey)));
      final original = jsonEncode(['ssh', sampleSsh.id, 'same', sshDraftTarget(sampleSsh)]);
      expect(saved[original], {'permission': 'danger-full-access', 'preset': 'minimal'});
    });

    test('removing an unopened SSH host keeps legacy drafts away from a reused id', () async {
      final host = HostRef.ssh(sampleSsh.id);
      final oldKey = chatDraftKey(host, 'same');
      SharedPreferences.setMockInitialValues({
        HostsController.prefsKey: jsonEncode([sampleSsh.toJson()]),
        DraftStore.preferenceKey: jsonEncode({
          oldKey: {'t': 'original draft', 'at': 2, 'scoped': true},
        }),
      });
      final hosts = container().read(hostsProvider.notifier);
      await hosts.removeSsh(sampleSsh.id);
      final other = sampleSsh.copyWith(user: 'bob');
      await hosts.saveSsh(other);
      final cold = container();
      await cold.read(draftStoreProvider.notifier).flush();
      final restored = cold.read(draftStoreProvider).drafts;
      expect(restored[chatDraftKey(host, 'same', sshTarget: sshDraftTarget(other))], isNull);
      expect(restored[chatDraftKey(host, 'same', sshTarget: sshDraftTarget(sampleSsh))]?.text, 'original draft');
    });

    test('a pending key prompt cannot pin or reset a replacement host', () async {
      final c = container();
      final hosts = c.read(hostsProvider.notifier);
      final unpinned = sampleSsh.copyWith(hostKeyFingerprint: () => null, hostKeyType: () => null);
      await hosts.saveSsh(unpinned);
      final moved = unpinned.copyWith(host: 'another.example.test');
      const key = PresentedHostKey('ssh-ed25519', 'SHA256:old');
      final save = hosts.saveSsh(moved);
      expect(await hosts.pinHostKey(unpinned, key), isFalse);
      await save;
      expect(c.read(hostsProvider).ssh.single, moved);
      await hosts.saveSsh(sampleSsh.copyWith(name: 'renamed'));
      expect(await hosts.resetHostKey(moved), isFalse);
      expect(c.read(hostsProvider).ssh.single.hostKeyFingerprint, sampleSsh.hostKeyFingerprint);
      expect(await hosts.resetHostKey(sampleSsh), isTrue);
      expect(c.read(hostsProvider).ssh.single.name, 'renamed');
    });

    test('pin / reset host key', () async {
      final c = container();
      await loaded(c);
      final hosts = c.read(hostsProvider.notifier);
      await hosts.saveSsh(sampleSsh.copyWith(hostKeyFingerprint: () => null, hostKeyType: () => null));
      await hosts.pinHostKey(c.read(hostsProvider).ssh.single, const PresentedHostKey('ssh-ed25519', 'SHA256:abc'));
      expect(c.read(hostsProvider).sshById(sampleSsh.id)!.hostKeyFingerprint, 'SHA256:abc');
      await hosts.resetHostKey(c.read(hostsProvider).ssh.single);
      expect(c.read(hostsProvider).sshById(sampleSsh.id)!.hostKeyFingerprint, isNull);
    });

    test('removing the active host deletes its secrets and falls back to 本机', () async {
      final c = container();
      await loaded(c);
      final hosts = c.read(hostsProvider.notifier);
      await hosts.saveSsh(sampleSsh, secrets: const SshSecrets(password: 'pw'));
      c.read(activeHostProvider.notifier).select(HostRef.ssh(sampleSsh.id));
      c.read(currentSessionProvider.notifier).select('old-ssh-chat');
      await hosts.removeSsh(sampleSsh.id);
      expect(c.read(hostsProvider).ssh, isEmpty);
      expect(secrets.values, isEmpty);
      expect(c.read(activeHostProvider), HostRef.local);
      expect(c.read(currentSessionProvider), isNull);
    });
  });

  group('active host', () {
    test('is persisted and switching resets the open conversation', () async {
      final c = container();
      await Future<void>.delayed(Duration.zero);
      c.read(currentSessionProvider.notifier).select('local-session');
      c.read(activeHostProvider.notifier).select(const HostRef.ssh('ssh-test'));
      expect(c.read(currentSessionProvider), isNull);
      await Future<void>.delayed(Duration.zero);
      final prefs = await SharedPreferences.getInstance();
      expect(HostRef.decode(prefs.getString(ActiveHostController.prefsKey)), const HostRef.ssh('ssh-test'));

      final again = container();
      again.read(activeHostProvider);
      await until(again, activeHostProvider, (host) => host == const HostRef.ssh('ssh-test'), what: '已恢复活动主机');
      expect(again.read(activeHostProvider), const HostRef.ssh('ssh-test'));
    });
  });

  group('SSH reuse', () {
    final host = HostRef.ssh(sampleSsh.id);

    Future<ProviderContainer> saved({bool retain = true}) async {
      final c = container();
      await loaded(c);
      await c.read(hostsProvider.notifier).saveSsh(sampleSsh, secrets: const SshSecrets(password: 'pw'));
      expect(await c.read(retainSshProvider.future), isFalse);
      if (retain) await c.read(retainSshProvider.notifier).set(true);
      return c;
    }

    test('presence does not dial, reuse does not redial, disabling closes an unused host', () async {
      final c = await saved();
      final passive = c.listen(sshPresenceProvider(host.id), (_, _) {});
      addTearDown(passive.close);
      expect(passive.read(), isNull);
      expect(c.exists(hostLinkProvider(host)), isFalse);
      final active = c.listen(activeConnectionProvider, (_, _) {});
      addTearDown(active.close);
      final select = c.read(activeHostProvider.notifier).select;
      select(host);
      await until(c, activeConnectionProvider, (s) => s.value != null, what: 'initial SSH connection');
      final client = active.read().requireValue!.client;
      select(HostRef.local);
      await c.pump();
      expect(passive.read(), HostLinkPhase.connected);
      expect(server.last.isClosed, isFalse);
      await c.read(hostsProvider.notifier).saveSsh(sampleSsh.copyWith(name: 'Lab'));
      select(host);
      await until(c, activeConnectionProvider, (s) => s.value != null, what: 'reuse SSH connection');
      expect(active.read().requireValue!.client, same(client));
      expect(active.read().requireValue!.name, 'Lab');
      expect(server.connects, hasLength(1));
      select(HostRef.local);
      await c.pump();
      await c.read(retainSshProvider.notifier).set(false);
      await c.pump();
      await server.last.done.timeout(const Duration(seconds: 5));
      expect(server.last.isClosed, isTrue);
      expect(passive.read(), HostLinkPhase.idle);
      expect(server.connects, hasLength(1));
    });

    test('the default releases a link when the last consumer leaves', () async {
      final c = await saved(retain: false);
      final active = c.listen(remoteConnectionProvider(host), (_, _) {});
      await c.read(remoteConnectionProvider(host).future);
      active.close();
      await c.pump();
      await server.last.done.timeout(const Duration(seconds: 5));
      expect(server.last.isClosed, isTrue);
    });

    test('a new SSH address does not inherit the released status of another device', () async {
      final c = await saved();
      final passive = c.listen(sshPresenceProvider(host.id), (_, _) {});
      addTearDown(passive.close);
      final active = c.listen(remoteConnectionProvider(host), (_, _) {});
      await c.read(remoteConnectionProvider(host).future);
      active.close();
      await c.pump();
      expect(passive.read(), HostLinkPhase.connected);
      await c.read(hostsProvider.notifier).saveSsh(sampleSsh.copyWith(host: 'changed.invalid'));
      await c.pump();
      await server.last.done.timeout(const Duration(seconds: 5));
      expect(server.connects, hasLength(1));
      expect(passive.read(), isNull);
    });

    Future<SshHostLink> selectSsh(ProviderContainer c) async {
      final active = c.listen(activeConnectionProvider, (_, _) {});
      addTearDown(active.close);
      c.read(activeHostProvider.notifier).select(host);
      await until(c, activeConnectionProvider, (s) => s.value != null, what: 'initial SSH connection');
      return c.read(hostLinkProvider(host))! as SshHostLink;
    }

    Future<bool> stop(ProviderContainer c, SshHostLink link) =>
        c.read(sshStoppedProvider(host.id).notifier).stop(link, link.endpoint!);

    Future<HostLinkError?> restart(ProviderContainer c, SshHostLink link) =>
        c.read(sshStoppedProvider(host.id).notifier).restart(link, link.endpoint!);

    test('restart suspends every observer and retry until the exact process exits, keeping the chat', () async {
      final c = await saved();
      final link = await selectSsh(c);
      final transport = server.last;
      final old = link.currentClient;
      c.read(currentSessionProvider.notifier).select('active-chat');
      final observer = c.listen(remoteConnectionProvider(host), (_, _) {});
      addTearDown(observer.close);
      final status = c.listen(hostLinkStatusProvider(host), (_, _) {});
      addTearDown(status.close);
      final gate = server.remote.pendingStop = Completer<void>();
      final restarting = restart(c, link);
      final immediateClient = c.read(activeConnectionProvider).value?.client;
      await c.pump();
      c.read(remoteConnectionProvider(host).notifier).retry();
      await c.pump();
      expect(status.read().requireValue.isBusy, isTrue);
      expect(c.read(activeHostProvider), host);
      expect(c.read(activeConnectionProvider).requireValue, isNull);
      expect(observer.read().requireValue, isNull);
      expect(server.connects, hasLength(1));
      gate.complete();
      expect(await restarting, isNull);
      final current = await c.read(remoteConnectionProvider(host).future);
      expect(current!.client, isNot(same(old)));
      expect(transport.scripts.last, contains('DSHAPP stopped'));
      expect(server.transports.expand((ssh) => ssh.scripts), isNot(contains(contains('kill -9'))));
      expect(immediateClient, isNull, reason: 'a send started in this event must not see the retired client');
      expect(server.remote.launches, 2);
      expect(server.connects, hasLength(2));
      expect(c.read(activeHostProvider), host);
      expect(c.read(currentSessionProvider), 'active-chat');
    });

    for (final lost in [false, true]) {
      test('restart stays suspended after ${lost ? "lost SSH" : "a PID mismatch"} until retry', () async {
        final c = await saved(retain: false);
        final link = await selectSsh(c);
        final gate = server.remote.pendingStop = Completer<void>();
        final restarting = restart(c, link);
        if (lost) {
          gate.completeError(StateError('transport lost'));
        } else {
          server.remote.pid = 9999;
          gate.complete();
        }
        expect(await restarting, isNotNull);
        await c.pump();
        expect(await c.read(remoteConnectionProvider(host).future), isNull);
        await until(c, hostLinkStatusProvider(host), (s) => s.value?.canRetry == true, what: 'manual retry offered');
        expect(server.connects, hasLength(1));
        expect(server.remote.pid, lost ? 1001 : 9999);
        c.read(remoteConnectionProvider(host).notifier).retry();
        await until(c, activeConnectionProvider, (s) => s.value != null, what: 'explicit recovery');
        expect(server.connects, hasLength(2));
        expect(server.remote.launches, 1);
      });
    }

    for (final switchHost in [false, true]) {
      test('restart does not dial after changing the ${switchHost ? "selection" : "address"}', () async {
        final c = await saved();
        final link = await selectSsh(c);
        final observer = c.listen(remoteConnectionProvider(host), (_, _) {});
        addTearDown(observer.close);
        final gate = server.remote.pendingStop = Completer<void>();
        final restarting = restart(c, link);
        if (switchHost) {
          c.read(activeHostProvider.notifier).select(HostRef.local);
        } else {
          await c.read(hostsProvider.notifier).saveSsh(sampleSsh.copyWith(host: 'new.invalid'));
        }
        await c.pump();
        gate.complete();
        expect(await restarting, isNotNull);
        await c.pump();
        expect(c.read(activeHostProvider), switchHost ? HostRef.local : host);
        expect(observer.read().requireValue, isNull);
        expect(server.remote.pid, isNull);
        expect(server.connects, hasLength(1));
        if (switchHost) {
          c.read(activeHostProvider.notifier).select(host);
        } else {
          c.read(remoteConnectionProvider(host).notifier).retry();
        }
        await until(
          c,
          activeConnectionProvider,
          (s) => switchHost ? s.value != null : s.hasError,
          what: 'explicit selection',
        );
        if (!switchHost) {
          final error = c.read(activeConnectionProvider).error as HostLinkError;
          expect(error.kind, HostLinkErrorKind.hostKeyUnverified);
        }
        expect(server.connects.last.host, switchHost ? sampleSsh.host : 'new.invalid');
      });
    }

    test('a managed stop retires a client held by another observer until explicit selection', () async {
      final c = await saved();
      final link = await selectSsh(c);
      final observer = c.listen(remoteConnectionProvider(host), (_, _) {});
      addTearDown(observer.close);
      final old = observer.read().requireValue!;
      expect(await stop(c, link), isTrue);
      await c.pump();
      expect(observer.read().requireValue, isNull);
      expect(server.remote.pid, isNull);
      c.read(activeHostProvider.notifier).select(host);
      final current = await c.read(remoteConnectionProvider(host).future);
      expect(current!.client, isNot(same(old.client)));
      expect(server.remote.launches, 2);
    });

    test('opening Hive must not restart an explicitly stopped SSH process', () async {
      final c = await saved(retain: false);
      await c.read(hostsProvider.notifier).setSshJoinHive(host.id, true);
      final link = await selectSsh(c);
      expect(await stop(c, link), isTrue);
      await c.pump();
      await until(c, settingsProvider, (s) => s.loaded, what: 'Hive preferences');
      final hive = c.listen(hiveSourcesProvider, (_, _) {});
      addTearDown(hive.close);
      expect(hive.read().singleWhere((source) => source.host == host).client, isNull);
      expect(c.exists(remoteConnectionProvider(host)), isTrue);
      expect(await c.read(remoteConnectionProvider(host).future), isNull);
      expect(server.remote.pid, isNull);
      expect(server.connects, hasLength(1));
    });

    test('selecting the host during a pending stop waits for the old process before reconnecting', () async {
      final c = await saved();
      final link = await selectSsh(c);
      final gate = server.remote.pendingStop = Completer<void>();
      final stopping = stop(c, link);
      await c.pump();
      c.read(activeHostProvider.notifier).select(host);
      await c.read(remoteConnectionProvider(host).future);
      final connectionsDuringStop = server.connects.length;
      gate.complete();
      expect(await stopping, isTrue);
      expect(connectionsDuringStop, 1);
      await until(c, activeConnectionProvider, (s) => s.value != null, what: 'reopened SSH');
      expect(server.remote.launches, 2);
    });

    test('a failed stop permits reselecting and retrying SSH without starting another process', () async {
      final c = await saved(retain: false);
      final link = await selectSsh(c);
      final gate = server.remote.pendingStop = Completer<void>();
      final stopping = expectLater(stop(c, link), throwsStateError);
      gate.completeError(StateError('disconnected'));
      await stopping;
      await c.pump();
      server.failNext.add(const HostLinkError(HostLinkErrorKind.unreachable, 'offline'));
      c.read(activeHostProvider.notifier).select(host);
      await until(c, activeConnectionProvider, (s) => s.hasError, what: 'failed SSH after selecting');
      c.read(remoteConnectionProvider(host).notifier).retry();
      await until(c, activeConnectionProvider, (s) => s.value != null, what: 'manual SSH retry');
      expect(server.remote.launches, 1);
      expect(server.connects, hasLength(3));
    });

    test('an edited SSH login still connects when the host remains selected', () async {
      final c = await saved();
      final previous = (await selectSsh(c)).currentClient!;
      await c
          .read(hostsProvider.notifier)
          .saveSsh(
            sampleSsh.copyWith(user: 'new-user'),
            secrets: const SshSecrets(password: 'new-password'),
          );
      final current = await c.read(remoteConnectionProvider(host).future);
      expect(current!.client, isNot(same(previous)));
      expect(server.connects.map((params) => params.username), [sampleSsh.user, 'new-user']);
    });

    for (final settled in [false, true]) {
      test('changing address during a stop does not dial or suppress the new host (settled: $settled)', () async {
        final c = await saved();
        final link = await selectSsh(c);
        final gate = server.remote.pendingStop = Completer<void>();
        final stopping = stop(c, link);
        if (settled) await c.pump();
        await c.read(hostsProvider.notifier).saveSsh(sampleSsh.copyWith(host: 'other.invalid'));
        final other = c.listen(hostLinkProvider(host), (_, _) {});
        addTearDown(other.close);
        final current = other.read()! as SshHostLink;
        expect(current.config.host, 'other.invalid');
        gate.complete();
        expect(await stopping, isTrue);
        await c.pump();
        expect(other.read(), same(current));
        expect(server.connects.map((params) => params.host), [sampleSsh.host]);
      });
    }

    test('disabling SSH retention lets the last file transfer finish before closing', () async {
      final c = await saved();
      final observer = c.listen(remoteConnectionProvider(host), (_, _) {});
      final connection = (await c.read(remoteConnectionProvider(host).future))!;
      final pending = Completer<void>();
      final transfer = connection.client.trackFileTransfer(pending.future);
      observer.close();
      await c.pump();
      await c.read(retainSshProvider.notifier).set(false);
      await c.pump();
      final held = c.exists(hostLinkProvider(host)) && !server.last.isClosed;
      pending.complete();
      await transfer;
      await c.pump();
      await server.last.done.timeout(const Duration(seconds: 5));
      expect(held, isTrue);
      expect(server.connects, hasLength(1));
    });

    test('deleting a retained SSH host closes its tunnel without another dial', () async {
      final c = await saved();
      final active = c.listen(remoteConnectionProvider(host), (_, _) {});
      final connection = (await c.read(remoteConnectionProvider(host).future))!;
      final pending = Completer<void>();
      final transfer = connection.client.trackFileTransfer(pending.future);
      active.close();
      await c.pump();
      expect(server.last.isClosed, isFalse);
      await c.read(hostsProvider.notifier).removeSsh(host.id);
      await c.pump();
      await server.last.done.timeout(const Duration(seconds: 5));
      expect(server.last.isClosed, isTrue);
      pending.complete();
      await transfer;
      expect(server.connects, hasLength(1));
    });
  });

  group('activeConnectionProvider', () {
    test('本机 → the local connection', () async {
      final c = container();
      final sub = c.listen(activeConnectionProvider, (_, _) {});
      addTearDown(sub.close);
      await until(c, activeConnectionProvider, (s) => !s.isLoading, what: '本机连接状态');
      expect(c.read(activeConnectionProvider).value, isNull);
    });

    test('SSH host → a remote HostConnection with a meaningful label and cwd', () async {
      final c = container();
      await loaded(c);
      await c
          .read(hostsProvider.notifier)
          .saveSsh(
            sampleSsh.copyWith(workingDirectory: () => '~/code'),
            secrets: const SshSecrets(password: 'pw'),
          );
      c.read(activeHostProvider.notifier).select(HostRef.ssh(sampleSsh.id));
      final seen = <AsyncValue<HostConnection?>>[];
      final sub = c.listen(activeConnectionProvider, (_, next) => seen.add(next), fireImmediately: true);
      addTearDown(sub.close);
      final statuses = c.listen(hostLinkStatusProvider(HostRef.ssh(sampleSsh.id)), (_, _) {});
      addTearDown(statuses.close);

      await until(c, activeConnectionProvider, (s) => s.value != null, what: '远程主机连接成功');
      final conn = c.read(activeConnectionProvider).value!;
      expect(conn.isLocal, isFalse);
      expect(conn.kind, HostKind.ssh);
      expect(conn.label, '电脑 · SSH');
      expect(conn.workingDirectory, '/home/me/code');
      expect(seen.first.isLoading, isTrue);
      expect(c.read(hostLinkStatusProvider(HostRef.ssh(sampleSsh.id))).value?.isConnected, isTrue);

      // Switching back to 本机 closes the SSH link (once nothing watches it).
      statuses.close();
      final closed = server.last.done;
      c.read(activeHostProvider.notifier).select(HostRef.local);
      await until(c, activeConnectionProvider, (s) => !s.isLoading && s.value == null, what: '已切回本机');
      await closed.timeout(const Duration(seconds: 5), onTimeout: () => fail('等待超时：旧 SSH 已关闭'));
      expect(c.read(activeConnectionProvider).value, isNull);
      expect(server.last.isClosed, isTrue);
    });

    test('resetting and pinning a changed key recovers the same active link', () async {
      final c = container();
      await loaded(c);
      await c
          .read(hostsProvider.notifier)
          .saveSsh(
            sampleSsh.copyWith(hostKeyFingerprint: () => 'SHA256:old'),
            secrets: const SshSecrets(password: 'pw'),
          );
      final host = HostRef.ssh(sampleSsh.id);
      c.read(activeHostProvider.notifier).select(host);
      final sub = c.listen(activeConnectionProvider, (_, _) {});
      addTearDown(sub.close);
      await until(c, activeConnectionProvider, (s) => s.hasError, what: '指纹不一致');
      final link = c.read(hostLinkProvider(host));
      await c.read(hostsProvider.notifier).resetHostKey(c.read(hostsProvider).ssh.single);
      await c.read(hostsProvider.notifier).pinHostKey(c.read(hostsProvider).ssh.single, server.hostKey);
      await until(c, activeConnectionProvider, (s) => s.value != null, what: '新指纹连接成功');
      expect(c.read(hostLinkProvider(host)), same(link));
      expect(c.read(activeConnectionProvider).value?.client, same(link!.currentClient));
    });

    test('cwd changes immediately without reconnecting the transport', () async {
      final c = container();
      await loaded(c);
      await c.read(hostsProvider.notifier).saveSsh(sampleSsh, secrets: const SshSecrets(password: 'pw'));
      final host = HostRef.ssh(sampleSsh.id);
      c.read(activeHostProvider.notifier).select(host);
      final sub = c.listen(activeConnectionProvider, (_, _) {});
      addTearDown(sub.close);
      await until(c, activeConnectionProvider, (s) => s.value != null, what: 'SSH 已连接');
      final client = c.read(activeConnectionProvider).value!.client;
      await c.read(hostsProvider.notifier).saveSsh(sampleSsh.copyWith(workingDirectory: () => '~/new'));
      await until(c, activeConnectionProvider, (s) => s.value?.workingDirectory == '/home/me/new', what: '工作目录已更新');
      expect(server.transports, hasLength(1));
      expect(c.read(activeConnectionProvider).value!.client, same(client));
    });

    test('name and fingerprint changes keep the existing link and transport', () async {
      final c = container();
      await loaded(c);
      await c.read(hostsProvider.notifier).saveSsh(sampleSsh, secrets: const SshSecrets(password: 'pw'));
      final host = HostRef.ssh(sampleSsh.id);
      c.read(activeHostProvider.notifier).select(host);
      final sub = c.listen(activeConnectionProvider, (_, _) {});
      addTearDown(sub.close);
      await until(c, activeConnectionProvider, (s) => s.value != null, what: 'SSH 已连接');
      final link = c.read(hostLinkProvider(host));
      await c
          .read(hostsProvider.notifier)
          .saveSsh(sampleSsh.copyWith(name: '办公室', hostKeyFingerprint: () => 'SHA256:next'));
      await until(c, activeConnectionProvider, (s) => s.value?.label == '办公室 · SSH', what: '主机名已更新');
      expect(c.read(hostLinkProvider(host)), same(link));
      expect(server.transports, hasLength(1));
      expect((link as SshHostLink).config.hostKeyFingerprint, 'SHA256:next');
    });

    test('a failed SSH host surfaces as AsyncError, and retry recovers', () async {
      server.failNext.add(const HostLinkError(HostLinkErrorKind.authFailed, '登录被拒绝'));
      final c = container();
      await loaded(c);
      await c.read(hostsProvider.notifier).saveSsh(sampleSsh, secrets: const SshSecrets(password: 'pw'));
      final host = HostRef.ssh(sampleSsh.id);
      c.read(activeHostProvider.notifier).select(host);
      final sub = c.listen(activeConnectionProvider, (_, _) {});
      addTearDown(sub.close);
      await until(c, activeConnectionProvider, (s) => s.hasError, what: 'SSH 连接失败');
      expect(c.read(activeConnectionProvider).hasError, isTrue);

      c.read(remoteConnectionProvider(host).notifier).retry();
      await until(c, activeConnectionProvider, (s) => s.value != null, what: 'SSH 重试成功');
      expect(c.read(activeConnectionProvider).value?.label, '电脑 · SSH');
    });

    test('an unknown SSH host waits for the saved list and never opens 本机', () async {
      final c = container();
      c.read(activeHostProvider.notifier).select(const HostRef.ssh('ssh-gone'));
      expect(c.read(activeConnectionProvider).isLoading, isTrue);
      await loaded(c);
      final connection = c.read(activeConnectionProvider);
      expect(connection.error, isA<HostLinkError>().having((e) => e.kind, 'kind', HostLinkErrorKind.unavailable));
      expect(c.exists(localConnectionProvider), isFalse);
      expect(server.transports, isEmpty);
    });

    test('relay host → connects through the backend', () async {
      final relay = FakeRelayBackend(user: sampleRelayUser);
      final c = container(relay: relay);
      await c.read(relayAccountProvider.future);
      c.read(activeHostProvider.notifier).select(const HostRef.relay('mac', name: '家里的 Mac'));
      final sub = c.listen(activeConnectionProvider, (_, _) {});
      addTearDown(sub.close);
      await until(c, activeConnectionProvider, (s) => s.value != null, what: '远程主机连接成功');
      expect(c.read(activeConnectionProvider).value?.label, '家里的 Mac · 远程');
      expect(relay.connected, ['mac']);
    });

    test('offline relay host fails with a clear reason', () async {
      final relay = FakeRelayBackend(user: sampleRelayUser);
      final c = container(relay: relay);
      await c.read(relayAccountProvider.future);
      c.read(activeHostProvider.notifier).select(const HostRef.relay('nas'));
      final sub = c.listen(activeConnectionProvider, (_, _) {});
      addTearDown(sub.close);
      final statuses = c.listen(hostLinkStatusProvider(const HostRef.relay('nas')), (_, _) {});
      addTearDown(statuses.close);
      await until(
        c,
        hostLinkStatusProvider(const HostRef.relay('nas')),
        (s) => s.value?.error?.kind == HostLinkErrorKind.hostOffline,
        what: '主机离线状态',
      );
      final status = c.read(hostLinkStatusProvider(const HostRef.relay('nas'))).value;
      expect(status?.error?.kind, HostLinkErrorKind.hostOffline);
      expect(relay.connected, isEmpty);
    });
  });

  group('relay account', () {
    test('a slow presence refresh cannot undo a later explicit refresh', () async {
      final relay = _SlowRelay();
      final c = container(relay: relay);
      await c.read(relayAccountProvider.future);
      final controller = c.read(relayAccountProvider.notifier);
      final first = controller.refresh();
      relay.hosts = const [RelayHost(id: 'mac', name: 'Mac', online: true)];
      await controller.refresh();
      relay.delayed.complete(const [RelayHost(id: 'mac', name: 'Mac', online: false)]);
      await first;
      expect(c.read(relayAccountProvider).requireValue.hosts.single.online, isTrue);
    });

    test('recheck clears a revoked account and its host list', () async {
      final relay = FakeRelayBackend(user: sampleRelayUser);
      final c = container(relay: relay);
      await c.read(relayAccountProvider.future);
      relay.user = null;
      await c.read(relayAccountProvider.notifier).recheck();
      expect(c.read(relayAccountProvider).value!.signedIn, isFalse);
      expect(c.read(relayAccountProvider).value!.hosts, isEmpty);
    });

    test('refresh failure keeps the list, flags it and rechecks the account', () async {
      final relay = FakeRelayBackend(user: sampleRelayUser);
      final c = container(relay: relay);
      await c.read(relayAccountProvider.future);
      relay.listError = StateError('secret server failure');
      await c.read(relayAccountProvider.notifier).refresh();
      expect(c.read(relayAccountProvider).value!.hostsFailed, isTrue);
      expect(c.read(relayAccountProvider).value!.hosts, isNotEmpty);
      expect(c.read(relayAccountProvider).value!.error, isNull);
      relay.user = null;
      await c.read(relayAccountProvider.notifier).refresh();
      expect(c.read(relayAccountProvider).value!.signedIn, isFalse);
    });

    test('initial host-list failure is distinct from an empty account', () async {
      final relay = FakeRelayBackend(user: sampleRelayUser)..listError = StateError('raw');
      final c = container(relay: relay);
      final account = await c.read(relayAccountProvider.future);
      expect(account.signedIn, isTrue);
      expect(account.hostsFailed, isTrue);
      expect(account.hosts, isEmpty);
    });

    test('unavailable backend: not signed in, login disabled', () async {
      final c = ProviderContainer(
        overrides: [
          secretStoreProvider.overrideWithValue(secrets),
          relayBackendProvider.overrideWithValue(const UnavailableRelayBackend()),
        ],
      );
      addTearDown(c.dispose);
      final state = await c.read(relayAccountProvider.future);
      expect(state.available, isFalse);
      expect(state.signedIn, isFalse);
    });

    test('default backend is dsh_remote: available, signed out with an empty store', () async {
      final c = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(secrets)]);
      addTearDown(c.dispose);
      expect(c.read(relayBackendProvider), isA<DshRemoteRelayBackend>());
      final state = await c.read(relayAccountProvider.future);
      expect(state.available, isTrue);
      expect(state.server, 'dsh.r2049.cn');
      expect(state.signedIn, isFalse);
    });

    test('a signed-out state carries the Server sign-in providers', () async {
      final c = container(relay: FakeRelayBackend());
      final state = await c.read(relayAccountProvider.future);
      expect(state.providers.map((p) => p.id), ['zhihu', 'github', 'google']);
      expect(state.providers.first.displayName, '知乎');
    });

    test('login(providerId) signs in with that provider', () async {
      final relay = FakeRelayBackend();
      final opened = <Uri>[];
      final c = container(
        relay: relay,
        opener: (u) async {
          opened.add(u);
          return true;
        },
      );
      await c.read(relayAccountProvider.future);
      final login = c.read(relayAccountProvider.notifier).login(providerId: 'github');
      await until(c, relayAccountProvider, (s) => s.value?.loginUrl != null, what: 'GitHub 登录已打开');
      expect(relay.loginProviderIds, ['github']);
      expect(opened.single.host, 'dsh.r2049.cn');
      relay.pendingLogin!.complete(sampleRelayUser);
      await login;
      expect(c.read(relayAccountProvider).value!.user!.provider, 'github');
    });

    test('browser login: opens the URL, waits, then lists hosts', () async {
      final relay = FakeRelayBackend();
      final opened = <Uri>[];
      final c2 = container(
        relay: relay,
        opener: (u) async {
          opened.add(u);
          return true;
        },
      );
      await c2.read(relayAccountProvider.future);
      final login = c2.read(relayAccountProvider.notifier).login();
      await until(c2, relayAccountProvider, (s) => s.value?.loginUrl != null, what: '浏览器登录已打开');
      expect(c2.read(relayAccountProvider).value!.loggingIn, isTrue);
      expect(opened.single.host, 'dsh.r2049.cn');
      relay.pendingLogin!.complete(sampleRelayUser);
      await login;
      final state = c2.read(relayAccountProvider).value!;
      expect(state.signedIn, isTrue);
      expect(state.loggingIn, isFalse);
      expect(state.hosts.map((h) => h.name), ['家里的 Mac', '书房 NAS']);
    });

    test('logout while a relay host is active switches back to 本机', () async {
      final c = container(relay: FakeRelayBackend(user: sampleRelayUser));
      await c.read(relayAccountProvider.future);
      c.read(activeHostProvider.notifier).select(const HostRef.relay('mac'));
      await c.read(relayAccountProvider.notifier).logout();
      expect(c.read(activeHostProvider), HostRef.local);
      expect(c.read(relayAccountProvider).value!.signedIn, isFalse);
    });
  });

  test('RelayHost subtitle', () {
    expect(sampleRelayHosts.first.subtitle, 'macOS · Harness 0.2.1-rc.2');
    expect(const RelayHost(id: 'x', name: 'x', online: false).subtitle, '离线');
  });

  test('status summaries', () {
    expect(const HostLinkStatus(HostLinkPhase.reconnecting, attempt: 3).summary, contains('第 3 次'));
    expect(HostLinkStatus.idle.summary, '未连接');
    expect(const HostLinkStatus(HostLinkPhase.connecting).withStep(HostLinkStep.tunnel).completed, {
      HostLinkStep.connect,
      HostLinkStep.verifyHostKey,
      HostLinkStep.startDsh,
    });
  });
}

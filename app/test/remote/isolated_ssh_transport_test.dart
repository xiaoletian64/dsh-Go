import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/remote/link_status.dart';
import 'package:dsh_app/remote/ssh/isolated_ssh_transport.dart';
import 'package:dsh_app/remote/ssh/ssh_host_config.dart';
import 'package:dsh_app/remote/ssh/ssh_transport.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the default SSH factory maps startup errors in the selected language', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final open = container.read(sshTransportFactoryProvider);
    expect(open, IsolatedSshTransport.connect);
    final previous = AppLocale.current;
    addTearDown(() => AppLocale.use(previous));
    AppLocale.use(AppLocale.en);
    await expectLater(
      open(
        const SshConnectParams(
          host: '127.0.0.1',
          port: 22,
          username: 'test',
          auth: SshAuthMethod.password,
          secrets: SshSecrets(),
        ),
        (_) => fail('no credentials'),
      ),
      throwsA(isA<HostLinkError>().having((e) => e.message, 'message', appL10n.remoteErrPasswordMissing)),
    );
  });

  // The opt-in fixture uses the same temporary loopback sshd and throwaway
  // key files as live_ssh_test.dart. No DSH installation is required.
  final env = Platform.environment;
  final enabled =
      env['DSH_APP_LIVE_SSH'] == '1' &&
      (env['DSH_APP_LIVE_SSH_HOST'] ?? '127.0.0.1') == '127.0.0.1' &&
      env['DSH_APP_LIVE_SSH_HOST_PUB'] != null;

  group('loopback SSH worker', () {
    late SshConnectParams params;
    late String expected;
    setUpAll(() {
      params = SshConnectParams(
        host: '127.0.0.1',
        port: int.parse(env['DSH_APP_LIVE_SSH_PORT'] ?? '22'),
        username: env['DSH_APP_LIVE_SSH_USER'] ?? env['USER']!,
        auth: SshAuthMethod.privateKey,
        secrets: SshSecrets(privateKey: File(env['DSH_APP_LIVE_SSH_KEY']!).readAsStringSync()),
      );
      expected = Process.runSync('ssh-keygen', [
        '-lf',
        env['DSH_APP_LIVE_SSH_HOST_PUB']!,
      ]).stdout.toString().split(' ')[1];
    });

    Future<IsolatedSshTransport> login() async {
      final ssh = await IsolatedSshTransport.connect(params, (key) => key.fingerprint == expected);
      addTearDown(() async {
        ssh.close();
        await ssh.done;
      });
      return ssh;
    }

    test('host key decisions run on the caller and retain their typed failure', () async {
      var visits = 0;
      await expectLater(
        IsolatedSshTransport.connect(params, (key) async {
          expect(key.fingerprint, expected);
          visits++;
          throw const HostLinkError(HostLinkErrorKind.other, 'decision');
        }),
        throwsA(isA<HostLinkError>().having((e) => e.message, 'message', 'decision')),
      );
      expect(visits, 1);
    });

    test('cancellation does not wait for an outstanding trust dialog', () async {
      final prompted = Completer<void>();
      final decision = Completer<bool>();
      final cancelled = Completer<void>();
      final opening = IsolatedSshTransport.connect(
        SshConnectParams(
          host: params.host,
          port: params.port,
          username: params.username,
          auth: params.auth,
          secrets: params.secrets,
          cancelled: cancelled.future,
        ),
        (_) {
          prompted.complete();
          return decision.future;
        },
      );
      final failed = expectLater(opening, throwsA(isA<SshExecClosed>()));
      await prompted.future;
      cancelled.complete();
      await failed.timeout(const Duration(seconds: 2));
      decision.complete(true);
    });

    test('closing a worker releases a command awaiting input and its pending output', () async {
      final ssh = await login();
      final exec = await ssh.execute('cat');
      final output = Future.wait([exec.stdout.drain<void>(), exec.stderr.drain<void>(), exec.done]);
      ssh.close();
      await ssh.done.timeout(const Duration(seconds: 3));
      await output;
      expect(ssh.isClosed, isTrue);
      await expectLater(ssh.ping(), throwsA(isA<SshExecClosed>()));
      await exec.close();
    });

    test('commands, concurrent stdout and stderr, input EOF and exit status', () async {
      final ssh = await login();
      expect(ssh.windowsHost, isFalse);
      await ssh.ping();
      expect((await ssh.run('printf ordinary')).stdout, 'ordinary');
      expect(
        (await ssh.runBootstrap('printf startup', timeout: const Duration(seconds: 5), login: false)).stdout.trim(),
        'startup',
      );
      final exec = await ssh.execute('cat; printf signal >&2; exit 7');
      final output = utf8.decoder.bind(exec.stdout).join();
      final errors = utf8.decoder.bind(exec.stderr).join();
      final message = Uint8List.fromList(utf8.encode('abc文字'));
      await exec.write(Uint8List.sublistView(message, 3));
      await exec.endStdin();
      await expectLater(exec.write(message), throwsA(isA<SshExecClosed>()));
      await exec.done;
      expect(await output, '文字');
      expect(await errors, 'signal');
      expect(exec.exitCode, 7);
      expect(exec.exitSignal, isNull);
      await exec.close();
      await ssh.ping();
    });

    test('simultaneous tunnels keep byte order, pause, half-close and refusal separate', () async {
      final ssh = await login();
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      server.listen((socket) async {
        await socket.addStream(socket);
        await socket.close();
      });
      final data = Uint8List.fromList(List.generate(192 * 1024, (i) => i % 251));
      try {
        await Future.wait(
          List.generate(5, (i) async {
            final tunnel = await ssh.openTunnel('127.0.0.1', port);
            try {
              final result = BytesBuilder();
              final listener = tunnel.stream.listen(result.add);
              final finished = listener.asFuture<void>();
              listener.pause();
              await tunnel.write(Uint8List.sublistView(data, i));
              await tunnel.end();
              listener.resume();
              await finished;
              expect(result.takeBytes(), orderedEquals(Uint8List.sublistView(data, i)));
            } finally {
              tunnel.destroy();
            }
          }),
        );
      } finally {
        await server.close();
      }
      await expectLater(ssh.openTunnel('127.0.0.1', port), throwsA(isA<TunnelRefused>()));
      await ssh.ping();
    });
  }, skip: enabled ? false : 'requires temporary loopback sshd and DSH_APP_LIVE_SSH=1');
}

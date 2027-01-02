import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/remote/direct/direct_host.dart';
import 'package:dsh_app/remote/direct/direct_link.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/direct_hosts_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_epoch.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Use the real Dart HTTP and WebSocket clients, scoped to this test's local server.
class _Loopback extends HttpOverrides {}

class _DSH {
  _DSH(this.server) {
    server.listen(_serve);
  }

  final HttpServer server;
  final _sockets = <WebSocket>[];
  final token = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  final session = DateTime.now().microsecondsSinceEpoch.toRadixString(16);
  bool allowed = true;
  int logins = 0;

  Uri get url => Uri.parse('http://127.0.0.1:${server.port}/mount');

  Future<void> close() async {
    for (final socket in _sockets) {
      await socket.close();
    }
    await server.close(force: true);
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    final path = request.uri.path;
    if (path == '/mount/' && request.uri.queryParameters.containsKey('token')) {
      logins++;
      if (request.uri.queryParameters['token'] == token) {
        response.statusCode = 303;
        response.headers
          ..set('location', './')
          ..add('set-cookie', 'dsh-auth-test=$session; Max-Age=3600; Path=/; HttpOnly; SameSite=Strict');
      } else {
        response.statusCode = 401;
        response.write(request.uri);
      }
    } else if (!allowed || request.headers.value('cookie') != 'dsh-auth-test=$session') {
      response.statusCode = 401;
    } else if (path == '/mount/api/remote.mux') {
      final socket = await WebSocketTransformer.upgrade(request);
      _sockets.add(socket);
      socket.listen((data) {
        final frame = jsonDecode(data as String) as Map;
        if (frame['endpoint'] == r'$events') {
          socket.add(
            jsonEncode({
              'type': 'item',
              'streamId': frame['streamId'],
              'value': {
                'type': 'ready',
                'clientId': 'client-${_sockets.length}',
                'host': {'home': '/home/test'},
              },
            }),
          );
        }
      });
      return;
    } else if (path == '/mount/api/web/listProviders') {
      final body = jsonDecode(await utf8.decodeStream(request)) as Map;
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode({
          'type': 'server-response',
          'rpcId': body['rpcId'],
          'result': {
            'ok': true,
            'value': {
              'search': [
                {'id': 'demo', 'title': 'Example search'},
              ],
              'fetch': [
                {'id': 'http'},
              ],
            },
          },
        }),
      );
    } else {
      response.statusCode = 404;
    }
    await response.close();
  }
}

void main() {
  test('accepts HTTPS mounts and forwarded loopback, rejects login data in the stored URL', () {
    expect(DirectHost.parseUrl(' https://example.org:8443/dsh/// ')?.toString(), 'https://example.org:8443/dsh');
    expect(DirectHost.parseUrl('https://[2001:db8::1]')?.host, '2001:db8::1');
    for (final host in ['127.0.0.1', 'localhost', '[::1]']) {
      expect(DirectHost.parseUrl('http://$host:3080'), isNotNull);
    }
    for (final url in [
      'no scheme',
      'http://example.org',
      'https:///path',
      'https://user@example.org',
      'https://example.org:9999999999999999999999999',
      'https://example.org:65536',
      'https://example.org:0',
      'https://example.org/?token=unwanted',
      'https://example.org/#data',
      'file:///tmp',
    ]) {
      expect(DirectHost.parseUrl(url), isNull);
    }
  });

  late _DSH server;
  late MemorySecretStore vault;
  late ProviderContainer container;
  late DirectHosts hosts;

  ProviderContainer make() {
    final scope = ProviderContainer(
      overrides: [
        secretStoreProvider.overrideWithValue(vault),
        networkKicksProvider.overrideWithValue(const Stream.empty()),
      ],
    );
    addTearDown(scope.dispose);
    return scope;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    server = _DSH(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    addTearDown(server.close);
    vault = MemorySecretStore();
    container = make();
    hosts = container.read(directHostsProvider.notifier);
    await container.read(directHostsProvider.future);
  });

  test('one login restores a mounted host, reconnects the same client and clears its saved session on removal', () {
    return HttpOverrides.runWithHttpOverrides(() async {
      final host = await hosts.saveSession(
        name: 'Lab',
        url: server.url,
        session: await directLogin(server.url, server.token),
      );
      final prefs = await SharedPreferences.getInstance();
      final configs = prefs.getStringList(DirectHosts.prefsKey)!;
      expect(configs.single, jsonEncode(host));
      expect(vault.values.values.single.contains(server.token), isFalse);
      expect(configs.single.contains(server.session), isFalse);
      final ref = HostRef.direct(host.id);
      expect(HostRef.decode(ref.encode()), ref);
      container.read(activeHostProvider.notifier).select(ref);
      await Future<void>.delayed(Duration.zero);

      final restart = make();
      await restart.read(directHostsProvider.future);
      await restart.read(activeHostProvider.notifier).ready;
      expect(restart.read(activeHostProvider), ref);
      final hold = restart.listen(remoteConnectionProvider(ref), (_, _) {});
      addTearDown(hold.close);
      final conn = (await restart.read(remoteConnectionProvider(ref).future))!;
      final client = conn.client;
      expect(conn.kind, HostKind.direct);
      expect(conn.isLocal, isFalse);
      expect(conn.hostId, host.id);
      expect(client.mux.generation!.home, '/home/test');
      expect((await client.listWebProviders()).search['demo'], 'Example search');
      final link = restart.read(hostLinkProvider(ref))!;
      final next = link.statuses.firstWhere((s) => s.isConnected);
      client.mux.reconnect();
      await next;
      expect(link.currentClient, same(client));
      expect(client.mux.generation!.number, 2);
      expect((await client.listWebProviders()).fetch['http'], 'http');
      expect(server.logins, 1);

      server.allowed = false;
      final failed = link.statuses.firstWhere((s) => s.phase == HostLinkPhase.failed);
      client.mux.reconnect();
      expect((await failed).error?.kind, HostLinkErrorKind.loginFailed);
      expect(link.currentClient, isNull);
      final stored = restart.read(directHostsProvider).requireValue.single;
      await restart.read(directHostsProvider.notifier).remove(stored);
      expect(restart.read(activeHostProvider), HostRef.local);
      expect(prefs.getStringList(DirectHosts.prefsKey), isEmpty);
      expect(vault.values, isEmpty);
    }, _Loopback());
  });

  test('a rejected login does not leak the submitted token or persist a failed host', () {
    return HttpOverrides.runWithHttpOverrides(() async {
      await expectLater(
        directLogin(server.url, 'rejected-${server.token}'),
        throwsA(
          isA<HostLinkError>()
              .having((e) => e.retryable, 'retryable', false)
              .having((e) => e.toString().contains(server.token), 'contains credential', false),
        ),
      );
      expect(container.read(directHostsProvider).requireValue, isEmpty);
      expect(vault.values, isEmpty);
    }, _Loopback());
  });

  test('a saved session cannot be used on another mount or after expiry', () {
    return HttpOverrides.runWithHttpOverrides(() async {
      final host = await hosts.saveSession(
        name: '',
        url: server.url,
        session: await directLogin(server.url, server.token),
      );
      expect(host.name, server.url.authority);
      final moved = DirectHost(
        id: host.id,
        name: host.name,
        url: server.url.replace(path: '/other'),
      );
      await expectLater(hosts.connect(moved), throwsA(isA<HostLinkError>()));
      final key = vault.values.keys.single;
      final cookie = jsonDecode(vault.values[key]!) as Map;
      vault.values[key] = jsonEncode({...cookie, 'expiresAt': 1});
      await expectLater(hosts.connect(host), throwsA(isA<HostLinkError>()));
      expect(server.logins, 1);
    }, _Loopback());
  });

  test('two simultaneous removals leave both hosts deleted after restart', () async {
    final first = DirectHost.create('first', server.url);
    final second = DirectHost.create('second', server.url.replace(path: '/other'));
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(DirectHosts.prefsKey, [jsonEncode(first), jsonEncode(second)]);
    final scope = make();
    final entries = await scope.read(directHostsProvider.future);
    final editor = scope.read(directHostsProvider.notifier);
    await Future.wait(entries.map(editor.remove));
    expect(scope.read(directHostsProvider).requireValue, isEmpty);
    expect(await make().read(directHostsProvider.future), isEmpty);
  });

  test('signing in again keeps the host id but expires list caches from its old session', () {
    return HttpOverrides.runWithHttpOverrides(() async {
      final session = await directLogin(server.url, server.token);
      final old = await hosts.saveSession(name: 'Lab', url: server.url, session: session);
      final epoch = container.read(readListCredentialEpochProvider);
      final updated = await hosts.saveSession(name: 'Work', url: server.url, session: session, existing: old);
      expect(updated.id, old.id);
      expect(container.read(readListCredentialEpochProvider), greaterThan(epoch));
      expect(container.read(directHostsProvider).requireValue, [updated]);
      expect(vault.values, hasLength(1));
    }, _Loopback());
  });

  test('a stale login cannot recreate a removed host or block the next save', () {
    return HttpOverrides.runWithHttpOverrides(() async {
      final session = await directLogin(server.url, server.token);
      final entry = await hosts.saveSession(name: 'first', url: server.url, session: session);
      final removal = hosts.remove(entry);
      await expectLater(
        hosts.saveSession(name: 'late', url: server.url, session: session, existing: entry),
        throwsStateError,
      );
      await removal;
      expect(vault.values, isEmpty);
      final other = await hosts.saveSession(name: 'other', url: server.url, session: session);
      expect(container.read(directHostsProvider).requireValue, [other]);
      expect(vault.values, hasLength(1));
    }, _Loopback());
  });

  test('a late mux handshake cannot publish a client after the host was closed', () async {
    final incoming = Completer<DshClient>();
    final started = Completer<void>();
    final link = DirectHostLink(() {
      started.complete();
      return incoming.future;
    }, kicks: const Stream.empty());
    final pending = link.open();
    await started.future;
    await link.close();
    final client = DshClient(DshConnection(server.url));
    incoming.complete(client);
    await expectLater(pending, throwsA(isA<HostLinkError>()));
    expect(client.mux.state, DshConnectionState.closed);
    expect(link.status.phase, HostLinkPhase.idle);
  });
}

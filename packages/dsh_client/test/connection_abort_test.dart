import 'dart:async';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

class _Headers implements HttpHeaders {
  final values = <String, Object>{};
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) => set(name, value);

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name] = value;
  }

  @override
  List<String>? operator [](String name) => null;

  @override
  ContentType? get contentType => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request implements HttpClientRequest {
  @override
  final _Headers headers = _Headers();
  bool aborted = false;
  int added = 0, closed = 0;
  @override
  bool followRedirects = true;
  @override
  int contentLength = 0;
  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    aborted = true;
  }

  @override
  void add(List<int> data) {
    added += data.length;
  }

  @override
  Future<HttpClientResponse> get done => Future.error(const HttpException('test request has no server'));

  @override
  Future<HttpClientResponse> close() {
    closed++;
    return Future.error(const HttpException('test request has no server'));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DelayedClient implements HttpClient {
  final opened = Completer<void>();
  final gate = Completer<HttpClientRequest>();
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    opened.complete();
    return gate.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AcceptedRequest extends _Request {
  final response = Completer<HttpClientResponse>();

  @override
  Future<HttpClientResponse> get done => response.future;

  @override
  Future<HttpClientResponse> close() => response.future;
}

class _Response extends StreamView<List<int>> implements HttpClientResponse {
  _Response(this.statusCode, super.stream);

  @override
  final int statusCode;
  @override
  final headers = _Headers();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// The request, its response headers and its body each become ready separately.
class _Exchange {
  final request = _AcceptedRequest();
  final body = StreamController<List<int>>();
  final abort = DshHttpAbort();
  final delivered = <List<int>>[];
  Object? result;

  _Exchange() {
    final transport = _DelayedClient()..gate.complete(request);
    final connection = DshConnection(Uri.parse('http://localhost'), httpClient: transport);
    connection
        .postBytes('/preview', [1], abort: abort, timeout: const Duration(seconds: 1))
        .then<void>(
          (response) {
            result = response;
          },
          onError: (Object error) {
            result = error;
          },
        );
  }

  void headers(int status) {
    request.response.complete(
      _Response(
        status,
        body.stream.map((chunk) {
          delivered.add(chunk);
          return chunk;
        }),
      ),
    );
  }
}

void main() {
  test('replacing an owned pool preserves its original HTTP overrides and connection policy', () {
    final pools = <HttpClient>[];
    final connection = HttpOverrides.runZoned(
      () => DshConnection(Uri.parse('http://127.0.0.1'), connectTimeout: const Duration(seconds: 4)),
      createHttpClient: (_) {
        final client = Zone.root.run(() => HttpClient());
        pools.add(client);
        return client;
      },
    );
    addTearDown(connection.close);
    connection.resetHttpPool();
    connection.resetHttpPool();
    expect(pools.length, 3);
    for (final pool in pools) {
      expect(pool.connectionTimeout, const Duration(seconds: 4));
      expect(pool.idleTimeout, const Duration(seconds: 15));
      expect(pool.autoUncompress, isTrue);
    }
    connection.close();
    connection.resetHttpPool();
    expect(pools.length, 3);
  });

  test('a tunnel switch leaves an injected HTTP client under its owner’s control', () async {
    final request = _AcceptedRequest()..response.complete(_Response(200, const Stream.empty()));
    final http = _DelayedClient()..gate.complete(request);
    final connection = DshConnection(Uri.parse('http://127.0.0.1'), httpClient: http);
    connection.resetHttpPool();
    expect((await connection.postJson('/example', {})).statusCode, 200);
    expect(http.opened.isCompleted, isTrue);
    connection.close();
  });

  test('a retired connection cannot send new requests or open a fresh bounded client', () async {
    final request = _AcceptedRequest()..response.complete(_Response(200, const Stream.empty()));
    final transport = _DelayedClient()..gate.complete(request);
    final connection = DshConnection(Uri.parse('http://localhost'), httpClient: transport)..close();
    final closed = throwsA(isA<DshClosedException>());
    await expectLater(connection.get('/old'), closed);
    await expectLater(connection.postJson('/old', {}), closed);
    await expectLater(connection.connectWebSocket('/api/remote.mux'), closed);
    expect(transport.opened.isCompleted, isFalse);
    await HttpOverrides.runZoned(
      () => expectLater(connection.getBounded('/old', maxBytes: 64), closed),
      createHttpClient: (_) => fail('a bounded read opened a client after close'),
    );
    final replacement = DshConnection(connection.baseUri, httpClient: transport);
    addTearDown(replacement.close);
    expect((await replacement.get('/new')).statusCode, 200);
  });

  test('a pool change lets an accepted write finish without replaying it', () async {
    final host = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => host.close(force: true));
    final accepted = Completer<void>();
    final release = Completer<void>();
    final paths = <String>[];
    host.listen((request) async {
      await request.drain<void>();
      paths.add(request.uri.path);
      if (request.uri.path == '/first') {
        accepted.complete();
        await release.future;
      }
      request.response.write(request.uri.path);
      await request.response.close();
    });
    final connection = DshConnection(Uri.parse('http://127.0.0.1:${host.port}'));
    addTearDown(connection.close);
    final first = connection.postJson('/first', {});
    await accepted.future;
    connection.resetHttpPool();
    expect((await connection.postJson('/second', {})).text, '/second');
    release.complete();
    expect((await first).text, '/first');
    expect(paths, ['/first', '/second']);
  });

  test('a rejected login identifies the token exchange without exposing its value', () async {
    final request = _AcceptedRequest()..response.complete(_Response(401, const Stream.empty()));
    final transport = _DelayedClient()..gate.complete(request);
    final connection = DshConnection(Uri.parse('http://localhost'), httpClient: transport);
    await expectLater(
      connection.login('example'),
      throwsA(
        isA<DshHttpException>()
            .having((error) => error.statusCode, 'statusCode', 401)
            .having((error) => error.stage, 'stage', DshHttpStage.tokenExchange)
            .having((error) => error.toString(), 'message', isNot(contains('example'))),
      ),
    );
  });

  test('forwarded mux sends the remote Host and cookie, preserving the upgrade failure stage', () async {
    final request = _AcceptedRequest();
    final transport = _DelayedClient()..gate.complete(request);
    const authority = '127.0.0.1:41203';
    final connection = DshConnection(
      Uri.parse('http://127.0.0.1:19523'),
      hostHeader: authority,
      cookie: const DshCookie(name: 'dsh-auth-test', value: 'example', authority: authority),
      httpClient: transport,
    );
    final upgrade = connection.connectWebSocket('/api/remote.mux');
    final rejected = expectLater(
      upgrade,
      throwsA(
        isA<DshHttpException>()
            .having((error) => error.statusCode, 'statusCode', 401)
            .having((error) => error.stage, 'stage', DshHttpStage.webSocketUpgrade),
      ),
    );
    await transport.opened.future;
    await Future<void>.delayed(Duration.zero);
    request.response.completeError(const WebSocketException('upgrade rejected', 401));
    await rejected;
    expect(request.headers.values['Host'], authority);
    expect(request.headers.values['Cookie'], 'dsh-auth-test=example');
  });

  for (final timeout in [false, true]) {
    test('${timeout ? 'timeout' : 'explicit abort'} before openUrl returns cannot send late headers or body', () async {
      final transport = _DelayedClient();
      final connection = DshConnection(
        Uri.parse('http://127.0.0.1:3080'),
        httpClient: transport,
        cookie: const DshCookie(name: 'dsh-auth-test', value: 'test-cookie', authority: '127.0.0.1:3080'),
      );
      final abort = DshHttpAbort();
      final pending = connection.postBytes(
        '/dsh-go/v1/phone/claim',
        [1, 2, 3],
        abort: abort,
        timeout: Duration(milliseconds: timeout ? 25 : 1000),
      );
      final expected = expectLater(
        pending,
        throwsA(
          timeout
              ? isA<DshTransportException>().having((e) => e.timeoutStage, 'stage', DshHttpTimeoutStage.opening)
              : isA<DshClosedException>(),
        ),
      );
      await transport.opened.future;
      if (!timeout) abort.abort();
      await expected.timeout(const Duration(seconds: 2));
      final request = _Request();
      transport.gate.complete(request);
      await Future<void>.delayed(Duration.zero);
      print({
        'lateRequestAborted': request.aborted,
        'headerCount': request.headers.values.length,
        'bodyBytes': request.added,
        'closeCalls': request.closed,
      });
      expect(request.aborted, isTrue);
      expect(request.headers.values, isEmpty);
      expect(request.added, 0);
      expect(request.closed, 0);
      abort.abort();
      connection.close();
    });
  }
  for (final status in [200, 429]) {
    for (final prefix in [
      <int>[],
      [1, 2],
    ]) {
      test('abort after HTTP $status headers and ${prefix.length} bytes never returns a partial response', () {
        fakeAsync((clock) {
          final exchange = _Exchange()..headers(status);
          clock.flushMicrotasks();
          expect(exchange.body.hasListener, isTrue);
          if (prefix.isNotEmpty) exchange.body.add(prefix);
          clock.flushMicrotasks();
          expect(exchange.delivered.expand((chunk) => chunk), prefix);
          expect(exchange.result, isNull);

          exchange.abort.abort();
          clock.flushMicrotasks();
          expect(exchange.result, isA<DshClosedException>());
          expect(exchange.body.hasListener, isFalse);
        });
      });
    }
    test('a complete HTTP $status response keeps its status and all bytes', () {
      fakeAsync((clock) {
        final exchange = _Exchange()..headers(status);
        exchange.body
          ..add([1, 2])
          ..add([3, 4])
          ..close();
        clock.flushMicrotasks();
        exchange.abort.abort();
        clock.flushMicrotasks();
        final result = exchange.result! as DshHttpResponse;
        expect(result.statusCode, status);
        expect(result.body, [1, 2, 3, 4]);
      });
    });
  }
  test('a reply that stalls after its first bytes reports a body timeout and releases the stream', () {
    fakeAsync((clock) {
      final exchange = _Exchange()..headers(200);
      exchange.body.add([1, 2]);
      clock.flushMicrotasks();
      expect(exchange.delivered.single, [1, 2]);
      clock.elapse(const Duration(seconds: 1));
      expect(
        exchange.result,
        isA<DshTransportException>().having((e) => e.timeoutStage, 'stage', DshHttpTimeoutStage.body),
      );
      expect(exchange.body.hasListener, isFalse);
    });
  });

  for (final timeout in [false, true]) {
    test(
      'headers released after ${timeout ? 'deadline' : 'abort'} retire their response without consuming its body',
      () {
        fakeAsync((clock) {
          final exchange = _Exchange();
          var retired = false;
          exchange.body.onCancel = () {
            retired = true;
          };
          clock.flushMicrotasks();
          if (timeout) {
            clock.elapse(const Duration(seconds: 1));
          } else {
            exchange.abort.abort();
          }
          clock.flushMicrotasks();
          expect(
            exchange.result,
            timeout
                ? isA<DshTransportException>().having((e) => e.timeoutStage, 'stage', DshHttpTimeoutStage.headers)
                : isA<DshClosedException>(),
          );

          exchange.body.add([7, 8]);
          exchange.headers(200);
          clock.flushMicrotasks();
          expect(retired, isTrue);
          expect(exchange.delivered, isEmpty);
        });
      },
    );
  }
}

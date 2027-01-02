// 导出会话日志 (`/export`): the exporter fetches the Host's ZIP into the cache
// and hands it to the share sheet or Downloads; the page offers both, or says
// why this connection can't. Regenerate the goldens with
// `flutter test --update-goldens test/features/session_export_test.dart`.

import 'dart:async';
import 'dart:io';

import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/session_export.dart';
import 'package:dsh_app/ui/features/session_export_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:share_plus/share_plus.dart';

import '../chat/support/harness.dart';
import '../plugins/support/fake_plugin_host.dart';

final _zip = [0x50, 0x4b, 0x05, 0x06, ...List.filled(18, 0)];

class _Channel extends FilesChannel {
  final saved = <(String, String, String)>[];

  @override
  Future<String> saveToDownloads(String hostPath, {required String name, required String mime}) async {
    saved.add((hostPath, name, mime));
    return 'Download/DSH-Go/$name';
  }
}

class _NoHttp extends DshCarrier {
  @override
  String get kind => 'relay';

  @override
  DshTracer? get tracer => null;

  @override
  bool allowsEndpoint(String endpoint) => true;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) =>
      throw UnsupportedError(endpoint);

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => throw UnsupportedError('no streams');

  @override
  Future<void> close() async {}
}

class _DelayedZip extends DshConnection {
  _DelayedZip() : super(Uri.parse('http://127.0.0.1:9'));

  final response = Completer<DshHttpResponse>();
  int downloads = 0;

  @override
  Future<DshHttpResponse> get(
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
    bool followRedirects = true,
    int? maxResponseBytes,
  }) {
    expect(path, '/api/session.export');
    downloads++;
    return response.future;
  }
}

class _Recording extends SessionLogExporter {
  _Recording(HostConnection connection, {this.savedAt, this.failure})
    : super(connection: connection, channel: _Channel());

  final String? savedAt;
  final Object? failure;
  final calls = <String>[];

  @override
  Future<void> share(String sessionId, {bool Function()? canPresent}) async => calls.add('share $sessionId');

  @override
  Future<String> saveAs(String sessionId, {bool Function()? canPresent}) async {
    calls.add('choose $sessionId');
    if (failure case final error?) throw error;
    return savedAt ?? 'content://downloads/export.zip';
  }

  @override
  Future<String> saveToDownloads(String sessionId) async {
    calls.add('save $sessionId');
    if (failure case final error?) throw error;
    return savedAt ?? 'Download/DSH-Go/${sessionLogZipName(sessionId)}';
  }
}

/// The test binding answers every HttpClient request with 400; these tests
/// talk to a real local server.
class _RealHttp extends HttpOverrides {}

Future<T> _withRealHttp<T>(Future<T> Function() body) => HttpOverrides.runWithHttpOverrides(body, _RealHttp());

final _relay = fakeHost(DshClient.withCarrier(_NoHttp()), kind: HostKind.relay, label: '家里的 Mac · 远程');

Future<void> _pump(
  WidgetTester tester, {
  required List<Override> overrides,
  String? webOrigin,
  Brightness brightness = Brightness.light,
}) async {
  usePhoneView(tester);
  await tester.pumpWidget(
    testApp(
      webOrigin == null
          ? const SessionExportPage(sessionId: 's1')
          : Builder(
              builder: (context) => SessionExportPage.web(context, sessionId: 's1', origin: webOrigin),
            ),
      brightness: brightness,
      overrides: overrides,
    ),
  );
  await pumpFrames(tester, 6);
}

void main() {
  group('exporter', () {
    late HttpServer server;
    late Directory cache;
    HostConnection host() => fakeHost(DshClient(DshConnection(Uri.parse('http://127.0.0.1:${server.port}'))));

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.headers.contentType = ContentType('application', 'zip');
        request.response.add(_zip);
        await request.response.close();
      });
      cache = await Directory.systemTemp.createTemp('export_test');
    });

    tearDown(() async {
      await server.close(force: true);
      await cache.delete(recursive: true);
    });

    test(
      'share: the ZIP keeps its bytes and official name',
      () => _withRealHttp(() async {
        final shared = <ShareParams>[];
        final exporter = SessionLogExporter(
          connection: host(),
          channel: _Channel(),
          share: (params) async => shared.add(params),
          cacheRoot: () async => cache,
        );
        expect(exporter.supported, isTrue);
        await exporter.share('s/1');
        final params = shared.single;
        expect(await params.files!.single.readAsBytes(), _zip);
        expect(params.files!.single.mimeType, 'application/zip');
        expect(params.fileNameOverrides, ['dsh-session-s_1.zip']);
      }),
    );

    test(
      'save: copies it into Downloads as a ZIP',
      () => _withRealHttp(() async {
        final channel = _Channel();
        final exporter = SessionLogExporter(connection: host(), channel: channel, cacheRoot: () async => cache);
        expect(await exporter.saveToDownloads('s1'), 'Download/DSH-Go/dsh-session-s1.zip');
        expect(channel.saved.single.$2, 'dsh-session-s1.zip');
        expect(channel.saved.single.$3, 'application/zip');
      }),
    );

    test(
      'the system picker gets an owned file until it replies and cancellation leaves no ZIP behind',
      () => _withRealHttp(() async {
        const channel = FilesChannel();
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final exporter = SessionLogExporter(connection: host(), channel: channel, cacheRoot: () async => cache);
        addTearDown(() => messenger.setMockMethodCallHandler(channel.channel, null));
        final captures = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel.channel, (call) async {
          captures.add(call);
          final path = File(call.arguments['path'] as String);
          expect(await path.readAsBytes(), _zip);
          if (captures.length == 1) throw PlatformException(code: 'cancelled');
          return 'content://downloads/export.zip';
        });
        await expectLater(exporter.saveAs('s/1'), throwsA(predicate<Object>(saveWindowDismissed)));
        expect(await exporter.saveAs('s/1'), 'content://downloads/export.zip');
        await exporter.saveToDownloads('s/1');
        for (final (index, call) in captures.indexed) {
          final path = call.arguments['path'] as String;
          expect(call.method, 'saveToDownloads');
          expect(call.arguments, {
            'path': path,
            'name': 'dsh-session-s_1.zip',
            'mime': 'application/zip',
            if (index < 2) 'chooseLocation': true,
          });
          expect(await File(path).parent.exists(), isFalse);
        }
        expect(captures, hasLength(3));
      }),
    );

    test(
      'retiring while staging the ZIP never opens the picker and cleans the source',
      () => _withRealHttp(() async {
        var active = true;
        final exporter = SessionLogExporter(
          connection: host(),
          channel: const FilesChannel(),
          cacheRoot: () async {
            active = false;
            return cache;
          },
        );
        await expectLater(
          exporter.saveAs('s1', canPresent: () => active),
          throwsA(predicate<Object>(saveWindowDismissed)),
        );
        expect(await Directory('${cache.path}/exports').list().toList(), isEmpty);
      }),
    );

    test('errors read as sentences', () {
      expect(sessionExportErrorText(const DshRemoteException('session-export/unsupported', 'x')), contains('中转'));
      expect(sessionExportErrorText(const DshRemoteException('session-export/http-500', 'x')), '没能导出');
      expect(sessionExportErrorText(const DshTransportException('down')), '没能连上引擎');
    });
  });

  group('page', () {
    testWidgets('web export waits for a choice and retires on same-port client replacement', (tester) async {
      const origin = 'http://127.0.0.1:9';
      final first = _Recording(fakeHost(DshClient(DshConnection(Uri.parse(origin)))));
      final second = _Recording(fakeHost(DshClient(DshConnection(Uri.parse(origin)))));
      var active = first;
      final source = Provider<SessionLogExporter>((ref) => active);
      await _pump(
        tester,
        webOrigin: origin,
        overrides: [
          activeConnectionProvider.overrideWith((ref) => AsyncData(ref.watch(source).connection)),
          sessionLogExporterProvider.overrideWith((ref) => ref.watch(source)),
        ],
      );
      expect(first.calls, isEmpty);
      expect(find.text('存到「下载」'), findsNothing);
      await tester.tap(find.text('保存到文件'));
      await pumpFrames(tester);
      expect(first.calls, ['choose s1']);
      expect(find.text('已保存'), findsOneWidget);
      active = second;
      ProviderScope.containerOf(tester.element(find.byType(SessionExportPage)), listen: false).invalidate(source);
      await pumpFrames(tester);
      expect(find.text('主机已切换，未执行'), findsOneWidget);
      expect(find.text('保存到文件'), findsNothing);
      expect(find.text('分享'), findsNothing);
      expect(second.calls, isEmpty);
    });

    testWidgets('dismissing a web save picker is quiet and allows another choice', (tester) async {
      const origin = 'http://127.0.0.1:9';
      final exporter = _Recording(fakeConnection, failure: PlatformException(code: 'cancelled'));
      await _pump(
        tester,
        webOrigin: origin,
        overrides: [
          activeConnectionProvider.overrideWithValue(AsyncData(fakeConnection)),
          sessionLogExporterProvider.overrideWithValue(exporter),
        ],
      );
      await tester.tap(find.text('保存到文件'));
      await pumpFrames(tester);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text('已保存'), findsNothing);
      await tester.tap(find.text('分享'));
      await pumpFrames(tester);
      expect(exporter.calls, ['choose s1', 'share s1']);
    });

    for (final (origin, action, switchHost) in const [
      ('web', '保存到文件', false),
      ('web', '分享', false),
      ('android', '保存到文件', false),
      ('android', '分享', false),
      ('android', '保存到文件', true),
    ]) {
      final change = switchHost ? 'switching hosts' : 'leaving the page';
      testWidgets('a slow $origin ZIP cannot start $action after $change', (tester) async {
        final zip = _DelayedZip();
        var connection = fakeHost(DshClient(zip));
        final source = Provider<HostConnection>((ref) => connection);
        final handoffs = <String>[];
        SessionLogExporter exporter(HostConnection host) => SessionLogExporter(
          connection: host,
          channel: const FilesChannel(),
          share: (_) async => handoffs.add('share'),
          cacheRoot: () async {
            handoffs.add('stage for picker');
            throw StateError('unexpected file handoff');
          },
        );
        await _pump(
          tester,
          webOrigin: origin == 'web' ? zip.baseUri.origin : null,
          overrides: [
            operatingSystemProvider.overrideWithValue('android'),
            activeConnectionProvider.overrideWith((ref) => AsyncData(ref.watch(source))),
            sessionLogExporterProvider.overrideWith((ref) => exporter(ref.watch(source))),
          ],
        );
        await tester.tap(find.text(action));
        await tester.pump();
        expect(zip.downloads, 1);
        if (switchHost) {
          connection = fakeHost(DshClient(DshConnection(zip.baseUri)));
          ProviderScope.containerOf(tester.element(find.byType(SessionExportPage)), listen: false).invalidate(source);
          await pumpFrames(tester);
        } else {
          await tester.pumpWidget(const SizedBox());
        }
        zip.response.complete(DshHttpResponse(200, 'application/zip', Uint8List.fromList(_zip)));
        await tester.pump();
        expect(handoffs, isEmpty);
        expect(tester.takeException(), isNull);
      });
    }

    for (final sourceName in ['web', 'android']) {
      testWidgets('a pending $sourceName ZIP cannot report a late error after switching hosts', (tester) async {
        final zip = _DelayedZip();
        var active = fakeHost(DshClient(zip));
        final source = Provider<HostConnection>((ref) => active);
        await _pump(
          tester,
          webOrigin: sourceName == 'web' ? zip.baseUri.origin : null,
          overrides: [
            operatingSystemProvider.overrideWithValue('android'),
            activeConnectionProvider.overrideWith((ref) => AsyncData(ref.watch(source))),
          ],
        );
        await tester.tap(find.text('保存到文件'));
        await tester.pump();
        expect(zip.downloads, 1);
        active = fakeHost(DshClient(DshConnection(zip.baseUri)));
        ProviderScope.containerOf(tester.element(find.byType(SessionExportPage)), listen: false).invalidate(source);
        await pumpFrames(tester);
        zip.response.complete(DshHttpResponse(500, 'text/plain', Uint8List(0)));
        await pumpFrames(tester);
        if (sourceName == 'web') expect(find.text('主机已切换，未执行'), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('a web request cannot use another active host for the same session id', (tester) async {
      final exporter = _Recording(fakeConnection);
      await _pump(
        tester,
        webOrigin: 'http://127.0.0.1:3080',
        overrides: [
          activeConnectionProvider.overrideWithValue(AsyncData(fakeConnection)),
          sessionLogExporterProvider.overrideWithValue(exporter),
        ],
      );
      expect(find.text('主机已切换，未执行'), findsOneWidget);
      expect(find.text('保存到文件'), findsNothing);
      expect(find.text('分享'), findsNothing);
      expect(exporter.calls, isEmpty);
    });

    testWidgets('share and save go to the exporter, one at a time', (tester) async {
      final exporter = _Recording(fakeConnection);
      await _pump(
        tester,
        overrides: [
          activeConnectionProvider.overrideWithValue(AsyncData(fakeConnection)),
          sessionLogExporterProvider.overrideWithValue(exporter),
        ],
      );
      await tester.tap(find.text('分享'));
      await pumpFrames(tester);
      await tester.tap(find.text('存到「下载」'));
      await pumpFrames(tester);
      expect(exporter.calls, ['share s1', 'save s1']);
      expect(find.text('已存到 Download/DSH-Go/dsh-session-s1.zip'), findsOneWidget);
      expect(find.text('存进 下载/DSH-Go'), findsOneWidget);
    });

    testWidgets('#2514 Android can choose a ZIP destination and keep one-tap Downloads', (tester) async {
      final exporter = _Recording(fakeConnection);
      await _pump(
        tester,
        overrides: [
          operatingSystemProvider.overrideWithValue('android'),
          activeConnectionProvider.overrideWithValue(AsyncData(fakeConnection)),
          sessionLogExporterProvider.overrideWithValue(exporter),
        ],
      );
      expect(find.text('存到「下载」'), findsOneWidget);
      expect(find.text('选择保存位置'), findsOneWidget);
      await tester.tap(find.text('保存到文件'));
      await pumpFrames(tester);
      expect(exporter.calls, ['choose s1']);
      expect(find.text('已保存'), findsOneWidget);
      expect(find.textContaining('content://'), findsNothing);
      await tester.tap(find.text('存到「下载」'));
      await pumpFrames(tester);
      expect(exporter.calls, ['choose s1', 'save s1']);
    });

    List<Override> onHarmony(_Recording exporter) => [
      operatingSystemProvider.overrideWithValue('ohos'),
      activeConnectionProvider.overrideWithValue(AsyncData(fakeConnection)),
      sessionLogExporterProvider.overrideWithValue(exporter),
    ];

    testWidgets('HarmonyOS: asks where, and says 已保存 instead of the URI', (tester) async {
      final exporter = _Recording(fakeConnection, savedAt: 'file://docs/storage/Users/currentUser/Download/s1.zip');
      await _pump(tester, overrides: onHarmony(exporter));
      expect(find.text('选择保存位置'), findsOneWidget);
      expect(find.text('存到「下载」'), findsNothing);
      expect(find.text('存进 下载/DSH-Go'), findsNothing);
      await tester.tap(find.text('保存到文件'));
      await pumpFrames(tester);
      expect(exporter.calls, ['save s1']);
      expect(find.text('已保存'), findsOneWidget);
      expect(find.textContaining('file://'), findsNothing);
    });

    testWidgets('HarmonyOS: backing out of the window says nothing; a real failure still does', (tester) async {
      await _pump(
        tester,
        overrides: onHarmony(_Recording(fakeConnection, failure: PlatformException(code: 'cancelled'))),
      );
      await tester.tap(find.text('保存到文件'));
      await pumpFrames(tester);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text('已保存'), findsNothing);

      await _pump(
        tester,
        overrides: onHarmony(_Recording(fakeConnection, failure: PlatformException(code: 'failed'))),
      );
      await tester.tap(find.text('保存到文件'));
      await pumpFrames(tester);
      expect(find.text('没能导出'), findsOneWidget);
    });

    testWidgets('the relay tunnel explains instead of offering buttons', (tester) async {
      await _pump(tester, overrides: [activeConnectionProvider.overrideWithValue(AsyncData(_relay))]);
      expect(find.text('这个连接导不了'), findsOneWidget);
      expect(find.text('分享'), findsNothing);
    });

    testWidgets('offline', (tester) async {
      await _pump(tester, overrides: [activeConnectionProvider.overrideWithValue(const AsyncData(null))]);
      expect(find.text('分享'), findsNothing);
    });
  });

  setUpAll(loadTestFonts);
  for (final brightness in Brightness.values) {
    final mode = brightness == Brightness.dark ? 'dark' : 'light';
    testWidgets('golden ($mode)', (tester) async {
      await _pump(
        tester,
        brightness: brightness,
        overrides: [activeConnectionProvider.overrideWithValue(AsyncData(fakeConnection))],
      );
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/session_export_$mode.png'));
    });
  }
}

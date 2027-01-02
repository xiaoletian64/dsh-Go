import 'dart:async';

import 'package:dsh_app/desktop/runner_channel.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/plugins/seams/seams.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/ui_mode_state.dart';
import 'package:dsh_app/ui/plugins/seats/plugin_web_places.dart';
import 'package:dsh_app/ui/web/dsh_web_launcher.dart';
import 'package:dsh_app/ui/web/web_home.dart';
import 'package:dsh_app/ui/web/web_target.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';

class _Host extends ActiveHostController {
  @override
  HostRef build() => HostRef.thisComputer;

  void switchTo(HostRef host) => state = host;
}

HostConnection _computer({
  String base = 'http://127.0.0.1:31300',
  String? authority,
  bool hasDsh = true,
  String id = 'this',
}) {
  final uri = Uri.parse(base);
  final http = DshConnection(
    uri,
    hostHeader: authority,
    cookie: DshCookie(name: 'dsh-auth-fixture', value: 'fixture-cookie', authority: authority ?? uri.authority),
  );
  final client = DshClient(http);
  addTearDown(client.close);
  return HostConnection(client: client, isLocal: false, kind: HostKind.computer, hostId: id, hasDsh: hasDsh);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTestFonts);
  late List<MethodCall> calls;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(runnerChannel, (call) async {
      calls.add(call);
      return call.method == 'openDshWeb' ? true : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(runnerChannel, null));
  });

  testWidgets('the plugin detail web entry opens this PC instead of asking to reconnect', (tester) async {
    const package = 'ds-harness-remote';
    const inventory = SeatInventory(
      webReachable: true,
      packages: {package: PluginClientInfo(package: package, hasClient: true, installed: true, enabled: true)},
    );
    await tester.pumpWidget(
      testApp(
        const Scaffold(body: PluginWebPlacesSection(package: package)),
        overrides: [
          ...ChatHarness().overrides,
          operatingSystemProvider.overrideWithValue('windows'),
          activeHostProvider.overrideWith(_Host.new),
          readListLiveConnectionProvider.overrideWithValue(_computer()),
          seatInventoryProvider.overrideWithValue(inventory),
          seatRenderersProvider.overrideWithValue(const SeatRenderers()),
        ],
      ),
    );
    await tester.tap(find.byKey(const ValueKey('web-place-unknown')));
    await pumpFrames(tester);
    expect(calls.single.method, 'openDshWeb');
    expect((calls.single.arguments as Map)['target'], isEmpty);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('Windows plugin opens the live local engine and keeps the plugin target on the native channel', (
    tester,
  ) async {
    final host = _Host();
    final connection = _computer();
    await tester.pumpWidget(
      testApp(
        Consumer(
          builder: (context, ref, _) => Scaffold(
            body: TextButton(
              onPressed: () => openDshWeb(
                context,
                ref,
                target: const DshWebTarget(pluginsTab: 'remote', panel: DshWebPanel.plugins),
              ),
              child: const Text('open'),
            ),
          ),
        ),
        overrides: [
          operatingSystemProvider.overrideWithValue('windows'),
          activeHostProvider.overrideWith(() => host),
          readListLiveConnectionProvider.overrideWithValue(connection),
        ],
      ),
    );
    await tester.tap(find.text('open'));
    for (var i = 0; i < 30 && calls.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(calls.single.method, 'openDshWeb');
    final params = calls.single.arguments as Map;
    expect(params.keys, unorderedEquals(['port', 'cookieName', 'cookieValue', 'bridge', 'target']));
    expect(params['port'], 31300);
    expect(params['cookieName'], 'dsh-auth-fixture');
    expect(params['bridge'], contains('window.__dshAppOpen = function'));
    expect(params['target'], contains('"pluginsTab":"remote"'));
    expect(params['target'], isNot(contains('fixture-cookie')));
    expect(params['bridge'], isNot(contains('fixture-cookie')));
    await pumpFrames(tester);
    host.switchTo(const HostRef.computer('other'));
    await pumpFrames(tester);
    expect(calls.last.method, 'closeDshWeb');
  });

  test('a late plugin asset load cannot replace a newer request or report a launch error', () async {
    final active = _computer();
    final container = ProviderContainer.test(
      overrides: [
        operatingSystemProvider.overrideWithValue('windows'),
        activeHostProvider.overrideWith(_Host.new),
        readListLiveConnectionProvider.overrideWith((ref) => active),
      ],
    );
    final window = (container.read(dshWebAccessProvider) as ComputerDshWeb).window;
    final first = window.open(const DshWebTarget(panel: DshWebPanel.plugins));
    expect(await window.open(const DshWebTarget()), isTrue);
    expect(await first, isNull);
    expect(calls, hasLength(1));
    expect((calls.single.arguments as Map)['target'], isEmpty);
  });

  for (final started in [false, true]) {
    test('a same-frame host switch retires a captured web entry (opened: $started)', () async {
      final host = _Host();
      final container = ProviderContainer.test(
        overrides: [
          operatingSystemProvider.overrideWithValue('windows'),
          activeHostProvider.overrideWith(() => host),
          readListLiveConnectionProvider.overrideWithValue(_computer()),
        ],
      );
      final window = (container.read(dshWebAccessProvider) as ComputerDshWeb).window;
      if (started) expect(await window.open(const DshWebTarget()), isTrue);
      host.switchTo(const HostRef.computer('other'));
      expect(await window.open(const DshWebTarget()), isFalse);
      expect(calls.map((call) => call.method), started ? ['openDshWeb', 'closeDshWeb'] : isEmpty);
    });
  }

  test('closing the DSH mux retires the window even if the host wrapper remains', () async {
    final connection = _computer();
    final container = ProviderContainer.test(
      overrides: [
        operatingSystemProvider.overrideWithValue('windows'),
        activeHostProvider.overrideWith(_Host.new),
        activeConnectionProvider.overrideWithValue(AsyncData(connection)),
      ],
    );
    final window = (container.read(dshWebAccessProvider) as ComputerDshWeb).window;
    expect(await window.open(const DshWebTarget()), isTrue);
    await container.pump();
    await connection.client.mux.close();
    await container.pump();
    expect(await window.open(const DshWebTarget()), isFalse);
    expect(calls.map((call) => call.method), ['openDshWeb', 'closeDshWeb']);
  });

  test('connection replacement retires a window even after the launching sheet is gone', () async {
    var active = _computer();
    final next = _computer(base: 'http://127.0.0.1:32101');
    final container = ProviderContainer.test(
      overrides: [
        operatingSystemProvider.overrideWithValue('windows'),
        activeHostProvider.overrideWith(_Host.new),
        readListLiveConnectionProvider.overrideWith((ref) => active),
      ],
    );
    final access = container.read(dshWebAccessProvider) as ComputerDshWeb;
    expect(await access.window.open(const DshWebTarget()), isTrue);
    await container.pump();
    active = next;
    container.invalidate(readListLiveConnectionProvider);
    await container.pump();
    expect(calls.map((call) => call.method), ['openDshWeb', 'closeDshWeb']);
    expect(await access.window.open(const DshWebTarget()), isFalse);
  });

  test('a login on the same port replaces the old authenticated window before reopening', () async {
    final connection = _computer();
    final container = ProviderContainer.test(
      overrides: [
        operatingSystemProvider.overrideWithValue('windows'),
        activeHostProvider.overrideWith(_Host.new),
        readListLiveConnectionProvider.overrideWithValue(connection),
      ],
    );
    final access = container.read(dshWebAccessProvider) as ComputerDshWeb;
    expect(await access.window.open(const DshWebTarget()), isTrue);
    expect(await access.window.open(const DshWebTarget()), isTrue);
    connection.client.connection.cookie = const DshCookie(
      name: 'dsh-auth-fixture',
      value: 'replacement',
      authority: '127.0.0.1:31300',
    );
    expect(await access.window.open(const DshWebTarget()), isTrue);
    expect(calls.map((call) => call.method), ['openDshWeb', 'openDshWeb', 'closeDshWeb', 'openDshWeb']);
    expect((calls.last.arguments as Map)['cookieValue'], 'replacement');
    connection.client.connection.cookie = null;
    expect(await access.window.open(const DshWebTarget()), isFalse);
    expect(calls.last.method, 'closeDshWeb');
  });

  test('expired or mismatched cookies stay off the platform channel', () async {
    final connection = _computer();
    final container = ProviderContainer.test(
      overrides: [
        operatingSystemProvider.overrideWithValue('windows'),
        activeHostProvider.overrideWith(_Host.new),
        readListLiveConnectionProvider.overrideWithValue(connection),
      ],
    );
    final access = container.read(dshWebAccessProvider) as ComputerDshWeb;
    for (final cookie in [
      const DshCookie(name: 'dsh-auth-fixture', value: 'fixture-cookie', authority: '127.0.0.1:31301'),
      DshCookie(
        name: 'dsh-auth-fixture',
        value: 'fixture-cookie',
        authority: '127.0.0.1:31300',
        expiresAt: DateTime(2000),
      ),
      null,
    ]) {
      connection.client.connection.cookie = cookie;
      expect(await access.window.open(const DshWebTarget()), isFalse);
    }
    expect(calls, isEmpty);
  });

  test('gateway peers, nonlocal authorities and agents-only connections never get a local web window', () {
    for (final connection in [
      _computer(id: 'peer'),
      _computer(base: 'http://192.0.2.1:31300'),
      _computer(authority: '127.0.0.1:32300'),
      _computer(hasDsh: false),
    ]) {
      final container = ProviderContainer.test(
        overrides: [
          operatingSystemProvider.overrideWithValue('windows'),
          activeHostProvider.overrideWith(_Host.new),
          activeConnectionProvider.overrideWithValue(AsyncData(connection)),
          readListLiveConnectionProvider.overrideWithValue(connection),
          hostNameProvider.overrideWith((ref, host) => 'this PC'),
        ],
      );
      final access = container.read(dshWebAccessProvider) as NoDshWeb;
      if (!connection.hasDsh) expect(access.reason, appL10n.webStartToOpen);
    }
    expect(calls, isEmpty);
  });

  Future<ProviderContainer> mountWebHome(
    WidgetTester tester,
    HostConnection? Function() current, {
    DshWebTarget? initial,
  }) async {
    await tester.pumpWidget(
      testApp(
        WebHome(initial: initial),
        overrides: [
          ...ChatHarness().overrides,
          operatingSystemProvider.overrideWithValue('windows'),
          activeHostProvider.overrideWith(_Host.new),
          readListLiveConnectionProvider.overrideWith((ref) => current()),
          hostNameProvider.overrideWith((ref, host) => 'this PC'),
        ],
      ),
    );
    await pumpFrames(tester);
    return ProviderScope.containerOf(tester.element(find.byType(WebHome)));
  }

  for (final destination in ['restored', 'notification']) {
    testWidgets('Windows opens the latest $destination session once when the engine connects', (tester) async {
      HostConnection? active;
      final container = await mountWebHome(tester, () => active, initial: const DshWebTarget(sessionId: 'restored'));
      if (destination == 'notification') {
        container.read(currentSessionProvider.notifier).select(destination);
        await pumpFrames(tester);
      }
      expect(calls, isEmpty);
      active = _computer();
      container.invalidate(readListLiveConnectionProvider);
      for (var i = 0; i < 30 && calls.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      expect(container.read(dshWebAccessProvider), isA<ComputerDshWeb>());
      expect((calls.single.arguments as Map)['target'], contains(destination));
      active = _computer(base: 'http://127.0.0.1:31900');
      container.invalidate(readListLiveConnectionProvider);
      await pumpFrames(tester);
      expect(calls.map((call) => call.method), ['openDshWeb', 'closeDshWeb', 'openDshWeb']);
      expect((calls.last.arguments as Map)['target'], isEmpty);
      expect((calls.last.arguments as Map)['port'], 31900);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('clearing a queued session before Windows connects never opens the abandoned chat', (tester) async {
    HostConnection? active;
    final container = await mountWebHome(tester, () => active);
    final current = container.read(currentSessionProvider.notifier);
    current.select('abandoned-chat');
    await pumpFrames(tester);
    current.select(null);
    await pumpFrames(tester);
    expect(calls, isEmpty);
    active = _computer();
    container.invalidate(readListLiveConnectionProvider);
    for (var i = 0; i < 30 && calls.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect((calls.single.arguments as Map)['target'], isNot(contains('abandoned-chat')));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('disconnecting before the first Windows frame drops the previous engine handoff', (tester) async {
    HostConnection? active;
    final container = await mountWebHome(tester, () => active, initial: const DshWebTarget(sessionId: 'old-engine'));
    active = _computer();
    container.invalidate(readListLiveConnectionProvider);
    expect(container.read(dshWebAccessProvider), isA<ComputerDshWeb>());
    active = null;
    container.invalidate(readListLiveConnectionProvider);
    await pumpFrames(tester);
    expect(calls, isEmpty);
    active = _computer(base: 'http://127.0.0.1:31900');
    container.invalidate(readListLiveConnectionProvider);
    await pumpFrames(tester);
    expect((calls.single.arguments as Map)['port'], 31900);
    expect((calls.single.arguments as Map)['target'], isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a queued session selection cannot jump to a replacement Windows engine', (tester) async {
    var active = _computer();
    final container = await mountWebHome(tester, () => active);
    container.read(currentSessionProvider.notifier).select('retired-chat');
    active = _computer(base: 'http://127.0.0.1:31900');
    container.invalidate(readListLiveConnectionProvider);
    await pumpFrames(tester);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pump();
    expect(calls.map((call) => call.method), ['openDshWeb', 'closeDshWeb', 'openDshWeb']);
    expect((calls.last.arguments as Map)['target'], isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a queued plugin entry does not launch twice on a replacement engine', (tester) async {
    var active = _computer();
    final replacement = _computer(base: 'http://127.0.0.1:31900');
    final container = await mountWebHome(tester, () => active);
    expect(calls.single.method, 'openDshWeb');
    container.read(webOpenProvider.notifier).request(const DshWebTarget());
    active = replacement;
    container.invalidate(readListLiveConnectionProvider);
    await pumpFrames(tester);
    expect(calls.map((call) => call.method), ['openDshWeb', 'closeDshWeb', 'openDshWeb']);
    expect((calls.last.arguments as Map)['port'], 31900);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final disconnected in [false, true]) {
    testWidgets('a late native startup failure is shown only on the same engine (closed: $disconnected)', (
      tester,
    ) async {
      HostConnection? active = _computer();
      final startup = Completer<bool>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(runnerChannel, (call) {
        calls.add(call);
        return call.method == 'openDshWeb' ? startup.future : Future.value();
      });
      final container = await mountWebHome(tester, () => active);
      expect(calls.single.method, 'openDshWeb');
      if (disconnected) {
        active = null;
        container.invalidate(readListLiveConnectionProvider);
        await pumpFrames(tester);
        expect(calls.last.method, 'closeDshWeb');
      }
      startup.complete(false);
      await pumpFrames(tester);
      expect(find.text(appL10n.webWindowsUnavailable), disconnected ? findsNothing : findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('web home opens and reopens a Windows window without the mobile WebView plugin', (tester) async {
    final connection = _computer();
    await mountWebHome(tester, () => connection);
    expect(calls.single.method, 'openDshWeb');
    await tester.tap(find.text(appL10n.hubInterfaceOpenWeb));
    await pumpFrames(tester);
    expect(calls.where((call) => call.method == 'openDshWeb'), hasLength(2));
    expect(find.text(appL10n.webWindowsUnavailable), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

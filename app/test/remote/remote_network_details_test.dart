import 'dart:async';

import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/remote/link_status.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/notify_state.dart' show appForegroundProvider;
import 'package:dsh_app/state/remote_transport.dart';
import 'package:dsh_app/state/ssh_retention.dart';
import 'package:dsh_app/ui/remote/network_details_sheet.dart';
import 'package:dsh_app/ui/remote/remote_screen.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteDirectTiming;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import 'support/fake_relay.dart';

const _host = HostRef.relay('mac');

class _InspectableLink extends HostLink implements NetworkInspectableHostLink {
  _InspectableLink(this._status);

  HostLinkStatus _status;
  VoidCallback? onStatusSample;

  @override
  HostLinkStatus get status {
    final snapshot = _status;
    final onSample = onStatusSample;
    onStatusSample = null;
    onSample?.call();
    return snapshot;
  }

  final changes = StreamController<HostLinkStatus>.broadcast(sync: true);
  int inspections = 0;
  int retries = 0;
  Future<RemoteNetworkStatus?> Function()? inspect;

  void emit(HostLinkStatus next) {
    _status = next;
    changes.add(next);
  }

  @override
  Future<RemoteNetworkStatus?> inspectNetwork() async {
    inspections++;
    final result = await inspect?.call();
    if (result != null && status.isConnected) {
      emit(HostLinkStatus(HostLinkPhase.connected, path: result.path, network: result));
    }
    return result;
  }

  @override
  Stream<HostLinkStatus> get statuses => changes.stream;
  @override
  DshClient? currentClient;
  @override
  Stream<DshClient> get clients => const Stream.empty();
  @override
  Future<DshClient> open() => throw UnimplementedError();
  @override
  void kick() {}
  @override
  void retry() => retries++;
  @override
  Future<void> close() async {}
}

void main() {
  setUp(() {
    AppLocale.use(AppLocale.zhCN);
    SharedPreferences.setMockInitialValues({ActiveHostController.prefsKey: _host.encode()});
  });

  testWidgets('foreground reuse expires in the background without closing an active consumer', (tester) async {
    SharedPreferences.setMockInitialValues({RetainSshPreference.prefsKey: true});
    final c = ProviderContainer.test();
    await c.read(retainSshProvider.future);
    final link = _InspectableLink(HostLinkStatus.idle);
    addTearDown(link.changes.close);
    final foreground = c.read(appForegroundProvider.notifier);
    final owner = Provider.autoDispose<void>((ref) => observeSshSession(ref, 'lab', link));
    final active = c.listen(owner, (_, _) {});
    link.emit(const HostLinkStatus(HostLinkPhase.connected));
    foreground.set(false);
    await tester.pump(const Duration(minutes: 6));
    expect(c.exists(owner), isTrue);
    foreground.set(true);
    active.close();
    await tester.pump();
    expect(c.exists(owner), isTrue);
    foreground.set(false);
    await tester.pump(const Duration(minutes: 4));
    foreground.set(true);
    await tester.pump(const Duration(minutes: 2));
    expect(c.exists(owner), isTrue);
    foreground.set(false);
    await tester.pump(const Duration(minutes: 5));
    await tester.pump();
    expect(c.exists(owner), isFalse);
    expect(c.read(sshPresenceProvider('lab')), HostLinkPhase.idle);
    await tester.pump(Duration.zero);
  });

  testWidgets('background expiry waits for all transfers including an unsuccessful upload', (tester) async {
    SharedPreferences.setMockInitialValues({RetainSshPreference.prefsKey: true});
    final c = ProviderContainer.test();
    await c.read(retainSshProvider.future);
    final client = DshClient(DshConnection(Uri.parse('http://127.0.0.1:0')));
    addTearDown(client.close);
    final link = _InspectableLink(const HostLinkStatus(HostLinkPhase.connected))..currentClient = client;
    addTearDown(link.changes.close);
    final owner = Provider.autoDispose<void>((ref) => observeSshSession(ref, 'lab', link));
    final active = c.listen(owner, (_, _) {});
    final first = Completer<void>();
    final second = Completer<int>();
    final failure = expectLater(client.trackFileTransfer(first.future), throwsStateError);
    final success = client.trackFileTransfer(second.future);
    c.read(appForegroundProvider.notifier).set(false);
    active.close();
    await tester.pump(const Duration(minutes: 5));
    final heldAtExpiry = c.exists(owner);
    first.completeError(StateError('transfer cancelled'));
    await failure;
    await tester.pump(Duration.zero);
    final heldAfterFailure = c.exists(owner);
    second.complete(42);
    expect(await success, 42);
    await tester.pump(Duration.zero);
    expect(heldAtExpiry, isTrue);
    expect(heldAfterFailure, isTrue);
    expect(c.exists(owner), isFalse);
    expect(client.pendingFileTransfers, isNull);
  });

  testWidgets('a transfer started after background expiry survives the last consumer leaving', (tester) async {
    SharedPreferences.setMockInitialValues({RetainSshPreference.prefsKey: true});
    final c = ProviderContainer.test();
    await c.read(retainSshProvider.future);
    final client = DshClient(DshConnection(Uri.parse('http://127.0.0.1:0')));
    addTearDown(client.close);
    final link = _InspectableLink(const HostLinkStatus(HostLinkPhase.connected))..currentClient = client;
    addTearDown(link.changes.close);
    final owner = Provider.autoDispose<void>((ref) => observeSshSession(ref, 'lab', link));
    final active = c.listen(owner, (_, _) {});
    final foreground = c.read(appForegroundProvider.notifier);
    foreground.set(false);
    await tester.pump(const Duration(minutes: 6));
    final pending = Completer<void>();
    final transfer = client.trackFileTransfer(pending.future);
    active.close();
    await tester.pump(Duration.zero);
    expect(c.exists(owner), isTrue);
    foreground.set(true);
    pending.complete();
    await transfer;
    await tester.pump(Duration.zero);
    expect(c.exists(owner), isTrue);
    await c.read(retainSshProvider.notifier).set(false);
    await tester.pump(Duration.zero);
    expect(c.exists(owner), isFalse);
  });

  test('the host link subscription sees a broadcast scheduled during the initial snapshot', () async {
    final link = _InspectableLink(const HostLinkStatus(HostLinkPhase.connecting));
    addTearDown(link.changes.close);
    bool? listeningWhenSampled;
    link.onStatusSample = () {
      // A fast handshake completes before the old async* resumes after its first yield.
      listeningWhenSampled = link.changes.hasListener;
      scheduleMicrotask(() => link.emit(const HostLinkStatus(HostLinkPhase.connected)));
    };
    final container = ProviderContainer(overrides: [hostLinkProvider.overrideWith((ref, host) => link)]);
    addTearDown(container.dispose);
    final provider = hostLinkStatusProvider(_host);
    final phases = <HostLinkPhase>[];
    container.listen(provider, (_, next) {
      if (next.value case final status?) phases.add(status.phase);
    }, fireImmediately: true);
    await Future<void>.delayed(Duration.zero);
    expect(listeningWhenSampled, isTrue);
    expect(phases, [HostLinkPhase.connecting, HostLinkPhase.connected]);

    link.emit(const HostLinkStatus(HostLinkPhase.reconnecting));
    link.emit(const HostLinkStatus(HostLinkPhase.connected));
    await Future<void>.delayed(Duration.zero);
    expect(phases, [
      HostLinkPhase.connecting,
      HostLinkPhase.connected,
      HostLinkPhase.reconnecting,
      HostLinkPhase.connected,
    ]);
  });

  Future<void> frames(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> pump(WidgetTester tester, _InspectableLink link, {bool page = false, String? os}) async {
    usePhoneSurface(tester);
    addTearDown(link.changes.close);
    await tester.pumpWidget(
      goldenApp(
        home: page ? const RemoteScreen() : const Scaffold(body: RemoteNetworkDetailsSheet(host: _host)),
        brightness: Brightness.light,
        overrides: [
          secretStoreProvider.overrideWithValue(MemorySecretStore()),
          networkKicksProvider.overrideWithValue(const Stream.empty()),
          relayBackendProvider.overrideWithValue(FakeRelayBackend(user: sampleRelayUser)),
          hostLinkProvider.overrideWith((ref, host) => link),
          hostNameProvider.overrideWith((ref, host) => 'Workstation'),
          if (os != null) operatingSystemProvider.overrideWithValue(os),
          localRuntimeProvider.overrideWith(
            () => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus)),
          ),
        ],
      ),
    );
    await frames(tester);
  }

  testWidgets('automatic routing has no direct toggle or stale search setting', (tester) async {
    await pump(tester, _InspectableLink(HostLinkStatus.idle), page: true);
    expect(find.byKey(const ValueKey('remote-direct')), findsNothing);
    expect(SettingsIndex.spot('remote-direct'), isNull);
    expect(SettingsIndex.spot('remote-auto-connect'), isNotNull);
    final startup = find.byKey(const ValueKey('remote-auto-connect'));
    await tester.scrollUntilVisible(startup, 300);
    expect(startup, findsOneWidget);
  });

  testWidgets('transport preference is searchable and explains its effect on reconnect', (tester) async {
    await pump(tester, _InspectableLink(HostLinkStatus.idle), page: true);
    final tile = find.byKey(const ValueKey('remote-transport'));
    expect(SettingsIndex.spot('remote-transport'), isNotNull);
    await tester.scrollUntilVisible(tile, 300);
    await tester.pump();
    final cellular = find.byKey(const ValueKey('remote-cellular-relay'));
    await tester.ensureVisible(cellular);
    await tester.tap(find.text('蜂窝网络仅用 Relay'));
    await frames(tester);
    expect(find.textContaining('蜂窝网络下跳过直连'), findsOneWidget);
    await tester.tap(find.text('跳过 TURN'));
    await frames(tester);
    bool cellularEnabled() => tester.widget<Switch>(find.descendant(of: cellular, matching: find.byType(Switch))).value;
    expect(cellularEnabled(), isTrue);
    expect(find.textContaining('失败直接使用 Relay'), findsOneWidget);
    await tester.tap(find.text('TURN 优先'));
    await frames(tester);
    expect(find.textContaining('TURN → Relay'), findsOneWidget);
    expect(cellularEnabled(), isTrue);
    await tester.tap(find.text('蜂窝网络仅用 Relay'));
    await frames(tester);
    expect(cellularEnabled(), isFalse);
    expect(find.textContaining('TURN → Relay'), findsOneWidget);
    await tester.tap(find.text('仅 Relay'));
    await frames(tester);
    expect(find.textContaining('只使用 Relay'), findsOneWidget);
  });

  testWidgets('HarmonyOS has no unavailable WebRTC choices', (tester) async {
    await pump(tester, _InspectableLink(HostLinkStatus.idle), page: true, os: 'ohos');
    await tester.scrollUntilVisible(find.byKey(const ValueKey('remote-compact-history')), 300);
    expect(find.byKey(const ValueKey('remote-transport')), findsNothing);
    expect(find.byKey(const ValueKey('remote-cellular-relay')), findsNothing);
  });

  testWidgets('compact history is an opt-in searchable preference with delayed application explained', (tester) async {
    await pump(tester, _InspectableLink(HostLinkStatus.idle), page: true);
    final compact = find.byKey(const ValueKey('remote-compact-history'));
    await tester.scrollUntilVisible(compact, 300);
    await tester.pump();
    expect(SettingsIndex.spot('remote-compact-history'), isNotNull);
    expect(tester.widget<SettingsSwitchTile>(compact).value, isFalse);
    expect(find.textContaining('切换主机或重启 App 后生效'), findsOneWidget);
    await tester.tap(compact);
    await frames(tester);
    expect(tester.widget<SettingsSwitchTile>(compact).value, isTrue);
    expect((await SharedPreferences.getInstance()).getBool(RemoteCompactHistoryController.prefsKey), isTrue);
  });

  testWidgets('a reconnecting relay exposes the retry time and public reason, never the raw failure', (tester) async {
    final link = _InspectableLink(
      HostLinkStatus(
        HostLinkPhase.reconnecting,
        attempt: 2,
        error: const HostLinkError(
          HostLinkErrorKind.hostOffline,
          '主机已离线',
          diagnosticCode: HostLinkDiagnosticCode.remoteHostOffline,
          detail: 'PRIVATE_DETAIL',
          retryable: true,
        ),
        nextRetryAt: DateTime(2026, 10, 30, 7, 5, 9),
      ),
    );
    await pump(tester, link, page: true);
    await tester.tap(find.textContaining('主机已离线').first);
    await frames(tester);
    final sheet = find.byType(RemoteNetworkDetailsSheet);
    expect(sheet, findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.text('主机已离线 · remoteHostOffline')), findsOneWidget);
    expect(find.text('07:05:09'), findsOneWidget);
    link.emit(
      const HostLinkStatus(
        HostLinkPhase.reconnecting,
        error: HostLinkError(
          HostLinkErrorKind.unreachable,
          '连接已断开',
          closeCode: 4009,
          detail: 'PRIVATE_DETAIL',
          retryable: true,
        ),
      ),
    );
    await frames(tester);
    expect(find.descendant(of: sheet, matching: find.text('连接已断开 · WS 4009')), findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.textContaining('PRIVATE_DETAIL')), findsNothing);
    expect(link.inspections, 0);
    link.emit(const HostLinkStatus(HostLinkPhase.connected, path: RelayPath.lan));
    await frames(tester);
    expect(find.text('07:05:09'), findsNothing);
    expect(find.textContaining('remoteHostOffline'), findsNothing);
    expect(find.textContaining('WS 4009'), findsNothing);
  });

  testWidgets('SSH reuse is searchable and off by default', (tester) async {
    await pump(tester, _InspectableLink(HostLinkStatus.idle), page: true);
    final tile = find.byKey(const ValueKey('remote-retain-ssh'));
    await tester.scrollUntilVisible(tile, 300);
    await frames(tester);
    expect(SettingsIndex.spot('remote-retain-ssh'), isNotNull);
    expect(tester.widget<SettingsSwitchTile>(tile).value, isFalse);
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    await frames(tester);
    expect(tester.widget<SettingsSwitchTile>(tile).value, isTrue);
    expect((await SharedPreferences.getInstance()).getBool(RetainSshPreference.prefsKey), isTrue);
  });

  for (final mode in RemoteTransportPreference.values) {
    testWidgets('Wi-Fi reconnect advice follows the selected transport: ${mode.name}', (tester) async {
      SharedPreferences.setMockInitialValues({
        ActiveHostController.prefsKey: _host.encode(),
        RemoteTransportController.prefsKey: mode.name,
      });
      final link = _InspectableLink(const HostLinkStatus(HostLinkPhase.connected, path: RelayPath.relay));
      await pump(tester, link, os: 'android');
      final direct = mode == RemoteTransportPreference.automatic || mode == RemoteTransportPreference.skipTurn;
      expect(find.textContaining('回到与主机相同的 Wi-Fi'), direct ? findsOneWidget : findsNothing);
      expect(link.retries, 0);
    });
  }

  for (final path in [RelayPath.lan, RelayPath.p2p, RelayPath.turn, RelayPath.relay]) {
    testWidgets('connected host shows ${path.name} and opens network details', (tester) async {
      final link = _InspectableLink(HostLinkStatus(HostLinkPhase.connected, path: path));
      await pump(tester, link, page: true);
      expect(find.text('已连接 · ${path.label} · 端到端加密'), findsOneWidget);
      final entry = find.byKey(const ValueKey('remote-network-mac'));
      await tester.ensureVisible(entry);
      await tester.tap(entry);
      await frames(tester);
      final sheet = find.byType(RemoteNetworkDetailsSheet);
      expect(sheet, findsOneWidget);
      expect(find.descendant(of: sheet, matching: find.text('Workstation')), findsOneWidget);
      expect(find.descendant(of: sheet, matching: find.text('DSH Remote')), findsOneWidget);
      expect(find.descendant(of: sheet, matching: find.textContaining('聊天里看不到插件按钮')), findsOneWidget);
      expect(find.text(path.label), findsWidgets);
      expect(find.text('未测量'), findsNWidgets(2));
      expect(link.inspections, 0, reason: 'opening details does not continuously probe the connection');
      expect(link.retries, 0);
      final reconnect = find.descendant(of: sheet, matching: find.text('重新连接'));
      await tester.ensureVisible(reconnect);
      await tester.tap(reconnect);
      await frames(tester);
      expect(link.retries, 1);
    });
  }

  testWidgets('measurement is on demand and shows actual timing', (tester) async {
    final link = _InspectableLink(
      const HostLinkStatus(
        HostLinkPhase.connected,
        path: RelayPath.lan,
        network: RemoteNetworkStatus(path: RelayPath.lan, connectDuration: Duration(milliseconds: 315)),
      ),
    );
    final pending = Completer<RemoteNetworkStatus?>();
    link.inspect = () => pending.future;
    await pump(tester, link);
    expect(find.text('315 毫秒'), findsOneWidget);
    expect(find.text('未测量'), findsOneWidget);
    await tester.tap(find.text('测量延迟'));
    await frames(tester);
    expect(find.text('正在测量…'), findsOneWidget);
    expect(link.inspections, 1);
    pending.complete(
      const RemoteNetworkStatus(
        path: RelayPath.p2p,
        connectDuration: Duration(milliseconds: 315),
        roundTripTime: Duration(milliseconds: 47),
      ),
    );
    await frames(tester);
    expect(find.text('47 毫秒'), findsOneWidget);
    expect(find.text(RelayPath.p2p.label), findsOneWidget);
    expect(link.status.isConnected, isTrue);
  });

  testWidgets('selected IPv6 and ICE protocol are visible without candidate addresses', (tester) async {
    final link = _InspectableLink(
      const HostLinkStatus(
        HostLinkPhase.connected,
        path: RelayPath.p2p,
        network: RemoteNetworkStatus(
          path: RelayPath.p2p,
          localIpVersion: NetworkIpVersion.ipv6,
          remoteIpVersion: NetworkIpVersion.ipv6,
          iceProtocol: NetworkIceProtocol.udp,
        ),
      ),
    );
    await pump(tester, link);
    expect(find.text('IPv6'), findsNWidgets(2));
    expect(find.text('UDP'), findsOneWidget);
    expect(find.text('手机 ICE IP 版本'), findsOneWidget);
    expect(find.text('主机 ICE IP 版本'), findsOneWidget);
    expect(link.inspections, 0);
    link.emit(const HostLinkStatus(HostLinkPhase.reconnecting));
    await frames(tester);
    expect(find.text('IPv6'), findsNothing);
    expect(find.text('UDP'), findsNothing);
  });

  testWidgets('direct fallback details distinguish missing signals and disappear on reconnect', (tester) async {
    final link = _InspectableLink(
      const HostLinkStatus(
        HostLinkPhase.connected,
        path: RelayPath.relay,
        network: RemoteNetworkStatus(
          path: RelayPath.relay,
          fallbackReason: 'directTimeout',
          directTiming: RemoteDirectTiming(
            requestAtEpochMs: 1800000000000,
            acceptedAtEpochMs: 1800000000030,
            offerAtEpochMs: 1800000000960,
            localHostCandidateAtEpochMs: 1800000000968,
            iceLookupMs: 910,
            budgetMs: 8000,
          ),
        ),
      ),
    );
    await pump(tester, link);
    final details = find.text('直连协商详情');
    expect(details, findsOneWidget);
    expect(find.text('发出本机 host 候选'), findsNothing);
    await tester.ensureVisible(details);
    await tester.tap(details);
    await frames(tester);
    for (final ms in [30, 960, 968, 910, 8000]) {
      expect(find.text(appL10n.remoteNetworkMilliseconds(ms)), findsOneWidget);
    }
    expect(find.text('未观测到'), findsNWidgets(2));
    expect(find.textContaining('1800000'), findsNothing);
    expect(link.inspections, 0);
    link.emit(const HostLinkStatus(HostLinkPhase.reconnecting));
    await frames(tester);
    expect(details, findsNothing);
    expect(find.text('未观测到'), findsNothing);
  });

  testWidgets('Relay never borrows IP metadata from a previous ICE path', (tester) async {
    final link = _InspectableLink(
      const HostLinkStatus(
        HostLinkPhase.connected,
        path: RelayPath.relay,
        network: RemoteNetworkStatus(
          path: RelayPath.relay,
          localIpVersion: NetworkIpVersion.ipv6,
          iceProtocol: NetworkIceProtocol.udp,
        ),
      ),
    );
    await pump(tester, link);
    expect(find.text('IPv6'), findsNothing);
    expect(find.text('UDP'), findsNothing);
    expect(find.text('手机 ICE IP 版本'), findsNothing);
  });

  testWidgets('unknown fallback and measurement failure never expose technical data', (tester) async {
    final link = _InspectableLink(
      const HostLinkStatus(
        HostLinkPhase.connected,
        path: RelayPath.relay,
        network: RemoteNetworkStatus(path: RelayPath.relay, fallbackReason: 'token=secret 192.168.0.1 SDP'),
      ),
    );
    link.inspect = () async => throw StateError('token=secret 192.168.0.1 SDP');
    await pump(tester, link);
    expect(find.text('回落原因'), findsOneWidget);
    expect(find.textContaining('token='), findsNothing);
    await tester.tap(find.text('测量延迟'));
    await frames(tester);
    expect(find.text('没能测量，稍后再试'), findsOneWidget);
    expect(find.textContaining('192.168'), findsNothing);
    expect(find.textContaining('SDP'), findsNothing);
    expect(link.status.isConnected, isTrue);
  });

  group('without a direct path to try (HarmonyOS)', () {
    final zh = lookupL10n(AppLocale.zhCN);
    _InspectableLink relayOnly() => _InspectableLink(
      const HostLinkStatus(
        HostLinkPhase.connected,
        path: RelayPath.relay,
        network: RemoteNetworkStatus(path: RelayPath.relay, fallbackReason: 'webrtcUnavailable'),
      ),
    );

    testWidgets('on HarmonyOS: the relay is simply how this version connects', (tester) async {
      await pump(tester, relayOnly(), os: 'ohos');
      expect(find.textContaining(zh.harmonyNetworkRelayOnly), findsOneWidget);
      expect(find.text(zh.harmonyNetworkFallbackRelayOnly), findsOneWidget);
      expect(find.textContaining('LAN → P2P'), findsNothing);
      expect(find.textContaining('回到与主机相同的 Wi-Fi'), findsNothing);
      expect(find.text(zh.remoteNetworkFallbackWebrtcUnavailable), findsNothing);
    });

    testWidgets('on Android: the order it tries, and the device at fault', (tester) async {
      await pump(tester, relayOnly(), os: 'android');
      expect(find.textContaining(zh.remoteNetworkAutomatic), findsOneWidget);
      expect(find.text(zh.remoteNetworkFallbackWebrtcUnavailable), findsOneWidget);
      expect(find.textContaining('回到与主机相同的 Wi-Fi'), findsNothing);
    });
  });

  testWidgets('fallback codes are explained in the current language', (tester) async {
    final link = _InspectableLink(
      const HostLinkStatus(
        HostLinkPhase.connected,
        path: RelayPath.relay,
        network: RemoteNetworkStatus(path: RelayPath.relay, fallbackReason: 'turnTimeout'),
      ),
    );
    await pump(tester, link);
    expect(find.text('TURN 连接超时，已使用 Relay 中继'), findsOneWidget);
    expect(find.text('turnTimeout'), findsNothing);
    AppLocale.use(AppLocale.en);
    await tester.pumpWidget(const SizedBox.shrink());
    await frames(tester);
    await tester.pumpWidget(
      goldenApp(
        home: const Scaffold(body: RemoteNetworkDetailsSheet(host: _host)),
        brightness: Brightness.light,
        overrides: [
          hostLinkProvider.overrideWith((ref, host) => link),
          hostNameProvider.overrideWith((ref, host) => 'Workstation'),
        ],
      ),
    );
    await frames(tester);
    expect(find.text('TURN timed out; using Relay.'), findsOneWidget);
  });

  testWidgets('disconnect clears measurements and ignores a late result', (tester) async {
    final pending = Completer<RemoteNetworkStatus?>();
    final link = _InspectableLink(const HostLinkStatus(HostLinkPhase.connected, path: RelayPath.lan));
    link.inspect = () => pending.future;
    await pump(tester, link);
    await tester.tap(find.text('测量延迟'));
    await frames(tester);
    link.emit(const HostLinkStatus(HostLinkPhase.reconnecting));
    await frames(tester);
    pending.complete(const RemoteNetworkStatus(path: RelayPath.lan, roundTripTime: Duration(milliseconds: 12)));
    await frames(tester);
    expect(find.text('12 毫秒'), findsNothing);
    expect(find.text('连接已断开，重新连接后可测量'), findsOneWidget);
    expect(find.text('尚未确认'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
  });
}

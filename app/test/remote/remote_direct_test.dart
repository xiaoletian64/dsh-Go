import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dsh_app/remote/relay/dsh_remote_backend.dart';
import 'package:dsh_app/remote/relay/network_route.dart';
import 'package:dsh_app/remote/relay/relay_backend.dart';
import 'package:dsh_app/remote/relay/webrtc_peer.dart';
import 'package:dsh_app/remote/link_status.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/remote_transport.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteTransportMode;

import 'support/fake_relay.dart';

import 'package:dsh_app/remote/secret_store.dart';

void main() {
  test('#1879 cellular Relay is opt-in and a tunnel on Wi-Fi returns to automatic routing', () async {
    SharedPreferences.setMockInitialValues({});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await c.read(remoteTransportProvider.future);
    await c.read(remoteTransportProvider.notifier).set(cellularRelay: true);
    final reopened = ProviderContainer();
    addTearDown(reopened.dispose);
    var route = RemoteNetworkRoute.remote;
    final backend = DshRemoteRelayBackend(
      secrets: MemorySecretStore(),
      loadTransportPreference: () => reopened.read(remoteTransportProvider.future),
      resolveNetworkRoute: () async => route,
    );
    addTearDown(backend.close);
    final routes = backend.account.preferredTransports!;
    expect(await routes(), [RemoteTransportMode.relay]);
    route = RemoteNetworkRoute.local;
    expect(await routes(), RemoteTransportMode.values);
    route = RemoteNetworkRoute.unknown;
    expect(await routes(), RemoteTransportMode.values);
    route = RemoteNetworkRoute.remote;
    await reopened.read(remoteTransportProvider.notifier).set(cellularRelay: false);
    expect(await routes(), transportsForRemoteRoute(route));
  });

  test('#2013 a Wi-Fi mode survives the cellular override, app restart and a missing network hint', () async {
    SharedPreferences.setMockInitialValues({'remote_transport': 'cellularRelay'});
    final first = ProviderContainer();
    addTearDown(first.dispose);
    expect((await first.read(remoteTransportProvider.future)).cellularRelay, isTrue);
    await first.read(remoteTransportProvider.notifier).set(mode: RemoteTransportPreference.skipTurn);
    final reopened = ProviderContainer();
    addTearDown(reopened.dispose);
    Future<RemoteNetworkRoute> Function() probe = () async => RemoteNetworkRoute.remote;
    final backend = DshRemoteRelayBackend(
      secrets: MemorySecretStore(),
      loadTransportPreference: () => reopened.read(remoteTransportProvider.future),
      resolveNetworkRoute: () => probe(),
    );
    addTearDown(backend.close);
    final routes = backend.account.preferredTransports!;
    const direct = [RemoteTransportMode.lan, RemoteTransportMode.p2p, RemoteTransportMode.relay];
    expect(await routes(), [RemoteTransportMode.relay]);
    probe = () async => RemoteNetworkRoute.local;
    expect(await routes(), direct);
    probe = () async => throw StateError('no platform network plugin');
    expect(await routes(), direct);
    probe = () => Completer<RemoteNetworkRoute>().future;
    expect(await routes(), direct);
    probe = () async => RemoteNetworkRoute.remote;
    final settings = reopened.read(remoteTransportProvider.notifier);
    await settings.set(mode: RemoteTransportPreference.turnFirst);
    expect(await routes(), [RemoteTransportMode.relay]);
    await settings.set(cellularRelay: false);
    expect(await routes(), [RemoteTransportMode.turn, RemoteTransportMode.relay]);
  });

  test('the chosen policy persists and affects the next tunnel on the same backend', () async {
    SharedPreferences.setMockInitialValues({});
    final c = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(MemorySecretStore())]);
    addTearDown(c.dispose);
    final backend = c.read(relayBackendProvider) as DshRemoteRelayBackend;
    final routes = backend.account.preferredTransports!;
    expect(await c.read(remoteTransportProvider.future), automaticRemoteTransport);
    final settings = c.read(remoteTransportProvider.notifier);
    await settings.set(mode: RemoteTransportPreference.skipTurn);
    expect(await routes(), [RemoteTransportMode.lan, RemoteTransportMode.p2p, RemoteTransportMode.relay]);
    final reopened = ProviderContainer();
    addTearDown(reopened.dispose);
    expect((await reopened.read(remoteTransportProvider.future)).mode, RemoteTransportPreference.skipTurn);
    await settings.set(mode: RemoteTransportPreference.turnFirst);
    expect(await routes(), [RemoteTransportMode.turn, RemoteTransportMode.relay]);
    await settings.set(mode: RemoteTransportPreference.relayOnly);
    expect(await routes(), [RemoteTransportMode.relay]);
    expect(c.read(relayBackendProvider), same(backend));
    final restored = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(MemorySecretStore())]);
    addTearDown(restored.dispose);
    final fresh = restored.read(relayBackendProvider) as DshRemoteRelayBackend;
    expect(await fresh.account.preferredTransports!(), [RemoteTransportMode.relay]);
  });

  for (final legacy in <bool?>[null, false, true]) {
    test('automatic transport is enabled immediately, including legacy preference $legacy', () async {
      SharedPreferences.setMockInitialValues({'remote_direct_p2p': ?legacy});
      final c = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(MemorySecretStore())]);
      addTearDown(c.dispose);
      final backend = c.read(relayBackendProvider) as DshRemoteRelayBackend;
      expect(backend.peerConnector, flutterPeerConnector);
      expect(
        backend.account.peerConnector,
        flutterPeerConnector,
        reason: 'first connect does not wait for preferences',
      );
      await pumpEventQueue();
      expect((await SharedPreferences.getInstance()).containsKey('remote_direct_p2p'), isFalse);
      expect(identical(c.read(relayBackendProvider), backend), isTrue);
    });
  }
  test('a connected Remote link reports the actual selected path', () async {
    final relay = FakeRelayBackend(user: sampleRelayUser)..path = RelayPath.p2p;
    final link = RelayHostLink(backend: relay, hostId: 'mac', resolveHost: () async => sampleRelayHosts.first);
    addTearDown(link.close);
    await link.open();
    expect(link.status.isConnected, isTrue);
    expect(link.status.path, RelayPath.p2p);
  });
}

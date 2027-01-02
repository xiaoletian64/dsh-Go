import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dsh_remote/dsh_remote.dart';
import 'package:dsh_app/remote/relay/network_route.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Wi-Fi and Ethernet prefer LAN, P2P, TURN, Relay', () {
    for (final type in [ConnectivityResult.wifi, ConnectivityResult.ethernet]) {
      expect(remoteNetworkRoute([type]), RemoteNetworkRoute.local);
      expect(transportsForRemoteRoute(remoteNetworkRoute([type])), RemoteTransportMode.values);
    }
  });
  test('cellular keeps P2P first and allows the same ICE attempt to use a hotspot LAN (#4222)', () {
    expect(remoteNetworkRoute([ConnectivityResult.mobile, ConnectivityResult.vpn]), RemoteNetworkRoute.remote);
    expect(transportsForRemoteRoute(remoteNetworkRoute([ConnectivityResult.mobile])), [
      RemoteTransportMode.p2p,
      RemoteTransportMode.lan,
      RemoteTransportMode.turn,
      RemoteTransportMode.relay,
    ]);
  });
  test('unknown, offline and VPN hints do not remove potentially reachable LAN', () {
    for (final interfaces in <List<ConnectivityResult>>[
      [],
      [ConnectivityResult.none],
      [ConnectivityResult.vpn],
      [ConnectivityResult.other],
    ]) {
      expect(transportsForRemoteRoute(remoteNetworkRoute(interfaces)), RemoteTransportMode.values);
    }
  });
}

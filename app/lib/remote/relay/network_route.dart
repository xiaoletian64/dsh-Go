import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dsh_remote/dsh_remote.dart' as remote;

import '../network_watch.dart';

enum RemoteNetworkRoute { local, remote, unknown }

enum RemoteTransportPreference { automatic, skipTurn, turnFirst, relayOnly }

typedef RemoteTransportPolicy = ({RemoteTransportPreference mode, bool cellularRelay});
const automaticRemoteTransport = (mode: RemoteTransportPreference.automatic, cellularRelay: false);

RemoteNetworkRoute remoteNetworkRoute(List<ConnectivityResult> interfaces) {
  if (interfaces.contains(ConnectivityResult.wifi) || interfaces.contains(ConnectivityResult.ethernet)) {
    return RemoteNetworkRoute.local;
  }
  if (interfaces.contains(ConnectivityResult.mobile)) {
    return RemoteNetworkRoute.remote;
  }
  return RemoteNetworkRoute.unknown;
}

/// A phone providing a hotspot can report only its cellular uplink. Keep
/// LAN eligible in the same direct ICE attempt. The changed order still
/// distinguishes cellular from Wi-Fi for the failed-path cooldown.
List<remote.RemoteTransportMode> transportsForRemoteRoute(
  RemoteNetworkRoute route, {
  RemoteTransportPolicy policy = automaticRemoteTransport,
}) {
  const relayOnly = [remote.RemoteTransportMode.relay];
  if (policy.cellularRelay && route == RemoteNetworkRoute.remote) return relayOnly;
  return switch (policy.mode) {
    RemoteTransportPreference.skipTurn => const [
      remote.RemoteTransportMode.lan,
      remote.RemoteTransportMode.p2p,
      remote.RemoteTransportMode.relay,
    ],
    RemoteTransportPreference.turnFirst => const [remote.RemoteTransportMode.turn, remote.RemoteTransportMode.relay],
    RemoteTransportPreference.relayOnly => relayOnly,
    RemoteTransportPreference.automatic when route == RemoteNetworkRoute.remote => const [
      remote.RemoteTransportMode.p2p,
      remote.RemoteTransportMode.lan,
      remote.RemoteTransportMode.turn,
      remote.RemoteTransportMode.relay,
    ],
    RemoteTransportPreference.automatic => remote.RemoteTransportMode.values,
  };
}

Future<RemoteNetworkRoute> resolveRemoteNetworkRoute({Future<RemoteNetworkRoute> Function()? probe}) async {
  try {
    // The account stops waiting for routing hints after 500 ms. Leave room
    // to apply the selected mode if the platform cannot identify the network.
    return await (probe?.call() ?? currentConnectivity().then(remoteNetworkRoute)).timeout(
      const Duration(milliseconds: 400),
    );
  } catch (_) {
    return RemoteNetworkRoute.unknown;
  }
}

// The computers this device is paired with (docs/design/desktop.md): who they are and where they
// were last seen, kept on this device; its own key, kept in the secret store. A computer is
// known by its public key and nothing else.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_platform.dart';
import '../remote/relay/webrtc_peer.dart';
import 'android_features.dart';
import 'hosts_state.dart';

@immutable
class PairedComputer {
  const PairedComputer({
    required this.id,
    required this.name,
    required this.key,
    this.addresses = const [],
    this.relay,
  });

  static PairedComputer? fromJson(Object? json) {
    if (json is! Map) return null;
    final name = json['name'], key = json['key'], addresses = json['addresses'], rawRelay = json['relay'];
    if (name is! String || key is! String) return null;
    String? relay;
    if (rawRelay is String && rawRelay.trim().isNotEmpty) {
      try {
        relay = normalizeGatewayRelayUrl(rawRelay);
      } on ArgumentError {
        relay = null;
      }
    }
    try {
      return PairedComputer(
        id: gatewayKeyHash(key),
        name: name,
        key: key,
        addresses: [if (addresses is List) ...addresses.whereType<String>()],
        relay: relay,
      );
    } on FormatException {
      return null;
    }
  }

  /// [gatewayKeyHash] of [key]: what the app calls it, and what the network search asks for.
  final String id;
  final String name;

  /// Its X25519 public key, base64url.
  final String key;

  /// `ip:port`, the one that worked last first.
  final List<String> addresses;

  /// Optional canonical `http(s)://...` gateway relay URL for out-of-LAN fallback.
  final String? relay;

  PairedComputer copyWith({String? name, List<String>? addresses, String? relay, bool clearRelay = false}) =>
      PairedComputer(
        id: id,
        name: name ?? this.name,
        key: key,
        addresses: addresses ?? this.addresses,
        relay: clearRelay ? null : relay ?? this.relay,
      );

  GatewayTarget get target => GatewayTarget(key: key, addresses: addresses, relay: relay);

  Map<String, Object?> toJson() => {
    'name': name,
    'key': key,
    'addresses': addresses,
    if (relay != null && relay!.isNotEmpty) 'relay': relay,
  };
}

@immutable
class ComputersState {
  const ComputersState({this.computers = const [], this.loaded = false, this.relayRevisions = const {}});

  final List<PairedComputer> computers;
  final bool loaded;

  /// Monotonic per-computer revision bumped whenever its relay URL or token changes,
  /// so active links rebuild and dial with updated credentials.
  final Map<String, int> relayRevisions;

  int relayRevision(String id) => relayRevisions[id] ?? 0;

  PairedComputer? byId(String id) {
    for (final each in computers) {
      if (each.id == id) return each;
    }
    return null;
  }
}

/// This device as a computer knows it: tests give fixed values.
final gatewayDeviceProvider = Provider<({String name, String platform})>((ref) {
  String name;
  try {
    // A Mac's name for itself ends in `.local`.
    name = Platform.localHostname.replaceFirst(RegExp(r'\.local$', caseSensitive: false), '');
  } on Object {
    name = '';
  }
  return (name: name.isEmpty ? 'DSH Go' : name, platform: appOperatingSystem);
});

typedef GatewayDialerFactory = GatewayDialer Function(
  GatewayIdentity identity,
  ({String name, String platform}) device,
);

/// Builds the dialer; tests swap in one that reaches an in-process computer.
final gatewayDialerFactoryProvider = Provider<GatewayDialerFactory>((ref) {
  // flutter_webrtc has no HarmonyOS implementation: stay relay-only there.
  final peerConnector = ref.watch(webRtcAvailableProvider) ? flutterPeerConnector : null;
  return (identity, device) => GatewayDialer(
    identity: identity,
    name: device.name,
    platform: device.platform,
    peerConnector: peerConnector,
  );
});

class ComputersController extends Notifier<ComputersState> {
  static const prefsKey = 'paired_computers';
  static const _privateKey = 'gateway.private';
  static const _publicKey = 'gateway.public';
  static String relayTokenKey(String id) => 'gateway.relayToken.$id';

  Future<void>? _loadAttempt;
  Future<void> _writeQueue = Future.value();
  GatewayIdentity? _identity;

  @override
  ComputersState build() {
    _loadAttempt = _load();
    return const ComputersState();
  }

  Future<void> get ready => _loadAttempt ??= _load();

  Future<void> _load() async {
    final owner = ref;
    var computers = const <PairedComputer>[];
    try {
      final raw = (await SharedPreferences.getInstance()).getString(prefsKey);
      final list = raw == null ? null : jsonDecode(raw);
      if (list is List) computers = list.map(PairedComputer.fromJson).whereType<PairedComputer>().toList();
    } catch (_) {
      // Nothing readable: as if none was paired.
    }
    if (owner.mounted) {
      state = ComputersState(computers: computers, loaded: true, relayRevisions: state.relayRevisions);
    }
  }

  // Keep each list change and its token writes on the same queue. In particular,
  // a slow deletion must finish before a new pairing can store its own token.
  Future<void> _mutate(Future<void> Function(List<PairedComputer> current) apply) {
    final op = _writeQueue.then((_) async {
      await ready;
      if (ref.mounted) await apply(state.computers);
    });
    _writeQueue = op.catchError((Object _) {});
    return op;
  }

  Future<void> _persist(
    List<PairedComputer> computers, {
    String? bumpRelayRevisionId,
    String? removeRelayRevisionId,
  }) async {
    final saved = await (await SharedPreferences.getInstance()).setString(
      prefsKey,
      jsonEncode([for (final each in computers) each.toJson()]),
    );
    if (!saved) throw StateError('could not save paired computers');
    if (!ref.mounted) return;
    final revisions = {...state.relayRevisions};
    if (bumpRelayRevisionId != null) {
      revisions[bumpRelayRevisionId] = state.relayRevision(bumpRelayRevisionId) + 1;
    }
    if (removeRelayRevisionId != null) revisions.remove(removeRelayRevisionId);
    state = ComputersState(
      computers: List.unmodifiable(computers),
      loaded: true,
      relayRevisions: Map.unmodifiable(revisions),
    );
  }

  /// This device's key; made the first time it is asked for.
  Future<GatewayIdentity> identity() async {
    if (_identity case final known?) return known;
    final secrets = ref.read(secretStoreProvider);
    final private = await secrets.read(_privateKey), public = await secrets.read(_publicKey);
    final GatewayIdentity identity;
    if (private != null && public != null) {
      identity = GatewayIdentity(privateKey: private, publicKey: public);
    } else {
      identity = GatewayIdentity.generate();
      await secrets.write(_privateKey, identity.privateKey);
      await secrets.write(_publicKey, identity.publicKey);
    }
    return _identity = identity;
  }

  Future<GatewayDialer> _dialer() async =>
      ref.read(gatewayDialerFactoryProvider)(await identity(), ref.read(gatewayDeviceProvider));

  /// Pairs with the computer [link] came from and keeps it. Throws [GatewayException].
  Future<PairedComputer> pair(GatewayPairLink link, {String? relayToken}) async {
    await ready;
    final trimmedToken = relayToken?.trim();
    final effectiveToken = trimmedToken != null && trimmedToken.isNotEmpty ? trimmedToken : null;
    final dialer = await _dialer();
    String? used;
    final session = await dialer.dial(
      GatewayTarget(key: link.key, addresses: link.addresses, relay: link.relay, relayToken: effectiveToken),
      pair: link.secret,
      onAddress: (address) => used = address,
    );
    final name = session.host.name.isNotEmpty ? session.host.name : link.name;
    await session.close();
    final id = gatewayKeyHash(link.key);
    final computer = PairedComputer(
      id: id,
      name: name.isEmpty ? (used ?? link.relay ?? id) : name,
      key: link.key,
      addresses: [
        ?used,
        for (final each in link.addresses)
          if (each != used) each,
      ],
      relay: link.relay,
    );
    await _mutate((computers) async {
      final previous = state.byId(id);
      final secrets = ref.read(secretStoreProvider);
      final prevTokenRaw = previous == null ? null : await secrets.read(relayTokenKey(id));
      final prevToken = prevTokenRaw != null && prevTokenRaw.isNotEmpty ? prevTokenRaw : null;
      String? nextToken = prevToken;
      if (link.relay != null && effectiveToken != null) {
        await secrets.write(relayTokenKey(id), effectiveToken);
        nextToken = effectiveToken;
      } else if (link.relay == null || previous?.relay != link.relay) {
        await secrets.delete(relayTokenKey(id));
        nextToken = null;
      }
      final relayOrTokenChanged = previous != null && (previous.relay != link.relay || nextToken != prevToken);
      await _persist([
        for (final each in computers)
          if (each.id != id) each,
        computer,
      ], bumpRelayRevisionId: relayOrTokenChanged ? id : null);
    });
    return computer;
  }

  /// A session with [computer]; the address that worked goes first the next time.
  Future<GatewaySession> dial(PairedComputer computer) async {
    final savedToken = computer.relay == null
        ? null
        : await ref.read(secretStoreProvider).read(relayTokenKey(computer.id));
    final relayToken = savedToken != null && savedToken.isNotEmpty ? savedToken : null;
    String? used;
    final session = await (await _dialer()).dial(
      GatewayTarget(key: computer.key, addresses: computer.addresses, relay: computer.relay, relayToken: relayToken),
      onAddress: (address) => used = address,
    );
    if (used != null && ref.mounted) _seenAt(computer.id, used!).ignore();
    return session;
  }

  Future<GatewaySession?> upgradeToLan(PairedComputer computer, GatewaySession session) async =>
      (await _dialer()).tryUpgradeToLan(
        session,
        GatewayTarget(key: computer.key, addresses: computer.addresses),
        onAddress: (address) {
          if (ref.mounted) _seenAt(computer.id, address).ignore();
        },
      );

  /// Attempts an encrypted in-band WebRTC P2P upgrade for an active relay [session] with [computer].
  /// Returns `null` when WebRTC is unavailable or negotiation fails, leaving [session] untouched.
  Future<GatewaySession?> upgradeToP2p(PairedComputer computer, GatewaySession session) async =>
      (await _dialer()).tryUpgradeToP2p(session, hostKey: computer.key);

  Future<void> _seenAt(String id, String address) => _mutate((computers) async {
    final computer = state.byId(id);
    if (computer == null || computer.addresses.firstOrNull == address) return;
    await _persist([
      for (final each in computers)
        if (each.id == id) each.copyWith(addresses: [address, ...each.addresses.where((a) => a != address)]) else each,
    ]);
  });

  Future<bool> hasRelayToken(String id) async {
    final token = await ref.read(secretStoreProvider).read(relayTokenKey(id));
    return token != null && token.isNotEmpty;
  }

  /// Updates a paired computer's self-hosted relay URL and/or auth token.
  ///
  /// Throws [ArgumentError] when a non-empty [relay] URL is invalid. Clearing
  /// the relay or changing to another URL without a new [relayToken] deletes
  /// any previously saved token so credentials are never sent to a different server.
  Future<void> updateRelay(
    String id, {
    String? relay,
    bool clearRelay = false,
    String? relayToken,
    bool clearToken = false,
  }) async {
    String? normalized;
    if (!clearRelay && relay != null) {
      final trimmed = relay.trim();
      if (trimmed.isNotEmpty) normalized = normalizeGatewayRelayUrl(trimmed);
    }
    await _mutate((computers) async {
      final existing = state.byId(id);
      if (existing == null) return;

      final nextRelay = clearRelay ? null : (normalized ?? existing.relay);
      final relayChanged = nextRelay != existing.relay;
      final trimmedToken = relayToken?.trim();
      final newToken = trimmedToken != null && trimmedToken.isNotEmpty ? trimmedToken : null;

      final secrets = ref.read(secretStoreProvider);
      final prevTokenRaw = await secrets.read(relayTokenKey(id));
      final prevToken = prevTokenRaw != null && prevTokenRaw.isNotEmpty ? prevTokenRaw : null;
      String? effectiveNextToken = prevToken;
      if (clearRelay || nextRelay == null) {
        await secrets.delete(relayTokenKey(id));
        effectiveNextToken = null;
      } else if (newToken != null) {
        await secrets.write(relayTokenKey(id), newToken);
        effectiveNextToken = newToken;
      } else if (clearToken || relayChanged) {
        await secrets.delete(relayTokenKey(id));
        effectiveNextToken = null;
      }
      final shouldBump = relayChanged || newToken != null || effectiveNextToken != prevToken;

      await _persist([
        for (final each in computers)
          if (each.id == id) each.copyWith(relay: nextRelay, clearRelay: clearRelay) else each,
      ], bumpRelayRevisionId: shouldBump ? id : null);
    });
  }

  Future<void> rename(String id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    await _mutate(
      (computers) => _persist([
        for (final each in computers)
          if (each.id == id) each.copyWith(name: trimmed) else each,
      ]),
    );
  }

  Future<void> remove(String id) => _mutate((computers) async {
    final secrets = ref.read(secretStoreProvider);
    await _persist([...computers.where((each) => each.id != id)], removeRelayRevisionId: id);
    if (ref.mounted) {
      await ref.read(activeHostProvider.notifier).forget((host) => host == HostRef.computer(id));
    }
    await secrets.delete(relayTokenKey(id));
  });
}

final computersProvider = NotifierProvider<ComputersController, ComputersState>(ComputersController.new);

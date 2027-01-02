// How the app gets to the agent host of a computer (docs/design/desktop.md): straight to its
// loopback on this computer, or through its gateway on a paired one. Past this the two are the
// same HTTP and WebSocket interface.

import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart';

import '../link_status.dart' show RelayPath;
import '../ssh/local_forward.dart';
import '../ssh/ssh_transport.dart' show TunnelChannel;

/// Where the host answers, for the app: an address on this device, and the token it asks for.
class AgentsAddress {
  const AgentsAddress({required this.uri, required this.token});

  final Uri uri;
  final String token;

  /// A connection of its own: closing it closes nothing else.
  DshConnection connect() => DshConnection(
    uri,
    cookie: DshCookie(name: 'dsh-go-agents-auth', value: token, authority: '${uri.host}:${uri.port}'),
  );
}

abstract interface class ComputerRoad {
  /// Told when the way is gone while the link is up (a gateway session that ended).
  set onBroken(void Function(GatewayException reason)? listener);

  /// One attempt at the way to the host: [GatewayException] when the computer cannot be reached.
  Future<AgentsAddress> connectAgents();

  /// Where the DSH of that computer, at [port] on its loopback, answers on this device.
  Future<Uri> dshAddress(int port);

  /// Cuts what runs over the way to the host now, so its readers notice and try again.
  void dropAgents();

  /// Cuts what runs over the way to DSH now, leaving the agent host untouched.
  void dropDsh();

  /// Called once the link has finished initial setup (agent ping, DSH probe/start, login)
  /// and entered `connected`, so background transport upgrades never drop in-flight setup calls.
  void onConnected() {}

  Future<void> close();
}

/// This computer: its host is on the loopback, [place] reads where.
class LoopbackRoad implements ComputerRoad {
  LoopbackRoad(this._place);

  final Future<AgentHostPlace> Function() _place;

  @override
  set onBroken(void Function(GatewayException reason)? listener) {}

  @override
  Future<AgentsAddress> connectAgents() async {
    final place = await _place();
    return AgentsAddress(uri: _loopback(place.port), token: place.token);
  }

  @override
  Future<Uri> dshAddress(int port) async => _loopback(port);

  @override
  void dropAgents() {}

  @override
  void dropDsh() {}

  @override
  void onConnected() {}

  @override
  Future<void> close() async {}

  static Uri _loopback(int port) => Uri(scheme: 'http', host: '127.0.0.1', port: port);
}

/// A paired computer: a gateway session, and a local port for each service that ends in a stream
/// of it. The ports outlive sessions, so what is built on them stays across a reconnect.
class GatewayRoad implements ComputerRoad {
  GatewayRoad(this._dial, {this.upgradeToLan, this.upgradeToP2p, this.onPath});

  final Future<GatewaySession> Function() _dial;

  final Future<GatewaySession?> Function(GatewaySession relaySession)? upgradeToLan;

  /// Optional in-band WebRTC P2P upgrade launched in the background after a relay session opens.
  final Future<GatewaySession?> Function(GatewaySession relaySession)? upgradeToP2p;

  /// Notified with the initial path (when known) and after switching transport.
  final void Function(GatewayPath path)? onPath;

  /// Lets the link retire relay keep-alives synchronously before announcing the new path.
  void Function()? onHandover;
  void Function()? onPathMeasured;

  @override
  void Function(GatewayException reason)? onBroken;

  GatewaySession? _session;
  GatewayPath? _path;
  GatewaySession? _pendingUpgrade;
  GatewaySession? _upgradingFrom;
  Future<void>? _p2pUpgrade;
  GatewayException? _deferredBreak;
  Completer<GatewaySession> _ready = Completer<GatewaySession>();
  LocalForwarder? _agents, _dsh;
  bool _closed = false;

  /// Current transport path for the active gateway session, when known.
  GatewayPath? get currentPath => _path;

  RelayPath? _observedPath;
  RelayPath? get observedPath => _session?.closed == false ? _observedPath : null;

  /// The host can close its old relay before the upgrade finishes locally.
  /// A closed session's outcome belongs to [_ended], not its pending probes.
  bool isProbeCurrent(GatewayPath? path) => _path == path && _session?.closed == false;

  @override
  Future<AgentsAddress> connectAgents() async {
    final session = await _dial();
    if (_closed) {
      await session.close();
      throw const GatewayException('closed');
    }
    _session = session;
    _path = session.initialPath;
    _pendingUpgrade = null;
    _upgradingFrom = null;
    _p2pUpgrade = null;
    _deferredBreak = null;
    if (_path case final path?) onPath?.call(path);
    if (!_ready.isCompleted) _ready.complete(session);
    _watchSession(session);
    final forwarder = _agents ??= await LocalForwarder.bind(() => _open('agents'));
    if (_closed || !identical(_session, session) || session.closed) {
      throw const GatewayException('closed');
    }
    final canUpgrade =
        upgradeToP2p != null &&
        session.host.supportsP2p &&
        session.initialPath != GatewayPath.lan &&
        session.initialPath != GatewayPath.p2p;
    if (canUpgrade) {
      _pendingUpgrade = session;
    }
    return AgentsAddress(
      uri: Uri(scheme: 'http', host: '127.0.0.1', port: forwarder.port),
      token: session.host.token,
    );
  }

  @override
  void onConnected() {
    final session = _pendingUpgrade;
    if (session == null) return;
    _pendingUpgrade = null;
    if (_closed || !identical(_session, session) || session.closed) return;
    _p2pUpgrade = _performUpgrade(session, GatewayPath.p2p, upgradeToP2p!);
  }

  @override
  Future<Uri> dshAddress(int port) async {
    final forwarder = _dsh ??= await LocalForwarder.bind(() => _open('dsh'));
    return Uri(scheme: 'http', host: '127.0.0.1', port: forwarder.port);
  }

  void _watchSession(GatewaySession session) {
    _observedPath = switch (_path) {
      GatewayPath.lan => RelayPath.lan,
      GatewayPath.relay => RelayPath.relay,
      GatewayPath.p2p || null => null,
    };
    if (session.icePath case final observation?) {
      unawaited(
        observation.then((mode) {
          if (!identical(_session, session) || session.closed || mode == null) return;
          _observedPath = switch (mode) {
            RemoteTransportMode.lan => RelayPath.lan,
            RemoteTransportMode.p2p => RelayPath.p2p,
            RemoteTransportMode.turn => RelayPath.turn,
            RemoteTransportMode.relay => RelayPath.relay,
          };
          onPathMeasured?.call();
        }),
      );
    }
    unawaited(
      session.done.then(
        (_) => _ended(session, const GatewayException('closed')),
        onError: (Object error) =>
            _ended(session, error is GatewayException ? error : GatewayException('closed', '$error')),
      ),
    );
  }

  /// A foreground or network change may put this computer back on the LAN.
  /// Let initial P2P negotiation finish first: the host keeps only one session.
  Future<void> recheckLan() async {
    final upgrade = upgradeToLan;
    final session = _session;
    if (upgrade == null || session == null || _path != GatewayPath.relay) return;
    if (_p2pUpgrade case final pending?) await pending;
    if (!identical(_session, session) || session.closed || _upgradingFrom != null) return;
    await _performUpgrade(session, GatewayPath.lan, upgrade);
  }

  Future<void> _performUpgrade(
    GatewaySession relaySession,
    GatewayPath destination,
    Future<GatewaySession?> Function(GatewaySession relaySession) upgrade,
  ) async {
    _upgradingFrom = relaySession;
    _deferredBreak = null;
    GatewaySession? next;
    try {
      next = await upgrade(relaySession);
    } on Object {
      // An optional path was unavailable. The relay can still carry traffic.
    }
    final deferred = identical(_upgradingFrom, relaySession) ? _deferredBreak : null;
    if (identical(_upgradingFrom, relaySession)) {
      _upgradingFrom = null;
      _p2pUpgrade = null;
      _deferredBreak = null;
    }
    if (next != null && !_closed && identical(_session, relaySession) && !next.closed) {
      _session = next;
      _path = destination;
      _watchSession(next);
      onHandover?.call();
      // Drop relay-backed forwarded sockets right after swapping so long-lived streams
      // (mux / hive) reconnect over the same local port on the new transport immediately.
      dropAgents();
      dropDsh();
      onPathMeasured?.call();
      onPath?.call(destination);
      unawaited(relaySession.close().catchError((Object _) {}));
      return;
    }
    if (next != null) {
      unawaited(next.close().catchError((Object _) {}));
    }
    if (deferred != null) {
      _finishEnded(relaySession, deferred);
    }
  }

  void _ended(GatewaySession session, GatewayException reason) {
    if (!identical(_session, session) || _closed) return;
    // The host closes the old relay wire as soon as it adopts our new session; hold the
    // break until the in-flight upgrade resolves so handover never trips onBroken.
    if (identical(_upgradingFrom, session)) {
      _deferredBreak ??= reason;
      return;
    }
    _finishEnded(session, reason);
  }

  void _finishEnded(GatewaySession session, GatewayException reason) {
    if (!identical(_session, session) || _closed) return;
    _session = null;
    _path = null;
    _pendingUpgrade = null;
    _ready = Completer<GatewaySession>();
    dropAgents();
    dropDsh();
    onBroken?.call(reason);
  }

  /// Waits (bounded) for a live session: the sockets a reader opens while it reconnects.
  Future<TunnelChannel> _open(String service) async {
    final session = _session ?? await _ready.future.timeout(const Duration(seconds: 20));
    if (session.closed) throw const GatewayException('closed');
    return GatewayTunnel(session.open(service));
  }

  @override
  void dropAgents() => _agents?.dropConnections();

  @override
  void dropDsh() => _dsh?.dropConnections();

  @override
  Future<void> close() async {
    _closed = true;
    onHandover = null;
    onPathMeasured = null;
    final session = _session;
    _session = null;
    _path = null;
    _pendingUpgrade = null;
    _upgradingFrom = null;
    _p2pUpgrade = null;
    _deferredBreak = null;
    await session?.close();
    await _agents?.close();
    await _dsh?.close();
  }
}

/// A gateway stream as the byte pipe the local forward expects.
class GatewayTunnel implements TunnelChannel {
  GatewayTunnel(this._stream);

  final GatewayStream _stream;

  @override
  Stream<Uint8List> get stream => _stream.data;

  @override
  Future<void> write(List<int> bytes) => _stream.write(bytes);

  @override
  Future<void> end() async => _stream.end();

  @override
  void destroy() => _stream.reset();
}

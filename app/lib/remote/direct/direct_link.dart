import 'dart:async';

import 'package:dsh_client/dsh_client.dart';

import '../../l10n/l10n.dart';
import '../link_status.dart';

/// Only the returned session cookie is persisted. Host responses and exception
/// strings can include the login URL, so never surface them as error details.
Future<DshCookie> directLogin(Uri url, String token) async {
  final connection = DshConnection(url);
  try {
    return await connection.login(token);
  } catch (error) {
    throw directLinkError(error);
  } finally {
    connection.close();
  }
}

HostLinkError directLinkError(Object error) {
  if (error is DshHttpException) {
    return HostLinkError(
      HostLinkErrorKind.loginFailed,
      appL10n.stateEngineHttpRejected(error.statusCode),
      retryable: error.statusCode >= 500,
    );
  }
  if (error is HostLinkError) return error;
  return HostLinkError(HostLinkErrorKind.unreachable, appL10n.remoteErrHostUnreachable, retryable: true);
}

/// The HTTP carrier already has a heartbeat, reconnects with backoff and
/// restores multiplexed streams. Follow its state without a second retry loop.
class DirectHostLink implements HostLink {
  DirectHostLink(this._connect, {required Stream<void> kicks}) {
    _kicks = kicks.listen((_) => kick());
  }

  final Future<DshClient> Function() _connect;
  late final StreamSubscription<void> _kicks;
  final _statuses = StreamController<HostLinkStatus>.broadcast();
  final _clients = StreamController<DshClient>.broadcast();
  StreamSubscription<DshConnectionState>? _states;
  HostLinkStatus _status = HostLinkStatus.idle;
  DshClient? _client;
  Future<DshClient>? _opening;
  bool _closed = false;

  @override
  HostLinkStatus get status => _status;
  @override
  Stream<HostLinkStatus> get statuses => _statuses.stream;
  @override
  Stream<DshClient> get clients => _clients.stream;
  @override
  DshClient? get currentClient => status.isConnected ? _client : null;

  void _emit(HostLinkStatus next) {
    if (_closed) return;
    _status = next;
    _statuses.add(next);
  }

  void _follow(DshConnectionState state) {
    switch (state) {
      case DshConnectionState.connected:
        _emit(const HostLinkStatus(HostLinkPhase.connected));
      case DshConnectionState.connecting || DshConnectionState.reconnecting:
        _emit(const HostLinkStatus(HostLinkPhase.reconnecting));
      case DshConnectionState.unauthorized:
        _emit(HostLinkStatus(HostLinkPhase.failed, error: directSessionExpired()));
      case DshConnectionState.closed || DshConnectionState.idle:
        _emit(HostLinkStatus(HostLinkPhase.failed, error: directLinkError(state)));
    }
  }

  @override
  Future<DshClient> open() {
    if (_closed) return Future.error(StateError('link closed'));
    if (_client case final client? when status.phase != HostLinkPhase.failed) return Future.value(client);
    return _opening ??= _open().whenComplete(() => _opening = null);
  }

  Future<DshClient> _open() async {
    _emit(const HostLinkStatus(HostLinkPhase.connecting, step: HostLinkStep.connect));
    try {
      await _states?.cancel();
      await _client?.close();
      _client = null;
      if (_closed) throw StateError('link closed');
      final client = await _connect();
      if (_closed) {
        await client.close();
        throw StateError('link closed');
      }
      _client = client;
      _states = client.mux.states.listen(_follow);
      _follow(client.mux.state);
      return client;
    } catch (error) {
      final failure = directLinkError(error);
      _emit(HostLinkStatus(HostLinkPhase.failed, error: failure));
      throw failure;
    }
  }

  @override
  void kick() {
    if (_closed) return;
    if (status.error?.retryable ?? false) {
      retry();
    } else if (_client?.mux.waitingToRetry ?? false) {
      _client!.mux.reconnect();
    }
  }

  @override
  void retry() {
    if (_closed || _opening != null) return;
    if (status.phase == HostLinkPhase.reconnecting) {
      _client?.mux.reconnect();
    } else if (status.phase == HostLinkPhase.failed || status.phase == HostLinkPhase.idle) {
      unawaited(
        open().then((client) {
          if (!_closed) _clients.add(client);
        }, onError: (_) {}),
      );
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _status = HostLinkStatus.idle;
    await _kicks.cancel();
    await _states?.cancel();
    await _client?.close();
    await _statuses.close();
    await _clients.close();
  }
}

HostLinkError directSessionExpired() => HostLinkError(HostLinkErrorKind.loginFailed, appL10n.remoteDirectExpired);

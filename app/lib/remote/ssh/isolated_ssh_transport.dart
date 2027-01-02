import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' show Locale;

import '../../l10n/l10n.dart';
import '../link_status.dart';
import 'remote_shell.dart';
import 'ssh_transport.dart';

/// Owns one authenticated connection. Packet processing and channel windows
/// stay together off the UI isolate, including under simultaneous image loads.
/// Trust decisions, reconnects and the stable local listener stay with the UI.
class IsolatedSshTransport
    implements SshTokenFileTransport, RemoteBootstrapShell, RemotePlatformShell, SshExecTransport {
  IsolatedSshTransport._();

  final _events = ReceivePort();
  final _ready = Completer<void>();
  final _done = Completer<void>();
  final _calls = <int, Completer<Object?>>{};
  final _channels = <int, _Channel>{};
  SendPort? _commands;
  int _serial = 0;
  bool _closing = false;

  @override
  late final bool windowsHost;
  @override
  bool get isClosed => _closing;
  @override
  Future<void> get done => _done.future;

  static Future<IsolatedSshTransport> connect(SshConnectParams params, HostKeyCheck verify) async {
    final link = IsolatedSshTransport._();
    // A cancellation Future can retain the caller's entire provider graph.
    final events = link._events.sendPort;
    try {
      await Isolate.spawn(
        _serve,
        (events, _target(params), AppLocale.current),
        debugName: 'ssh',
        onExit: events,
        onError: events,
      );
    } catch (_) {
      link._events.close();
      rethrow;
    }
    link._events.listen((event) => link._receive(event, verify));
    unawaited(params.cancelled?.then<void>((_) => link.close(), onError: (Object _) {}));
    await link._ready.future;
    return link;
  }

  void _receive(Object? event, HostKeyCheck verify) {
    switch (event) {
      case (PresentedHostKey key, SendPort reply):
        if (!_closing) unawaited(_verify(verify, key, reply));
      case SendPort commands:
        _commands = commands;
        if (_closing) commands.send(null);
      case bool windows:
        if (_closing) return;
        windowsHost = windows;
        _ready.complete();
      case (int id, Object? result):
        final pending = _calls.remove(id);
        if (result is _Failure) {
          pending?.completeError(result.error);
        } else {
          pending?.complete(result);
        }
      case (int id, bool stderr, Object? data):
        _channels[id]?.receive(stderr, data);
      case (int id, int? code, String? signal):
        _channels[id]?.exited(code, signal);
      case _Failure(:final error):
        _finish(error);
      default:
        // Worker exit, including an unexpected termination during auth.
        _finish(const SshExecClosed());
    }
  }

  Future<void> _verify(HostKeyCheck verify, PresentedHostKey key, SendPort reply) async {
    try {
      reply.send(await verify(key));
    } on HostLinkError catch (error) {
      reply.send(error);
    } catch (_) {
      reply.send(false);
    }
  }

  void _finish(Object error) {
    _closing = true;
    _events.close();
    if (!_ready.isCompleted) _ready.completeError(error);
    for (final pending in _calls.values) {
      pending.completeError(error);
    }
    _calls.clear();
    for (final channel in _channels.values) {
      channel.finish();
    }
    _channels.clear();
    _done.complete();
  }

  @override
  void close() {
    if (_closing) return;
    _closing = true;
    _commands?.send(null);
  }

  Future<T> _call<T>(Object command) async {
    if (_closing) throw const SshExecClosed();
    final id = ++_serial;
    final result = _calls[id] = Completer<Object?>();
    _commands!.send((id, command));
    return await result.future as T;
  }

  @override
  Future<void> ping({Duration timeout = const Duration(seconds: 10)}) => _call(('ping', timeout));

  @override
  Future<String> readTokenFile(String path) => _call(('read', path));

  @override
  Future<RemoteExecResult> run(String script, {Duration timeout = const Duration(seconds: 30)}) =>
      _call(('run', script, timeout));

  @override
  Future<RemoteExecResult> runBootstrap(String script, {required Duration timeout, bool login = true}) =>
      _call(('bootstrap', script, timeout, login));

  @override
  Future<TunnelChannel> openTunnel(String host, int port) => _open(('tunnel', host, port));

  @override
  Future<SshExecChannel> execute(String command, {Duration timeout = const Duration(seconds: 30)}) =>
      _open(('exec', command, timeout));

  Future<_Channel> _open(Object request) async {
    final id = ++_serial;
    final channel = _channels[id] = _Channel(this, id);
    try {
      await _call<void>((id, request));
      return channel;
    } catch (_) {
      _channels.remove(id);
      rethrow;
    }
  }
}

class _Failure {
  const _Failure(this.error);
  final Object error;
}

class _Channel implements TunnelChannel, SshExecChannel {
  _Channel(this.link, this.id);
  final IsolatedSshTransport link;
  final int id;
  final _done = Completer<void>();
  late final _out = _output(false);
  late final _err = _output(true);
  bool _closed = false;

  @override
  int? exitCode;
  @override
  String? exitSignal;
  @override
  Future<void> get done => _done.future;
  @override
  Stream<Uint8List> get stdout => _out.stream;
  @override
  Stream<Uint8List> get stderr => _err.stream;
  @override
  Stream<Uint8List> get stream => stdout;

  StreamController<Uint8List> _output(bool stderr) {
    void flow(String change) {
      if (!_closed && !link.isClosed) link._commands!.send((id, stderr, change));
    }

    return StreamController<Uint8List>(
      onListen: () => flow('listen'),
      onPause: () => flow('pause'),
      onResume: () => flow('resume'),
      onCancel: () => flow('cancel'),
    );
  }

  void receive(bool stderr, Object? data) {
    final sink = stderr ? _err : _out;
    switch (data) {
      case TransferableTypedData bytes:
        sink.add(bytes.materialize().asUint8List());
      case _Failure(:final error):
        sink.addError(error);
      case null:
        unawaited(sink.close());
    }
  }

  void exited(int? code, String? signal) {
    exitCode = code;
    exitSignal = signal;
    _done.complete();
  }

  @override
  Future<void> write(List<int> bytes) {
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    return link._call((id, TransferableTypedData.fromList([data])));
  }

  @override
  Future<void> end() => link._call((id, 'eof'));
  @override
  Future<void> endStdin() => end();
  @override
  void destroy() => unawaited(close().catchError((Object _) {}));

  @override
  Future<void> close() async {
    if (_closed) return done;
    _closed = true;
    try {
      if (!link.isClosed) await link._call<void>((id, 'close'));
    } finally {
      link._channels.remove(id);
      finish();
    }
  }

  void finish() {
    _closed = true;
    if (!_out.isClosed) unawaited(_out.close());
    if (!_err.isClosed) unawaited(_err.close());
    if (!_done.isCompleted) _done.complete();
  }
}

SshConnectParams _target(SshConnectParams params, [Future<void>? cancelled]) => SshConnectParams(
  host: params.host,
  port: params.port,
  username: params.username,
  auth: params.auth,
  secrets: params.secrets,
  compression: params.compression,
  connectTimeout: params.connectTimeout,
  cancelled: cancelled,
);

Future<void> _serve((SendPort, SshConnectParams, Locale) request) async {
  final (events, params, locale) = request;
  AppLocale.use(locale);
  // Killing an isolate alone can leave the half-open socket waiting for GC.
  // Publish the cancellation path before opening the socket.
  final cancelled = Completer<void>();
  final commands = ReceivePort();
  final inbox = commands.listen((_) => cancelled.complete());
  events.send(commands.sendPort);
  Future<bool> verify(PresentedHostKey key) async {
    final verdict = ReceivePort();
    events.send((key, verdict.sendPort));
    try {
      final answer = await Future.any<Object?>([verdict.first, cancelled.future]);
      if (answer is HostLinkError) throw answer;
      return answer == true;
    } finally {
      verdict.close();
    }
  }

  try {
    final ssh = await DartSshTransport.connect(_target(params, cancelled.future), verify) as DartSshTransport;
    inbox.onData(_Server(ssh, events).accept);
    events.send(ssh.windowsHost);
    await ssh.done;
  } catch (error) {
    events.send(_Failure(error));
  } finally {
    commands.close();
  }
}

class _Server {
  _Server(this.ssh, this.events);
  final DartSshTransport ssh;
  final SendPort events;
  final _channels = <int, Object>{};
  final _readers = <(int, bool), StreamSubscription<Uint8List>>{};

  // Do not await unrelated commands in the inbox. A tunnel waiting for
  // remote window credit must not block a different channel or a close.
  void accept(Object? message) {
    switch (message) {
      case null:
        ssh.close();
      case (int id, bool stderr, String change):
        _flow(id, stderr, change);
      case (int id, Object command):
        unawaited(_reply(id, command));
    }
  }

  Future<void> _reply(int id, Object command) async {
    try {
      final value = await _handle(command);
      events.send((id, value));
    } catch (error) {
      events.send((id, _Failure(error)));
    }
  }

  Future<Object?> _handle(Object command) async {
    switch (command) {
      case ('ping', Duration timeout):
        await ssh.ping(timeout: timeout);
      case ('read', String path):
        return ssh.readTokenFile(path);
      case ('run', String script, Duration timeout):
        return ssh.run(script, timeout: timeout);
      case ('bootstrap', String script, Duration timeout, bool login):
        return ssh.runBootstrap(script, timeout: timeout, login: login);
      case (int id, ('tunnel', String host, int port)):
        _channels[id] = await ssh.openTunnel(host, port);
      case (int id, ('exec', String script, Duration timeout)):
        final channel = await ssh.execute(script, timeout: timeout);
        _channels[id] = channel;
        unawaited(
          channel.done.then<void>(
            (_) => events.send((id, channel.exitCode, channel.exitSignal)),
            onError: (Object _) => events.send((id, null, null)),
          ),
        );
      case (int id, TransferableTypedData data):
        final bytes = data.materialize().asUint8List();
        switch (_channels[id]) {
          case TunnelChannel pipe:
            await pipe.write(bytes);
          case SshExecChannel pipe:
            await pipe.write(bytes);
          default:
            throw const SshExecClosed();
        }
      case (int id, 'eof'):
        switch (_channels[id]) {
          case TunnelChannel pipe:
            await pipe.end();
          case SshExecChannel pipe:
            await pipe.endStdin();
          default:
            throw const SshExecClosed();
        }
      case (int id, 'close'):
        unawaited(_readers.remove((id, false))?.cancel());
        unawaited(_readers.remove((id, true))?.cancel());
        switch (_channels.remove(id)) {
          case TunnelChannel pipe:
            pipe.destroy();
          case SshExecChannel pipe:
            await pipe.close();
        }
    }
    return null;
  }

  void _flow(int id, bool stderr, String change) {
    final key = (id, stderr);
    switch (change) {
      case 'listen':
        final source = switch (_channels[id]) {
          TunnelChannel pipe => pipe.stream,
          SshExecChannel pipe => stderr ? pipe.stderr : pipe.stdout,
          _ => null,
        };
        if (source == null) return;
        _readers[key] = source.listen(
          (data) => events.send((id, stderr, TransferableTypedData.fromList([data]))),
          onError: (Object error) => events.send((id, stderr, _Failure(error))),
          onDone: () {
            _readers.remove(key);
            events.send((id, stderr, null));
          },
        );
      case 'pause':
        _readers[key]?.pause();
      case 'resume':
        _readers[key]?.resume();
      case 'cancel':
        unawaited(_readers.remove(key)?.cancel());
    }
  }
}

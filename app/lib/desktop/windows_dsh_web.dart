// The Windows runner owns the WebView2 window. Reuse only the engine's
// existing authenticated HTTP session; never pass a launch URL to the shell.
import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/android_features.dart';
import '../state/hosts_state.dart';
import '../state/read_list_identity.dart';
import '../state/web_target.dart';
import 'runner_channel.dart';

/// Kept alive across taps. Revoking the live connection closes the native
/// window even if the plugin sheet that launched it has already gone away.
final windowsDshWebProvider = Provider<WindowsDshWeb?>((ref) {
  if (ref.watch(operatingSystemProvider) != 'windows' || !ref.watch(activeHostProvider).isThisComputer) return null;
  final host = ref.watch(readListLiveConnectionProvider);
  if (host == null || !host.isThisComputer || !host.hasDsh) return null;
  final carrier = host.client.carrier;
  if (carrier is! DshHttpCarrier) return null;
  final http = carrier.connection;
  final uri = http.baseUri;
  if (uri.scheme != 'http' || uri.host != '127.0.0.1' || uri.authority != http.authority || uri.path.isNotEmpty) {
    return null;
  }
  final window = WindowsDshWeb._(http, ref.container);
  ref.onDispose(window._close);
  return window;
});

class WindowsDshWeb {
  WindowsDshWeb._(this._http, this._container);
  final DshConnection _http;
  final ProviderContainer _container;
  ProviderSubscription<WindowsDshWeb?>? _watch;
  bool _disposed = false;
  DshCookie? _openedWith;
  int _latest = 0;
  bool get isDisposed => _disposed;

  /// Null means a newer open superseded this one. Its result owns the UI.
  Future<bool?> open(DshWebTarget target) async {
    if (_disposed) return false;
    final request = ++_latest;
    // Unlike a Flutter page the native window outlives the last listener.
    // Keep watching host and mux changes until this session is retired.
    _watch ??= _container.listen(windowsDshWebProvider, (_, _) {});
    try {
      final bridge = target.isHome ? '' : await rootBundle.loadString('assets/web/dsh_web_open.js', cache: false);
      if (_disposed) return false;
      if (request != _latest) return null;
      final cookie = _http.cookie;
      if (cookie == null || cookie.authority != _http.authority || cookie.isExpiredAt(DateTime.now())) {
        _closeWindow();
        return false;
      }
      // Re-login can mint a new cookie on the same engine and port. The
      // runner reuses loaded windows, so retire the old one before opening.
      if (!identical(cookie, _openedWith)) _closeWindow();
      _openedWith = cookie;
      final ok = await runnerChannel.invokeMethod<bool>('openDshWeb', {
        'port': _http.baseUri.port,
        'cookieName': cookie.name,
        'cookieValue': cookie.value,
        'bridge': bridge,
        'target': target.isHome ? '' : target.openScript,
      });
      return request == _latest ? ok == true : null;
    } on PlatformException {
      return request == _latest ? false : null;
    } on MissingPluginException {
      return false;
    }
  }

  void _close() {
    _disposed = true;
    _watch?.close();
    _closeWindow();
  }

  void _closeWindow() {
    if (_openedWith == null) return;
    _openedWith = null;
    unawaited(runnerChannel.invokeMethod<void>('closeDshWeb').catchError((_) {}));
  }
}

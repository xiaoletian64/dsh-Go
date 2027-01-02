import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dsh_app/remote/network_watch.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _Monitor implements Connectivity {
  _Monitor({this.unavailable = false});

  final bool unavailable;
  late final changes = StreamController<List<ConnectivityResult>>.broadcast(
    onListen: () async {
      if (unavailable) throw const SocketException('system bus unavailable');
    },
  );

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged => changes.stream;

  @override
  Future<List<ConnectivityResult>> checkConnectivity() {
    if (!unavailable) return Future.value([ConnectivityResult.ethernet]);
    // The Linux plugin connects its signal listener separately from the
    // outstanding query. Only the listener reports a missing bus.
    scheduleMicrotask(() => throw const SocketException('system bus unavailable'));
    return Completer<List<ConnectivityResult>>().future;
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  test('a failed Linux bus connection finishes the pending query', () async {
    await expectLater(currentConnectivity(monitor: _Monitor(unavailable: true)), throwsA(isA<SocketException>()));
    expect(await currentConnectivity(monitor: _Monitor()), [ConnectivityResult.ethernet]);
  }, skip: !Platform.isLinux);

  test('async NetworkManager startup failure still leaves foreground retries', () async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final monitor = _Monitor(unavailable: true);
    var kicks = 0;
    final sub = networkKicks(monitor: monitor).listen((_) => kicks++);
    await Future<void>.delayed(Duration.zero);
    expect(kicks, 0);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await Future<void>.delayed(Duration.zero);
    expect(kicks, 1);
    await sub.cancel();
    expect(monitor.changes.hasListener, isFalse);
    await monitor.changes.close();
  });

  test('initial and offline events stay silent, reconnection wakes both listeners', () async {
    final monitor = _Monitor();
    final watch = networkKicks(monitor: monitor);
    var kicks = 0;
    final a = watch.listen((_) => kicks++);
    final b = watch.listen((_) => kicks++);
    monitor.changes.add([ConnectivityResult.wifi]);
    monitor.changes.add([ConnectivityResult.none]);
    await Future<void>.delayed(Duration.zero);
    expect(kicks, 0);
    monitor.changes.add([ConnectivityResult.ethernet]);
    await Future<void>.delayed(Duration.zero);
    expect(kicks, 2);
    await a.cancel();
    monitor.changes.add([ConnectivityResult.wifi]);
    await Future<void>.delayed(Duration.zero);
    expect(kicks, 3);
    await b.cancel();
    await monitor.changes.close();
  });
}

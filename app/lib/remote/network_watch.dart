import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';

/// On Linux the NetworkManager plugin starts a D-Bus signal listener before
/// it queries the interfaces. A missing bus can fail that listener out of band
/// and leave the query pending. Return that failure to the caller as usual.
Future<List<ConnectivityResult>> currentConnectivity({Connectivity? monitor}) {
  final source = monitor ?? Connectivity();
  if (!Platform.isLinux) return source.checkConnectivity();

  final result = Completer<List<ConnectivityResult>>();
  runZonedGuarded(
    () async {
      final interfaces = await source.checkConnectivity();
      if (!result.isCompleted) result.complete(interfaces);
    },
    (error, stack) {
      if (!result.isCompleted) result.completeError(error, stack);
    },
  );
  return result.future;
}

/// Moments worth re-checking remote links: the network changed (Wi-Fi ↔
/// cellular, VPN up/down) or the app came back to the foreground, where
/// Android may have frozen sockets for a while.
///
/// Emits nothing for the initial connectivity state.
Stream<void> networkKicks({Connectivity? monitor}) {
  late final StreamController<void> controller;
  StreamSubscription<List<ConnectivityResult>>? connectivity;
  AppLifecycleListener? lifecycle;
  List<ConnectivityResult>? last;

  controller = StreamController<void>.broadcast(
    onListen: () {
      // The Linux plugin can also throw from its async onListen instead of
      // sending a stream error. Keep foreground retries available either way.
      runZonedGuarded(
        () {
          connectivity = (monitor ?? Connectivity()).onConnectivityChanged.listen((results) {
            final previous = last;
            last = results;
            if (previous == null) return;
            // Coming back online, or switching networks: either way sockets that
            // were bound to the old interface are dead.
            if (!results.contains(ConnectivityResult.none)) controller.add(null);
          }, onError: (_) {});
        },
        (error, stack) {
          if (error is! Exception) Error.throwWithStackTrace(error, stack);
        },
      );
      lifecycle = AppLifecycleListener(onResume: () => controller.add(null));
    },
    onCancel: () {
      unawaited(connectivity?.cancel());
      lifecycle?.dispose();
      connectivity = null;
      lifecycle = null;
      last = null;
    },
  );
  return controller.stream;
}

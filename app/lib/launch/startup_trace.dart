// How far the app has got on its way to its first page, on iOS. A step that hangs before runApp
// would otherwise leave the launch screen up for good, and with a TestFlight build there's no
// console to read: StartupWatch (ios/Runner/LaunchChannel.swift) puts this on the screen if the
// app doesn't get there. Android and HarmonyOS share the deadline and use the app error log.

import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';

import '../app_platform.dart';
import '../diagnostics/app_error_log.dart';
import '../diagnostics/redact.dart';

abstract final class StartupTrace {
  static const _channel = MethodChannel('dsh/startup');

  /// How long one step may hold up the first frame. Each normally takes a few milliseconds.
  static const deadline = Duration(seconds: 4);

  @visibleForTesting
  static Duration limit = deadline;

  static bool get _on => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  static bool _over = false;
  static String? _last;

  static void mark(String stage) {
    if (!_on || _over || stage == _last) return;
    _last = stage;
    debugPrint('[dsh-startup] $stage');
    unawaited(_send('mark', stage));
  }

  /// An error on the way there: its first line, already redacted (diagnostics/app_error_log.dart).
  static void error(String message) {
    final line = message.split('\n').first;
    mark('error: ${line.length > 160 ? '${line.substring(0, 159)}…' : line}');
  }

  /// The first page is ready and the launch overlay has left or is playing the user's media.
  /// The watch has done its job, and nothing is noted after this.
  static void finished() {
    if (!_on || _over) return;
    _over = true;
    unawaited(_send('finished', null));
  }

  static void _failure(String message, StackTrace stack) {
    if (_on) {
      mark(message);
    } else {
      appErrorLog.record(AppErrorSource.platform, 'Startup $message', stack);
    }
  }

  /// A hung platform channel must not hold the first frame on mobile.
  /// [onLate] lets a step discard a reply that outlives the deadline.
  static Future<void> step(String name, Future<Object?> Function() run, {void Function()? onLate}) async {
    if (!_on && defaultTargetPlatform != TargetPlatform.android && appOperatingSystem != 'ohos') {
      await run();
      return;
    }
    mark('$name…');
    try {
      await run().timeout(limit);
      mark('$name ok');
    } on TimeoutException catch (_, stack) {
      onLate?.call();
      _failure('$name timed out', stack);
    } on Object catch (error, stack) {
      _failure('$name failed: ${redactDiagnostics(error.toString())}', stack);
    }
  }

  @visibleForTesting
  static void reset() {
    _over = false;
    _last = null;
  }

  static Future<void> _send(String method, String? stage) async {
    try {
      await _channel.invokeMethod<void>(method, stage);
    } on Object {
      // Only ever a note: no native side here means nothing to tell.
    }
  }
}

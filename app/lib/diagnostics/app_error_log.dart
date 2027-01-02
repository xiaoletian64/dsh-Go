import 'dart:async';
import 'dart:collection';
import 'dart:io' show FileSystemException, HttpException, SocketException;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MissingPluginException, PlatformException;

import 'diagnostics_channel.dart';
import 'redact.dart';

enum AppErrorSource { flutter, platform, session }

/// A bounded, already-redacted record from this app process. Persistent evidence
/// retains only its category and source locations, never the error body.
class AppErrorRecord {
  const AppErrorRecord({
    required this.at,
    required this.source,
    required this.message,
    required this.stack,
    this.errorType = 'OtherError',
    this.count = 1,
    this.firstAt,
  });

  final DateTime at;
  final AppErrorSource source;
  final String message;
  final String stack;
  final String errorType;
  final int count;
  final DateTime? firstAt;

  static final _location = RegExp('\\(($diagnosticLocationPattern)\\)');
  Iterable<String> get sourceLocations => _location.allMatches(stack).map((m) => m[1]!);

  Map<String, Object?> toJson() => {
    'at': at.toUtc().toIso8601String(),
    'source': source.name,
    'errorType': errorType,
    if (count > 1) 'count': count,
    if (firstAt != null) 'firstAt': firstAt!.toUtc().toIso8601String(),
    'message': message,
    'stack': stack,
  };
}

/// Records before delegating to the existing error handlers. Collection is
/// synchronous and in memory; content-free persistence is queued separately.
/// No connection/provider reads or synchronous IO happen in an error handler.
class AppErrorLog {
  AppErrorLog({DateTime Function()? clock, this._diagnostics = const DiagnosticsChannel()})
    : _clock = clock ?? DateTime.now;

  static const maxRecords = 40;
  static const maxMessageLength = 4000;
  static const maxStackLength = 8000;
  static const _maxInputLength = 16000;

  // A split-debug-info stack carries both process addresses and offsets
  // into the build's image. Only the latter can be symbolized offline.
  static final _aotFrame = RegExp(
    r'^[ \t]*#(\d+) +abs +[0-9a-fA-F]+ +virt +([0-9a-fA-F]{1,16})(?=\s|$)',
    multiLine: true,
  );

  static String _stack(StackTrace stack) {
    final text = _text(stack, maxStackLength);
    if (!text.contains(' virt ')) return text;
    final frames = _aotFrame.allMatches(text);
    if (frames.isEmpty) return text;
    return frames.map((m) => '#${m[1]} (aot:0x${m[2]!.toLowerCase()})').join('\n');
  }

  final DateTime Function() _clock;
  final DiagnosticsChannel _diagnostics;
  final ValueNotifier<int> revision = ValueNotifier(0);
  bool _notificationPending = false;
  bool _notifying = false;
  final Queue<AppErrorRecord> _records = Queue();
  bool _recording = false;

  List<AppErrorRecord> snapshot() => List.unmodifiable(_records);

  void record(AppErrorSource source, Object error, StackTrace stack) {
    // An arbitrary error's toString can itself report an error. Keep that
    // nested report out of this collector while its original handler runs.
    if (_recording) return;
    _recording = true;
    try {
      final at = _clock();
      final type = _errorType(error);
      final message = _text(error, maxMessageLength);
      final trace = _stack(stack == StackTrace.empty && error is Error ? error.stackTrace ?? stack : stack);
      final previous = _records.lastOrNull;
      final repeated =
          previous != null &&
          previous.source == source &&
          previous.errorType == type &&
          previous.message == message &&
          previous.stack == trace;
      final record = AppErrorRecord(
        at: at,
        source: source,
        errorType: type,
        message: message,
        stack: trace,
        firstAt: repeated ? previous.firstAt ?? previous.at : null,
        count: repeated ? previous.count + 1 : 1,
      );
      if (repeated) _records.removeLast();
      if (_records.length == maxRecords) _records.removeFirst();
      _records.addLast(record);
      _changed();
      if (!repeated) unawaited(_persist(record));
    } catch (_) {
      // Diagnostics must not replace the error being reported with its own.
    } finally {
      _recording = false;
    }
  }

  void _changed() {
    // Coalesce bursts; an error raised by a listener must not recursively notify.
    if (_notificationPending || _notifying) return;
    _notificationPending = true;
    scheduleMicrotask(() {
      _notificationPending = false;
      _notifying = true;
      try {
        revision.value++;
      } finally {
        _notifying = false;
      }
    });
  }

  // VM-private and obfuscated class names are not stable diagnostic categories.
  static String _errorType(Object error) => switch (error) {
    FlutterError() => 'FlutterError',
    AssertionError() => 'AssertionError',
    TypeError() => 'TypeError',
    StateError() => 'StateError',
    RangeError() => 'RangeError',
    ArgumentError() => 'ArgumentError',
    FormatException() => 'FormatException',
    TimeoutException() => 'TimeoutException',
    PlatformException() => 'PlatformException',
    MissingPluginException() => 'MissingPluginException',
    SocketException() => 'SocketException',
    HttpException() => 'HttpException',
    FileSystemException() => 'FileSystemException',
    UnsupportedError() => 'UnsupportedError',
    _ => 'OtherError',
  };

  Future<void> _persist(AppErrorRecord record) async {
    try {
      final frames = record.sourceLocations.toList();
      final stack = frames
          .where((f) => f.startsWith('package:dsh_app/'))
          .followedBy(frames.where((f) => f.startsWith('package:flutter/')))
          .followedBy(frames.where((f) => f.startsWith('aot:')))
          .take(6)
          .join('\n');
      await _diagnostics.recordAppError(source: record.source.name, errorType: record.errorType, stack: stack);
    } catch (_) {
      // Diagnostic IO must never report another app error or alter the original handler.
    }
  }

  static String _text(Object value, int limit) {
    String text;
    try {
      text = value.toString();
    } catch (_) {
      text = '<description unavailable>';
    }
    if (text.length > _maxInputLength) {
      final prefix = text.substring(0, _maxInputLength);
      final end = prefix.lastIndexOf('\n');
      // Do not retain a partial credential at the input boundary.
      text = '${end < 0 ? '' : prefix.substring(0, end + 1)}<text truncated>';
    }
    // A bounded prefix may omit a PEM block's END line. Mask even that
    // incomplete block before the shared diagnostics redactor runs.
    text = text.replaceAll(
      RegExp(r'-----BEGIN [^-\r\n]*PRIVATE KEY-----[\s\S]*?(?:-----END [^-\r\n]*PRIVATE KEY-----|$)'),
      '<private key redacted>',
    );
    // The shared redactor bounds lines before matching known key formats.
    // Omit oversized lines here so that shortening a key cannot prevent its
    // format from being recognised and leave a secret prefix in the record.
    text = text.split('\n').map((line) => line.length > maxLineLength ? '<long line omitted>' : line).join('\n');
    text = redactDiagnostics(text);
    return text.length > limit ? '${text.substring(0, limit - 1)}…' : text;
  }
}

/// Installs once, without introducing a new zone or suppressing the platform
/// embedding's fallback. Existing callback results and exceptions are kept.
class AppErrorCapture {
  AppErrorCapture(this.log);

  final AppErrorLog log;
  FlutterExceptionHandler? _previousFlutter;
  ErrorCallback? _previousPlatform;
  FlutterExceptionHandler? _flutter;
  ErrorCallback? _platform;

  void install() {
    if (_flutter != null) return;
    _previousFlutter = FlutterError.onError;
    _previousPlatform = PlatformDispatcher.instance.onError;
    _flutter = (details) {
      log.record(AppErrorSource.flutter, details.exception, details.stack ?? StackTrace.empty);
      _previousFlutter?.call(details);
    };
    _platform = (error, stack) {
      log.record(AppErrorSource.platform, error, stack);
      return _previousPlatform?.call(error, stack) ?? false;
    };
    FlutterError.onError = _flutter;
    PlatformDispatcher.instance.onError = _platform;
  }

  /// Restores only our own registrations; later integrations keep theirs.
  @visibleForTesting
  void uninstall() {
    if (_flutter == null) return;
    if (identical(FlutterError.onError, _flutter)) FlutterError.onError = _previousFlutter;
    if (identical(PlatformDispatcher.instance.onError, _platform)) {
      PlatformDispatcher.instance.onError = _previousPlatform;
    }
    _flutter = null;
    _platform = null;
  }
}

final appErrorLog = AppErrorLog();
final appErrorCapture = AppErrorCapture(appErrorLog);

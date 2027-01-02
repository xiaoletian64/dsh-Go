import 'dart:async';
import 'dart:collection';

import 'package:flutter/services.dart' show MissingPluginException, PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import '../state/settings_state.dart';
import '../state/read_list_epoch.dart';
import 'background_protection.dart';
import 'runtime_bridge.dart';

final runtimeBridgeProvider = Provider<RuntimeBridge>((ref) => RuntimeBridge());

/// [RuntimeBridge.batteryExempt]; invalidate to read it again.
final batteryExemptProvider = FutureProvider<bool?>((ref) => ref.watch(runtimeBridgeProvider).batteryExempt());

/// Re-read after native status changes and when returning from system settings.
/// Native failures must settle the pending update, not wait for automatic retries.
final backgroundProtectionProvider = FutureProvider.autoDispose<BackgroundProtection?>((ref) {
  ref.watch(localRuntimeProvider.select((s) => s.status));
  return ref.watch(runtimeBridgeProvider).backgroundProtection();
}, retry: (_, _) => null);

/// A one-off message from the runtime (e.g. "已用安全模式启动"); [seq] tells repeats apart.
class RuntimeNotice {
  const RuntimeNotice(this.seq, this.text);
  final int seq;
  final String text;

  // l10n:keep iOS EngineChannel.notice and HarmonyOS LIFECYCLE_NOTICE
  static const lifecycleRetry = '前后台状态尚未同步，本机任务可能仍在暂停或运行；正在重试。';

  /// iOS and HarmonyOS send the same message in both status and notice events.
  /// Match only their known wording and keep the original for diagnostics.
  static String? localized(String text, L10n l10n) => switch (text) {
    lifecycleRetry => l10n.engineLifecycleRetry,
    _ => null,
  };
}

/// Only match the engine's warning identifiers. Paths and exception details
/// belong in the log and must never enter a notice.
enum RuntimeStorageIssue {
  /// Old history whose original location can't be proven: it's kept as it is, not repaired.
  originUnavailable('[IOS_RELOCATION_ORIGIN_UNAVAILABLE]'),

  /// Some conversations couldn't be moved and were set aside with the reason.
  sessionIsolated('[IOS_RELOCATION_SESSION_ISOLATED]'),

  /// A single unreadable file can be skipped even when listing succeeds.
  unreadableSession('sessionPersistence: skipped unreadable session entry ');

  const RuntimeStorageIssue(this.code);

  final String code;

  bool matches(String line) =>
      line.contains(code) ||
      (this == unreadableSession &&
          line.contains('sessionPersistence: skipped session entry ') &&
          line.contains('no readable compatible header'));

  String get text => switch (this) {
    RuntimeStorageIssue.originUnavailable => appL10n.iosRelocationOriginUnavailable,
    RuntimeStorageIssue.sessionIsolated => appL10n.iosRelocationSessionIsolated,
    RuntimeStorageIssue.unreadableSession => appL10n.engineSkippedSessionFiles,
  };
}

/// What the UI needs to know about the local runtime.
class LocalRuntimeState {
  const LocalRuntimeState({
    this.status = const RuntimeStatus.unknown(),
    this.progress,
    this.loaded = false,
    this.notice,
    this._available = true,
    this.storageIssues = const {},
  });

  final RuntimeStatus status;
  final RuntimeProgressEvent? progress;

  /// False until the first status arrives from the native side.
  final bool loaded;

  /// The latest notice; shown once by `SafeModeNoticeListener`.
  final RuntimeNotice? notice;

  /// False when this build has no native runtime at all (no `dsh/runtime`
  /// handler, e.g. HarmonyOS before its engine host lands): only remote hosts.
  bool get available => _available && !status.remoteOnly;
  final bool _available;

  /// What this start of the engine reported; cleared when the next one begins.
  final Set<RuntimeStorageIssue> storageIssues;

  LocalRuntimeState copyWith({
    RuntimeStatus? status,
    RuntimeProgressEvent? progress,
    bool clearProgress = false,
    bool? loaded,
    RuntimeNotice? notice,
    bool? available,
    Set<RuntimeStorageIssue>? storageIssues,
  }) => LocalRuntimeState(
    status: status ?? this.status,
    progress: clearProgress ? null : (progress ?? this.progress),
    loaded: loaded ?? this.loaded,
    notice: notice ?? this.notice,
    available: available ?? _available,
    storageIssues: storageIssues ?? this.storageIssues,
  );
}

/// A restart acknowledgement is not a completed filesystem reset.
enum RuntimeResetOutcome { completed, pendingReopen }

enum RuntimeResetCommitState { notCommitted, unknown, committed }

class RuntimeResetFailure implements Exception {
  const RuntimeResetFailure(this.commitState, this.cause);
  final RuntimeResetCommitState commitState;
  final Object cause;
  bool get committed => commitState == RuntimeResetCommitState.committed;
  @override
  String toString() => 'RuntimeResetFailure: ${commitState.name}';
}

/// A committed or uncertain request must not be treated as a rolled-back reset.
class RuntimeResetPending extends RuntimeResetFailure {
  const RuntimeResetPending(Object cause, {RuntimeResetCommitState commitState = RuntimeResetCommitState.committed})
    : super(commitState, cause);
  Object? get reopenError => committed ? cause : null;
}

class LocalRuntimeController extends Notifier<LocalRuntimeState> {
  StreamSubscription<RuntimeEvent>? _sub;
  var _statusRevision = 0;

  /// Said once per launch of the app: the engine repeats these at every start.
  final _storageIssuesSaid = <RuntimeStorageIssue>{};
  bool _lifecycleRetryShown = false;

  RuntimeBridge get _bridge => ref.read(runtimeBridgeProvider);

  @override
  LocalRuntimeState build() {
    // Keep collecting before the log screen opens, without watching its updates.
    ref.read(localRuntimeLogsProvider);
    _sub = _bridge.events.listen(_onEvent, onError: (_) {});
    ref.onDispose(() => _sub?.cancel());
    unawaited(refreshStatus());
    return const LocalRuntimeState();
  }

  Future<void> refreshStatus() async {
    final r = ref;
    // A later query or status event retires this in-flight snapshot.
    final revision = ++_statusRevision;
    try {
      final status = await _bridge.status();
      if (!r.mounted || revision != _statusRevision) return;
      state = state.copyWith(status: status, loaded: true, clearProgress: status.phase != RuntimePhase.installing);
    } on MissingPluginException {
      if (r.mounted && revision == _statusRevision) state = state.copyWith(loaded: true, available: false);
    } catch (_) {
      if (r.mounted && revision == _statusRevision) state = state.copyWith(loaded: true);
    }
  }

  void _onEvent(RuntimeEvent event) {
    switch (event) {
      case RuntimeStatusEvent(:final status):
        if (status.phase == RuntimePhase.starting && state.storageIssues.isNotEmpty) {
          state = state.copyWith(storageIssues: const {});
        }
        _statusRevision++;
        state = state.copyWith(status: status, loaded: true, clearProgress: status.phase != RuntimePhase.installing);
      case RuntimeProgressEvent():
        state = state.copyWith(progress: event);
      case RuntimeLogsEvent(:final entries):
        for (final entry in entries) {
          for (final issue in RuntimeStorageIssue.values) {
            if (state.storageIssues.contains(issue) || !issue.matches(entry.line)) continue;
            state = state.copyWith(
              storageIssues: {...state.storageIssues, issue},
              notice: _storageIssuesSaid.add(issue) ? RuntimeNotice((state.notice?.seq ?? 0) + 1, issue.text) : null,
            );
          }
        }
      case RuntimeNoticeEvent(:final text):
        // The same retry can recur on every foreground transition. Keep the
        // live diagnostic on the engine page and announce it once per launch.
        if (text == RuntimeNotice.lifecycleRetry) {
          if (_lifecycleRetryShown) return;
          _lifecycleRetryShown = true;
        }
        state = state.copyWith(notice: RuntimeNotice((state.notice?.seq ?? 0) + 1, text));
    }
  }

  Future<void> install() {
    ref.read(readListCredentialEpochProvider.notifier).advance();
    return _bridge.install();
  }

  /// Installs without what a reset kept but could not put back.
  Future<void> installDroppingKept() {
    ref.read(readListCredentialEpochProvider.notifier).advance();
    return _bridge.install(dropKept: true);
  }

  /// The API key is not passed here: it is written to DSH's own credential store
  /// after connecting (see connection_state.dart), so it can change without a restart.
  /// Keeps the current mode: in safe mode this starts safe mode again.
  Future<void> start() {
    final settings = ref.read(settingsProvider);
    return _startOrReopen(
      () => _bridge.start(phoneStorage: settings.phoneStorage, visualReplies: settings.visualReplies),
    );
  }

  /// Starts in [mode]; [EngineMode.normal] from safe mode begins the two-minute trial.
  Future<void> startIn(EngineMode mode) {
    final settings = ref.read(settingsProvider);
    return _startOrReopen(
      () => _bridge.start(phoneStorage: settings.phoneStorage, visualReplies: settings.visualReplies, mode: mode),
    );
  }

  /// HarmonyOS's engine runs in the app's own process and only once, so a second
  /// start takes a new process. Every stop-then-start in the app ends up here.
  Future<void> _startOrReopen(Future<void> Function() start) async {
    try {
      await start();
    } on PlatformException catch (e) {
      if (e.code != 'ohos_restart_required') rethrow;
      try {
        await _bridge.reopenApp();
      } on PlatformException {
        // The system says no while the app isn't on top, or within 3 s of the last time.
        state = state.copyWith(notice: RuntimeNotice((state.notice?.seq ?? 0) + 1, appL10n.engineReopenFailed));
      }
    }
  }

  Future<void> stop() => _bridge.stop();

  Future<void> reset() => resetKeeping(const ResetKeep());

  /// Deletes without automatically reinstalling; [keep] returns on an explicit install.
  Future<void> resetKeeping(ResetKeep keep) async {
    await _resetRuntime(keep, reinstall: false);
  }

  /// The HarmonyOS reset entry may opt in; uninstall continues using [resetKeeping].
  Future<RuntimeResetOutcome> resetAndReinstall(ResetKeep keep) => _resetRuntime(keep, reinstall: true);

  Future<RuntimeResetOutcome> _resetRuntime(ResetKeep keep, {required bool reinstall}) async {
    final r = ref;
    ref.read(readListCredentialEpochProvider.notifier).advance();
    try {
      if (reinstall) {
        await _bridge.resetAndReinstall(keep: keep);
      } else {
        await _bridge.reset(keep: keep);
      }
    } on PlatformException catch (error) {
      // Other failures (including a conflicting older request) do not prove
      // that this request's choices were durably accepted.
      if (error.code == 'ohos_reset_commit_unknown') {
        throw RuntimeResetPending(error, commitState: RuntimeResetCommitState.unknown);
      }
      if (error.code != 'ohos_reset_committed') {
        // The OH reset handler marks every attempted journal-write failure as
        // unknown; its other replies precede that write. Keep Android errors.
        if (error.code.startsWith('ohos_') || error.code == 'reset_busy') {
          throw RuntimeResetFailure(RuntimeResetCommitState.notCommitted, error);
        }
        rethrow;
      }
      try {
        await _bridge.reopenApp();
      } catch (reopenError) {
        throw RuntimeResetPending(reopenError);
      }
      return RuntimeResetOutcome.pendingReopen;
    }
    if (r.mounted) await refreshStatus();
    return RuntimeResetOutcome.completed;
  }
}

final localRuntimeProvider = NotifierProvider<LocalRuntimeController, LocalRuntimeState>(LocalRuntimeController.new);

/// Count UTF-16 units directly instead of encoding every line again on the UI thread.
/// Keep a single large line intact so its error details remain readable.
class _RuntimeLogTail {
  static const _maxUnits = 8 * 1024 * 1024 ~/ 2;
  final entries = ListQueue<RuntimeLogEntry>();
  int _units = 0;

  void add(RuntimeLogEntry entry) {
    entries.addLast(entry);
    _units += entry.line.length;
    while (entries.length > 1000 || (_units > _maxUnits && entries.length > 1)) {
      _units -= entries.removeFirst().line.length;
    }
  }

  List<String> get lines => List.unmodifiable(entries.map((entry) => entry.line));
}

/// At most 1000 recent engine log lines. The snapshot and live batches share
/// one sequence so updates arriving during the read are displayed once.
class LocalRuntimeLogsController extends Notifier<List<String>> {
  @override
  List<String> build() {
    final r = ref;
    final bridge = r.read(runtimeBridgeProvider);
    final tail = _RuntimeLogTail();
    _RuntimeLogTail? pending = _RuntimeLogTail();
    var throughSeq = 0;

    bool append(Iterable<RuntimeLogEntry> entries) {
      var changed = false;
      for (final entry in entries) {
        if (entry.seq <= throughSeq) continue;
        tail.add(entry);
        throughSeq = entry.seq;
        changed = true;
      }
      return changed;
    }

    final sub = bridge.events.listen((event) {
      if (event is! RuntimeLogsEvent) return;
      if (pending case final queue?) {
        for (final entry in event.entries) {
          queue.add(entry);
        }
      } else if (append(event.entries)) {
        state = tail.lines;
      }
    }, onError: (_) {});
    r.onDispose(sub.cancel);

    Future<void> bootstrap() async {
      try {
        final snapshot = await bridge.logSnapshot();
        if (!r.mounted) return;
        append(snapshot.entries);
        throughSeq = snapshot.throughSeq;
      } catch (_) {
        // Live batches still give a useful tail.
        if (!r.mounted) return;
      }
      append(pending!.entries);
      pending = null;
      state = tail.lines;
    }

    unawaited(bootstrap());
    return const [];
  }
}

final localRuntimeLogsProvider = NotifierProvider<LocalRuntimeLogsController, List<String>>(
  LocalRuntimeLogsController.new,
);

// The diagnostics bundle, one ZIP a user can attach to a
// bug report. Gathered into a [DiagnosticsSnapshot] first, so the archive
// itself is built by pure functions (and tested as such).
//
//   dsh-go-diagnostics-20261024-153012.zip
//   ├── summary.json       app and DSH versions, device, Android, runtime
//   │                      manifest, engine state, connection kind
//   ├── settings.json      app settings, secrets reduced to "set or not"
//   ├── system-ime.json    input-method evidence, only when the person agreed
//   ├── crash.json         the last crash classification (when there is one)
//   ├── app-evidence.json  bounded failure evidence the native side kept
//   ├── engine.log         recent engine output
//   ├── failure.log        output around the last failure (when there is one)
//   └── app-errors.json    the app's own error log (when there are errors)
//
// Every string goes through `redactDiagnostics` on the way in.

import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show ViewPadding;

import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../phone/android_shell_channel.dart';
import '../phone/phone_channel.dart';
import '../runtime/runtime_bridge.dart';
import '../performance/performance_state.dart';
import '../runtime/runtime_state.dart';
import '../state/android_features.dart';
import '../state/app_info.dart';
import '../state/chat_state.dart' show ChatState, chatProvider;
import '../state/sessions_state.dart' show currentSessionProvider;
import '../state/connection_state.dart';
import '../state/ios_phone_link_state.dart';
import '../state/settings_state.dart';
import '../state/workshop_catalog_state.dart';
import '../state/phone_state.dart' show phoneChannelProvider;
import '../state/voice_settings.dart';
import 'diagnostics_channel.dart';
import 'app_error_log.dart';
import 'redact.dart';
import 'system_ime_diagnostics.dart';
import 'system_ime_evidence.dart';
import 'zip_writer.dart';

/// Most engine log lines a bundle carries (the native in-memory log's size).
const diagnosticsLogLines = 2000;

/// Everything a bundle is made of, read from the app and Android.
class DiagnosticsSnapshot {
  const DiagnosticsSnapshot({
    required this.at,
    required this.status,
    required this.settings,
    this.native = const NativeDiagnostics(),
    this.appProcessMemory = const {},
    this.flutterWindow,
    this.androidShell,
    this.androidTaskStops,
    this.phone = const PhoneStatus.notReady(),
    this.iosLink,
    this.connection = const {},
    this.performance = const {},
    this.latestTurn,
    this.workshop,
    this.voiceMode = VoiceMode.auto,
    this.engineLog = const [],
    this.failureLog = const [],
    this.appErrors = const [],
    this.systemIme,
  });

  final DateTime at;
  final RuntimeStatus status;
  final AppSettings settings;
  final NativeDiagnostics native;
  final Map<String, int> appProcessMemory;
  final Map<String, Object>? flutterWindow;
  final Map<String, Object>? androidShell;
  final Map<String, int>? androidTaskStops;

  bool? get stopOnTaskRemoval =>
      settings.loaded && !status.remoteOnly && native.device.containsKey('android') ? settings.stopOnTaskRemoval : null;

  /// A current local status sample; notReady means no observation, not disabled.
  final PhoneStatus phone;

  /// On iOS, only facts already observed by the developer connection page.
  final Map<String, Object?>? iosLink;

  /// Last observed connection state and remote link stage; may be stale.
  /// `not_observed` means no active observation is currently retained.
  final Map<String, Object?> connection;
  final Map<String, Object?> performance;

  /// Only a manual ZIP export includes the selected conversation's observed
  /// turn state. Never include the session ID, transcript or raw host errors.
  final Map<String, Object?>? latestTurn;

  /// A failed catalogue refresh, observed only for a manual ZIP export.
  final Map<String, Object?>? workshop;
  final VoiceMode voiceMode;
  final List<String> engineLog;
  final List<String> failureLog;
  final List<AppErrorRecord> appErrors;

  /// Only a deliberate manual publication/export includes retained opt-in evidence.
  final SystemImeEvidence? systemIme;
}

abstract final class DiagnosticsBundle {
  static const mime = 'application/zip';

  /// `dsh-go-diagnostics-20261024-153012.zip` (ASCII: it travels through
  /// share targets and mail clients).
  static String fileName(DateTime at) {
    String two(int n) => n.toString().padLeft(2, '0');
    return 'dsh-go-diagnostics-${at.year}${two(at.month)}${two(at.day)}-'
        '${two(at.hour)}${two(at.minute)}${two(at.second)}.zip';
  }

  static Map<String, Object?> summary(DiagnosticsSnapshot s) {
    final status = s.status;
    return {
      'generatedAt': s.at.toUtc().toIso8601String(),
      'timeZoneOffsetMinutes': s.at.timeZoneOffset.inMinutes,
      'app': {'version': AppInfo.version, ...s.native.app},
      'device': s.native.device,
      'runtime': {
        'phase': status.phase.name,
        ...status.launchDiagnostics,
        'mode': status.mode.name,
        'safeState': status.safeState.name,
        'safeReason': status.safeReason,
        'strikes': status.strikes,
        'autoSafe': status.autoSafe,
        'stopOnTaskRemoval': ?s.stopOnTaskRemoval,
        'abi': status.abi,
        'bundledVersion': status.bundledVersion,
        'installedVersion': status.installedVersion,
        'dshVersion': status.dshVersion,
        'nodeVersion': status.nodeVersion,
        'baseUrl': status.baseUrl,
        'error': status.error,
      },
      'manifest': s.native.manifest,
      'phone': {
        'available': s.phone.ready,
        if (s.phone.ready) ...{
          'enabled': s.phone.enabled,
          'bridgeListening': s.phone.bridgeListening,
          if (s.iosLink == null) 'confirmMode': ?s.phone.confirmMode?.name,
          if (s.phone.taskCounts case final tasks? when s.iosLink == null)
            'tasks': {
              'active': tasks.active,
              'waived': tasks.waived,
              'waiting': tasks.waiting,
              'stopped': tasks.stopped,
            },
          if (s.phone.parkedDisplayCounts case final parked? when s.iosLink == null)
            'background': {
              'mode': s.phone.background.effectiveMode.name,
              'ready': s.phone.background.effectiveReady,
              if (s.phone.background.parallelism case final slots?) ...{
                'heldSlots': slots.heldSlots,
                'effectiveLimit': slots.effectiveLimit,
                'reason': ?slots.reason,
              },
              'parked': parked.total,
              'releasing': parked.releasing,
              'cleanupFailed': s.phone.cleanupTasks.length,
            },
          if (s.iosLink == null)
            'a11y': {'enabled': s.phone.a11y.enabled, 'serviceConnected': s.phone.a11y.serviceConnected},
        },
        'iosLink': ?s.iosLink,
      },
      'connection': s.connection,
      'performance': s.performance,
      'latestTurn': ?s.latestTurn,
      'workshop': ?s.workshop,
      'voice': {...voiceDiagnosticsFacts(s.native.voice), 'mode': s.voiceMode.name},
      'evidence': diagnosticEvidenceFacts(s.native.evidence),
    };
  }

  /// The app's settings; the API key only as whether one is set.
  static Map<String, Object?> settingsSummary(AppSettings s) => {
    'hasApiKey': s.hasApiKey,
    'customProviders': s.customProviderIds.length,
    'themeMode': s.themeMode.name,
    'chatTextScale': s.chatTextScale,
    'autoStartLocal': s.autoStartLocal,
    'autoStartLocalExplicit': s.autoStartLocalExplicit,
    'autoApproveCommands': s.autoApproveCommands,
    'phoneStorage': s.phoneStorage,
    'webPhoneLayout': s.webPhoneLayout,
    'foldCompletedTurns': s.foldCompletedTurns,
    'visualReplies': s.visualReplies,
  };

  /// The native crash classification: the last unexpected exit and, when it
  /// is a different one, the main profile's last failure. Null without
  /// either.
  static Map<String, Object?>? crash(RuntimeStatus status) {
    final latest = status.failure;
    final main = status.mainFailure;
    if (latest == null && main == null) return null;
    final sameAsLatest = latest != null && main != null && main.at == latest.at && main.kind == latest.kind;
    return {
      if (latest != null) 'latest': _failure(latest),
      if (main != null && !sameAsLatest) 'mainProfile': _failure(main),
    };
  }

  static Map<String, Object?> _failure(RuntimeFailure f) => {
    'kind': f.kind.name,
    'at': f.at.toUtc().toIso8601String(),
    'exitCode': f.exitCode,
    'safeMode': f.safeMode,
    'upSeconds': f.upSeconds,
    'summary': f.summary,
    'requiredRows': f.requiredRows,
    'suspects': f.suspects,
    'recent': f.recent,
    'diagnostics': f.diagnostics,
  };

  /// The archive's files, every string redacted.
  static List<ZipEntry> entries(DiagnosticsSnapshot s) {
    const json = JsonEncoder.withIndent('  ');
    ZipEntry text(String name, String body) => ZipEntry(name, utf8.encode(body));
    ZipEntry jsonFile(String name, Object? value) => text(name, '${json.convert(redactJson(value))}\n');
    String log(List<String> lines) {
      final tail = lines.length > diagnosticsLogLines ? lines.sublist(lines.length - diagnosticsLogLines) : lines;
      return '${redactLines(tail).join('\n')}\n';
    }

    final crash = DiagnosticsBundle.crash(s.status);
    return [
      // Manual ZIP only. The shared summary also goes to the diagnostics tool.
      jsonFile('summary.json', {
        ...summary(s),
        if (s.appProcessMemory.isNotEmpty) 'appProcessMemory': s.appProcessMemory,
        'flutterWindow': ?s.flutterWindow,
        'androidShell': ?s.androidShell,
        'androidTaskStops': ?s.androidTaskStops,
      }),
      jsonFile('settings.json', settingsSummary(s.settings)),
      if (s.systemIme case final evidence?) jsonFile('system-ime.json', evidence.toJson()),
      if (crash != null) jsonFile('crash.json', crash),
      if (s.native.evidence.isNotEmpty) jsonFile('app-evidence.json', diagnosticEvidenceFacts(s.native.evidence)),
      if (s.engineLog.isNotEmpty) text('engine.log', log(s.engineLog)),
      if (s.failureLog.isNotEmpty) text('failure.log', log(s.failureLog)),
      if (s.appErrors.isNotEmpty) jsonFile('app-errors.json', s.appErrors.map((error) => error.toJson()).toList()),
    ];
  }

  static Uint8List build(DiagnosticsSnapshot s) => buildZip(entries(s), modified: s.at);
}

// Reading the setup controller for the first time would open its event channel
// and query native pairing status. A diagnostics export must not start either.
Map<String, Object?>? _observedIosLink(Ref ref) {
  if (ref.read(phoneLinkApiProvider) == null) return null;
  final link = ref.exists(phoneLinkProvider) ? ref.read(phoneLinkProvider).status : null;
  if (link == null) return const {'observed': false};
  // Keep fixed names and flags only. No application routes, clipboard or raw diagnostics.
  Map<String, bool> checks(Map<String, bool> values) => {
    for (final name in const ['vpnReachable', 'pairingVerified', 'lockdownReady', 'ddiMounted']) name: ?values[name],
  };
  return {
    'observed': true,
    'enabled': link.enabled,
    'buildAvailable': link.buildAvailable,
    'phase': link.phase.name,
    'checks': checks(link.checks),
    'pairingPresent': link.pairingPresent,
    'xctestEnabled': link.xctestEnabled,
    'ddiCached': link.ddiCached,
    if (link.lastCheckPassed case final passed?)
      'lastCheck': {
        'phase': ?link.lastCheckPhase?.name,
        'passed': passed,
        'checks': checks(link.lastCheckChecks),
        'capabilities': {
          for (final name in const ['screenshot', 'apps', 'launch', 'touch']) name: ?link.lastCheckCapabilities[name],
        },
      },
  };
}

/// Host error messages and extension-defined reason strings can contain
/// user content. Keep only protocol categories and timing.
Map<String, Object?>? turnDiagnostics(ChatState chat) {
  final turn = chat.turns.lastOrNull;
  if (turn == null) return null;
  final kind = turn.endReason?.kind;
  final cause = turn.endReason?.cancelCause;
  const endings = {'completed', 'aborted', 'blocked', 'error', 'max-tokens', 'interrupted', 'forked'};
  const causes = {'user', 'parent', 'hook', 'disposed', 'legacy'};
  return {
    'status': turn.running
        ? 'running'
        : endings.contains(kind)
        ? kind
        : 'unknown',
    if (!turn.running && kind == 'aborted' && causes.contains(cause)) 'cancelCause': cause,
    'durationMs': ?turn.duration?.inMilliseconds,
    'modelSteps': turn.steps,
    'syncing': chat.syncing,
    'streamLost': chat.streamLost,
  };
}

Map<String, Object?>? _observedTurn(Ref ref) {
  if (!ref.exists(currentSessionProvider)) return null;
  final session = ref.read(currentSessionProvider);
  if (session == null || !ref.exists(chatProvider(session))) return null;
  return turnDiagnostics(ref.read(chatProvider(session)));
}

// Manual Android ZIP only. The shell and background display have separate
// connections. Report the selected backend, without commands, UIDs or ports.
Map<String, Object>? _shellStatusFacts(AndroidShellStatus status) {
  if (!status.supported) return null;
  if (!status.enabled) return {'enabled': false};
  const reasons = {
    'rootPluginRequired',
    'shizukuMissing',
    'shizukuStopped',
    'permissionRequired',
    'shizukuBindTimeout',
    'cleanupFailed',
    'adbNotPaired',
    'notConnected',
    'identityChanged',
    'protocolMismatch',
  };
  return {
    'enabled': true,
    'backend': status.backend.name,
    'ready': status.ready,
    if (status.reasonCode case final reason? when reasons.contains(reason)) 'reason': reason,
    if (status.backend == AndroidShellBackend.shizuku) ...{
      'installed': status.shizuku.installed,
      'running': status.shizuku.running,
      'granted': status.shizuku.granted,
    },
    if (status.backend == AndroidShellBackend.adb) 'paired': status.adb.paired,
    if (status.backend == AndroidShellBackend.root) 'available': status.root.available,
  };
}

// Count current stops only. Never export task IDs, free-form reasons or an
// expired stop from a previous run.
Map<String, int>? _taskStopSources(PhoneStatus phone) {
  if (phone.taskProtocol != 1) return null;
  const known = {'USER', 'SCREEN_OFF', 'ACCESSIBILITY', 'ENVIRONMENT'};
  final counts = <String, int>{};
  for (final task in phone.tasks) {
    final source = task.stopSource;
    if (task.stopped && source != null && known.contains(source)) {
      counts[source] = (counts[source] ?? 0) + 1;
    }
  }
  return counts.isEmpty ? null : counts;
}

Map<String, Object?>? _observedWorkshop(Ref ref) {
  // Reading the catalogue for the first time also starts a refresh.
  if (!ref.exists(workshopCatalogProvider)) return null;
  final state = ref.read(workshopCatalogProvider);
  final code = state.refreshError;
  const known = {
    'workshop_bad_response',
    'workshop_bad_catalog',
    'workshop_catalog_rollback',
    'workshop_network',
    'workshop_timeout',
  };
  if (!known.contains(code)) return null;
  final catalog = state.snapshot?.catalog;
  return {
    'refreshError': code,
    if (catalog != null) ...{
      'generatedAt': catalog.generatedAt.toUtc().toIso8601String(),
      'entries': catalog.entries.length,
      'withdrawn': catalog.withdrawn.length,
    },
  };
}

// Android display metrics alone cannot show whether the app still has the
// previous floating window's geometry. Copy values now, before export yields.
Map<String, Object>? _flutterWindow() {
  final view = WidgetsBinding.instance.platformDispatcher.implicitView;
  if (view == null) return null;
  Map<String, double> edges(ViewPadding padding) => {
    'left': padding.left,
    'top': padding.top,
    'right': padding.right,
    'bottom': padding.bottom,
  };
  return {
    'widthPx': view.physicalSize.width,
    'heightPx': view.physicalSize.height,
    'devicePixelRatio': view.devicePixelRatio,
    'viewPaddingPx': edges(view.viewPadding),
    'viewInsetsPx': edges(view.viewInsets),
  };
}

/// Reads a [DiagnosticsSnapshot] from the app's state and Android. Every
/// source is optional: a part that can't be read is left out.
Future<DiagnosticsSnapshot> collectDiagnostics(
  Ref ref,
  DateTime at, {
  bool includeSystemIme = false,
  bool includeAndroidDetails = false,
  bool includeLatestTurn = false,
  bool includeWorkshop = false,
}) async {
  final runtime = ref.read(localRuntimeProvider);
  final logs = ref.read(localRuntimeLogsProvider);
  final settings = ref.read(settingsProvider);
  final bridge = ref.read(runtimeBridgeProvider);
  final channel = ref.read(diagnosticsChannelProvider);
  final systemIme = includeSystemIme ? ref.read(systemImeDiagnosticsProvider) : null;
  final latestTurn = includeLatestTurn ? _observedTurn(ref) : null;
  final workshop = includeWorkshop ? _observedWorkshop(ref) : null;
  const wait = Duration(seconds: 5);

  Future<T> attempt<T>(Future<T> Function() read, T fallback) async {
    try {
      return await read().timeout(wait);
    } catch (_) {
      return fallback;
    }
  }

  final androidExport = includeAndroidDetails && ref.read(operatingSystemProvider) == 'android';
  final window = androidExport ? _flutterWindow() : null;
  final shell = androidExport ? attempt(const AndroidShellChannel().status, const AndroidShellStatus()) : null;
  final memory = androidExport ? await attempt(channel.appProcessMemory, const <String, int>{}) : const <String, int>{};
  final native = await attempt(channel.info, const NativeDiagnostics());
  final ios = native.device['platform'] == 'ios';
  final protection = ios ? await attempt(bridge.backgroundProtection, null) : null;
  final phone = await attempt(() => ref.read(phoneChannelProvider).status(), const PhoneStatus.notReady());
  // The log file outlives the app process; the in-memory log is the
  // fallback (and what tests see).
  var engineLog = await attempt(channel.engineLog, const <String>[]);
  if (engineLog.isEmpty) {
    engineLog = await attempt(() => bridge.logs(lines: diagnosticsLogLines), logs);
  }
  if (engineLog.isEmpty) engineLog = logs;
  final status = runtime.status;
  // iOS saves the last failed run's tail, but has no Android failure card.
  final failureLog = ios || status.failure != null || status.mainFailure != null
      ? await attempt(bridge.failureLog, const <String>[])
      : const <String>[];

  return DiagnosticsSnapshot(
    at: at,
    status: status,
    settings: settings,
    iosLink: _observedIosLink(ref),
    native: native,
    appProcessMemory: memory,
    flutterWindow: window,
    androidShell: shell == null ? null : _shellStatusFacts(await shell),
    androidTaskStops: androidExport ? _taskStopSources(phone) : null,
    phone: phone,
    connection: ref.read(connectionDiagnosticsProvider).snapshot,
    latestTurn: latestTurn,
    workshop: workshop,
    performance: {
      ...performanceDiagnostics(ref),
      if (protection != null && protection.supported)
        'iosBackgroundProtection': {
          'audioEnabled': protection.audioEnabled,
          'audioActive': protection.audioActive,
          'locationEnabled': protection.locationEnabled,
          'locationActive': protection.locationActive,
        },
    },
    voiceMode: await attempt(() => ref.read(voiceSettingsProvider.notifier).ready(), VoiceMode.auto),
    engineLog: engineLog,
    failureLog: failureLog,
    appErrors: appErrorLog.snapshot(),
    systemIme: systemIme?.evidence,
  );
}

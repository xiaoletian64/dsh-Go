// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: MIT
// See THIRD_PARTY_NOTICES.md.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../diagnostics/diagnostics_channel.dart';
import '../../diagnostics/diagnostics_publish.dart';
import '../../diagnostics/automatic_diagnostics.dart';
import '../../diagnostics/redact.dart';
import '../../diagnostics/system_ime_diagnostics.dart';
import '../../runtime/runtime_state.dart';
import '../../runtime/runtime_bridge.dart';
import '../../state/android_features.dart';
import '../../state/app_info.dart';
import '../../state/connection_state.dart';
import '../../state/engine_error_text.dart';
import '../../state/settings_state.dart';
import '../../state/hosts_state.dart';
import '../../state/sessions_state.dart';
import '../../state/slim_mode_state.dart';
import '../common/risk_notice.dart';
import '../common/expand_reveal.dart';
import '../common/list_page_row.dart';
import '../common/smooth_size.dart';
import '../engine/diagnostics_export_card.dart';
import '../engine/engine_screen.dart' show engineVersions;
import '../engine/engine_status.dart';
import '../shell/page_frame.dart';
import '../phone/phone_control_screen.dart';
import '../tavern/tavern_card_storage_page.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'app_storage_section.dart';
import 'issue_draft.dart';
import 'microphone_check.dart';
import 'settings_widgets.dart';
import 'direct_engine_settings.dart';
import '../common/brief_notice.dart';

/// Self-service diagnostics: what the app knows about the runtime and the
/// connection, plus a copyable report with every secret redacted.
class DiagnosticsPage extends ConsumerWidget {
  const DiagnosticsPage({super.key});

  static Map<String, Object?> report({
    required LocalRuntimeState runtime,
    required AppSettings settings,
    required String connection,
    required int logLines,
  }) {
    final s = runtime.status;
    return {
      'app': AppInfo.version,
      'runtime': {
        'phase': s.phase.name,
        'abi': s.abi,
        'bundledVersion': s.bundledVersion,
        'installedVersion': s.installedVersion,
        'dshVersion': s.dshVersion,
        'nodeVersion': s.nodeVersion,
        'baseUrl': s.baseUrl,
        'token': s.token == null ? null : '<redacted>',
        'error': s.error,
        'logLines': logLines,
        ...s.launchDiagnostics,
      },
      'connection': connection,
      'settings': {
        'hasApiKey': settings.hasApiKey,
        'themeMode': settings.themeMode.name,
        'autoStartLocal': settings.autoStartLocal,
        'autoApproveCommands': settings.autoApproveCommands,
      },
    };
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final runtime = ref.watch(localRuntimeProvider);
    final settings = ref.watch(settingsProvider);
    final conn = ref.watch(localConnectionProvider);
    final status = runtime.status;
    final versions = engineVersions(status);
    final connection = switch (conn) {
      AsyncData(:final value) => value == null ? l10n.commonNotConnected : l10n.pluginsConnectedHost(value.label),
      AsyncError(:final error) => l10n.pluginsConnectionError(engineErrorReason(error) ?? l10n.commonEngineUnreachable),
      _ => l10n.pluginsConnecting,
    };
    Future<void> copyReport() async {
      final json = const JsonEncoder.withIndent('  ').convert(
        redactJson(
          report(
            runtime: runtime,
            settings: settings,
            connection: connection,
            logLines: ref.read(localRuntimeLogsProvider).length,
          ),
        ),
      );
      await Clipboard.setData(ClipboardData(text: json));
      if (context.mounted) {
        showBriefNotice(context, l10n.pluginsDiagnosticsCopied);
      }
    }

    Future<void> publishForAi() async {
      final published = await ref.read(diagnosticsPublisherProvider).publish(includeSystemIme: true);
      if (!context.mounted) return;
      showBriefNotice(context, published == null ? l10n.diagnosticsForAiFailed : l10n.diagnosticsForAiDone);
    }

    return AppPage.list(
      title: l10n.pluginsDiagnostics,
      subtitle: Text(l10n.pluginsDiagnosticsDescription),
      children: [
        SettingsSection(
          title: l10n.pluginsRuntime,
          children: [
            InfoRow(label: l10n.commonStatus, value: EngineStatusView.of(runtime).label),
            InfoRow(label: l10n.pluginsArchitecture, value: status.abi ?? '—', mono: true),
            InfoRow(label: l10n.pluginsBundledVersion, value: versions.bundled, mono: true),
            InfoRow(label: l10n.pluginsInstalledVersion, value: versions.installed, mono: true),
            RuntimeLaunchFacts(status: status),
            if (!versions.different) ...[
              InfoRow(label: 'DSH', value: versions.dsh ?? '—', mono: true),
              InfoRow(label: 'Node.js', value: versions.node ?? '—', mono: true),
            ],
            if (status.error case final error?) InfoRow(label: l10n.pluginsErrorLabel, value: error, mono: true),
          ],
        ),
        SettingsSection(
          title: l10n.pluginsConnection,
          children: [
            InfoRow(label: l10n.pluginsAddress, value: status.baseUrl ?? '—', mono: true),
            InfoRow(label: l10n.pluginsClient, value: connection),
            if (status.phase == RuntimePhase.running && conn.hasError && !conn.isLoading)
              SettingsTile(
                icon: AppIcons.retry,
                title: l10n.commonRetry,
                onTap: () => ref.invalidate(localConnectionProvider),
              ),
            InfoRow(label: 'API Key', value: settings.hasApiKey ? l10n.pluginsConfigured : l10n.commonNotSet),
          ],
        ),
        const AppProcessMemorySection(),
        const AppStorageSection(),
        // Its failure evidence is recorded natively: Android's own, HarmonyOS's from HiAppEvent.
        const AutomaticDiagnosticsSection(),
        // Android reads the system log through a privileged channel; HarmonyOS, this app's own window.
        if (!remoteChatBuild) const SystemImeDiagnosticsSection(),
        if (ref.watch(operatingSystemProvider) == 'android') const MicrophoneCheckSection(),
        DiagnosticsExportCard(
          title: l10n.pluginsExport,
          extra: [
            ListPageRow(
              icon: AppIcons.copy,
              title: l10n.pluginsCopyDiagnostics,
              subtitle: l10n.pluginsDiagnosticsContents,
              onTap: copyReport,
            ),
            ListPageRow(
              icon: AppIcons.bot,
              title: l10n.diagnosticsForAi,
              subtitle: l10n.diagnosticsForAiHint,
              onTap: publishForAi,
            ),
            IssueDraftRow(platform: ref.watch(operatingSystemProvider)),
          ],
        ),
        // The note belongs to the export card; the next group starts 24 below
        // it, as groups do.
        const DiagnosticsBundleNote(),
        // This route must work without mounting the shelf or decoding a card.
        if (ref.watch(slimModeProvider.select((slim) => slim.shows(SlimFeature.tavern)))) ...[
          const SizedBox(height: 24),
          SettingsSection(
            title: l10n.tavernTitle,
            children: [
              SettingsTile(
                spot: Spots.tavernStorage,
                icon: AppIcons.tavern,
                subtitle: l10n.tavernCardStorageHint,
                onTap: () => Navigator.of(context).push(TavernCardStoragePage.route()),
              ),
            ],
          ),
        ],
        if (ref.watch(androidSystemFeaturesProvider)) ...[const SizedBox(height: 24), const DirectEngineSettings()],
      ],
    );
  }
}

final _appProcessMemoryProvider = FutureProvider.autoDispose<Map<String, int>>(
  (ref) => ref.watch(diagnosticsChannelProvider).appProcessMemory(),
);

/// A sample stays put while this lazy list row scrolls off screen.
class AppProcessMemorySection extends ConsumerStatefulWidget {
  const AppProcessMemorySection({super.key});

  @override
  ConsumerState<AppProcessMemorySection> createState() => _AppProcessMemorySectionState();
}

class _AppProcessMemorySectionState extends ConsumerState<AppProcessMemorySection> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (ref.watch(operatingSystemProvider) != 'android') return const SizedBox.shrink();
    final l10n = context.l10n;
    final sample = ref.watch(_appProcessMemoryProvider);
    final memory = sample.value ?? const <String, int>{};
    String measurements(Map<String, String> labels) => [
      for (final entry in labels.entries)
        if (memory[entry.key] case final kb?) '${entry.value} ${(kb / 1024).toStringAsFixed(1)} MiB',
    ].join(' · ');
    final totals = measurements(const {'pssKb': 'PSS', 'rssKb': 'RSS'});
    final parts = measurements({
      'javaHeapKb': l10n.diagnosticsMemoryJava,
      'nativeHeapKb': l10n.diagnosticsMemoryNative,
      'graphicsKb': l10n.diagnosticsMemoryGraphics,
      'codeKb': l10n.diagnosticsMemoryCode,
    });
    String? size(String key) => switch (memory[key]) {
      final kb? => '${(kb / 1024).toStringAsFixed(1)} MiB',
      null => null,
    };
    return SettingsSection(
      title: l10n.diagnosticsMemoryTitle,
      children: [
        SettingsTile(
          title: totals.isNotEmpty ? totals : (sample.isLoading ? l10n.stateLoading : l10n.remoteUnavailable),
          subtitle: parts.isEmpty ? null : parts,
          // The glyph ends where the values below do.
          trailing: Transform.translate(
            offset: const Offset(9, 0),
            child: IconButton(
              tooltip: l10n.pluginsRefresh,
              onPressed: sample.isLoading ? null : () => ref.invalidate(_appProcessMemoryProvider),
              icon: const Icon(AppIcons.refresh),
            ),
          ),
        ),
        if (size('engineRssKb') case final value?) InfoRow(label: l10n.diagnosticsEngineRss, value: value),
        if (size('helpersRssKb') case final value?) InfoRow(label: l10n.diagnosticsHelpersRss, value: value),
      ],
    );
  }
}

/// One opt-in, one status, one ordinary report-session entry.
class AutomaticDiagnosticsSection extends ConsumerStatefulWidget {
  const AutomaticDiagnosticsSection({super.key});

  @override
  ConsumerState<AutomaticDiagnosticsSection> createState() => _AutomaticDiagnosticsSectionState();
}

class _AutomaticDiagnosticsSectionState extends ConsumerState<AutomaticDiagnosticsSection> with WidgetsBindingObserver {
  bool _changing = false;
  int _recoveryEpoch = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == false) _recoveryEpoch++;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _recoveryEpoch++;
  }

  @override
  void dispose() {
    _recoveryEpoch++;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _recover() async {
    final automatic = ref.read(automaticDiagnosticsProvider);
    if (_changing || automatic.busy || !ref.read(activeHostProvider).isLocal) return;
    final epoch = _recoveryEpoch;
    setState(() => _changing = true);
    try {
      await automatic.recoverStorage(
        isCurrent: () =>
            mounted &&
            epoch == _recoveryEpoch &&
            ModalRoute.of(context)?.isCurrent != false &&
            ref.read(activeHostProvider).isLocal,
      );
    } finally {
      if (mounted) setState(() => _changing = false);
    }
  }

  Future<void> _change(bool enabled) async {
    if (_changing) return;
    setState(() => _changing = true);
    try {
      final l10n = context.l10n;
      if (enabled) {
        final accepted = await confirmRisk(
          context,
          RiskNotice(
            id: 'diagnostics.automatic',
            level: RiskLevel.high,
            title: l10n.automaticDiagnosticsConsentTitle,
            body: l10n.automaticDiagnosticsConsent,
            action: l10n.automaticDiagnosticsEnable,
          ),
        );
        if (!mounted || !accepted || !ref.read(activeHostProvider).isLocal) return;
      }
      await ref.read(settingsProvider.notifier).setAutomaticDiagnostics(enabled);
    } catch (_) {
      if (mounted) showBriefNotice(context, context.l10n.automaticDiagnosticsStoreFailed);
    } finally {
      if (mounted) setState(() => _changing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final settings = ref.watch(settingsProvider);
    final local = ref.watch(activeHostProvider).isLocal;
    final automatic = ref.watch(automaticDiagnosticsProvider);
    ref.listen(activeHostProvider, (previous, next) {
      if (previous != next) _recoveryEpoch++;
    });
    ref.listen(settingsProvider.select((s) => s.automaticDiagnostics), (previous, next) {
      if (previous != next) _recoveryEpoch++;
    });
    return ListenableBuilder(
      listenable: automatic,
      builder: (context, _) {
        final status = switch (automatic.phase) {
          AutomaticDiagnosticsPhase.failed =>
            automatic.failureCode == 'store_failed'
                ? l10n.automaticDiagnosticsStoreFailed
                : automatic.failureCode == 'cancel_failed'
                ? l10n.automaticDiagnosticsCancelFailed
                : l10n.automaticDiagnosticsFailed,
          _ when !automatic.eligible => l10n.automaticDiagnosticsWaiting,
          AutomaticDiagnosticsPhase.collecting => l10n.automaticDiagnosticsCollecting,
          AutomaticDiagnosticsPhase.analyzing => l10n.automaticDiagnosticsAnalyzing,
          AutomaticDiagnosticsPhase.complete => l10n.automaticDiagnosticsComplete,
          AutomaticDiagnosticsPhase.cancelled => l10n.automaticDiagnosticsCancelled,
          _ => l10n.automaticDiagnosticsReady,
        };
        return SettingsSection(
          children: [
            SettingsSwitchTile(
              title: l10n.automaticDiagnosticsTitle,
              subtitle: l10n.automaticDiagnosticsHint,
              value: settings.automaticDiagnostics,
              onChanged: _changing || !settings.loaded || (!local && !settings.automaticDiagnostics) ? null : _change,
            ),
            ExpandReveal(
              open: settings.automaticDiagnostics || automatic.phase == AutomaticDiagnosticsPhase.failed,
              child: InfoRow(label: l10n.commonStatus, value: status),
            ),
            if (automatic.failureCode == 'store_failed')
              SettingsTile(
                title: l10n.automaticDiagnosticsRecover,
                subtitle: l10n.automaticDiagnosticsRecoverHint,
                onTap: local && !_changing && !automatic.busy ? _recover : null,
              ),
            if (automatic.reportSessionId case final id?)
              SettingsTile(
                title: l10n.automaticDiagnosticsViewReport,
                onTap: !local
                    ? null
                    : () {
                        // Only a deliberate tap selects this ordinary conversation.
                        if (!ref.read(activeHostProvider).isLocal) return;
                        ref.read(currentSessionProvider.notifier).select(id);
                        Navigator.of(context).popUntil((route) => route.isFirst);
                      },
              ),
          ],
        );
      },
    );
  }
}

/// Only this visible, user-owned section can start a native consent request.
class SystemImeDiagnosticsSection extends ConsumerStatefulWidget {
  const SystemImeDiagnosticsSection({super.key});

  @override
  ConsumerState<SystemImeDiagnosticsSection> createState() => _SystemImeDiagnosticsSectionState();
}

class _SystemImeDiagnosticsSectionState extends ConsumerState<SystemImeDiagnosticsSection> with WidgetsBindingObserver {
  late final SystemImeDiagnostics _diagnostics;
  ModalRoute<dynamic>? _route;

  @override
  void initState() {
    super.initState();
    _diagnostics = ref.read(systemImeDiagnosticsProvider);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    if (_route?.isCurrent == false) _diagnostics.cancelPending(notify: false);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // A native consent dialog makes Flutter inactive without leaving the Activity.
    // Native onActivityPaused also revokes consent when the user actually leaves.
    if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      _diagnostics.cancelPending();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _diagnostics.cancelPending(notify: false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _diagnostics,
    builder: (context, _) {
      final l10n = context.l10n;
      final evidence = _diagnostics.evidence;
      // HarmonyOS records this app's own window geometry: no privileged log, nothing to grant.
      final ohos = ref.watch(operatingSystemProvider) == 'ohos';
      final status = _diagnostics.collecting
          ? l10n.systemImeCollecting
          : switch (evidence?.code) {
              null => l10n.systemImeNotCollected,
              'ok' => l10n.systemImeRetained,
              'noEvents' => l10n.systemImeNoEvents,
              'unavailable' => ohos ? l10n.systemImeOhosUnavailable : l10n.systemImeUnavailable,
              'unsupported' => l10n.systemImeUnsupported,
              'denied' => l10n.systemImeDenied,
              'cancelled' => l10n.systemImeCancelled,
              'busy' => l10n.systemImeBusy,
              'timeout' => l10n.systemImeTimeout,
              'limitExceeded' => l10n.systemImeLimitExceeded,
              _ => l10n.systemImeFailed,
            };
      return SettingsSection(
        title: ohos ? l10n.systemImeOhosTitle : l10n.systemImeTitle,
        footer: evidence == null ? null : Text(l10n.systemImeMemory),
        children: [
          SettingsTile(
            icon: AppIcons.exportLog,
            title: ohos ? l10n.systemImeOhosCollect : l10n.systemImeCollect,
            subtitle: ohos ? l10n.systemImeOhosPrivacy : l10n.systemImePrivacy,
            onTap: _diagnostics.collecting
                ? null
                : () => _diagnostics.collect(isCurrent: () => mounted && (_route?.isCurrent ?? true)),
            tinted: false,
          ),
          SmoothSize(
            duration: AppMotion.of(context, AppMotion.standard),
            curve: AppMotion.std,
            alignment: Alignment.topCenter,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 2,
              children: [
                InfoRow(label: l10n.commonStatus, value: status),
                if (evidence != null) ...[
                  InfoRow(label: l10n.systemImeEventCount, value: '${evidence.events.length}'),
                  InfoRow(
                    label: l10n.systemImeCapturedAt,
                    value: DateTime.fromMillisecondsSinceEpoch(evidence.capturedAt).toString().split('.').first,
                  ),
                ],
                if (evidence?.code == 'unavailable' && !ohos)
                  SettingsTile(
                    icon: AppIcons.permissions,
                    title: l10n.systemImePermissions,
                    onTap: () {
                      _diagnostics.cancelPending();
                      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const PhoneControlScreen()));
                    },
                    tinted: false,
                  ),
                if (evidence != null || _diagnostics.collecting)
                  SettingsTile(
                    icon: AppIcons.clearAll,
                    title: _diagnostics.collecting ? l10n.commonCancel : l10n.systemImeClear,
                    onTap: _diagnostics.clear,
                    chevron: false,
                    tinted: false,
                  ),
              ],
            ),
          ),
        ],
      );
    },
  );
}

/// The engine process as the native side observes it (never the saved
/// preference), then the latest launch attempt, kept after it exits.
class RuntimeLaunchFacts extends StatelessWidget {
  const RuntimeLaunchFacts({super.key, required this.status});
  final RuntimeStatus status;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    String method(String mode) => switch (mode) {
      'direct' => l10n.phoneLaunchDirect,
      'proot' => l10n.phoneLaunchCompatible,
      'tawcroot' => l10n.phoneLaunchTawcroot,
      'ohos-embedded' => l10n.harmonyLaunchEmbedded,
      _ => mode,
    };
    // One child of the card: keep SheetGroup's 2dp between its rows.
    return Column(
      mainAxisSize: MainAxisSize.min,
      spacing: 2,
      children: [
        InfoRow(
          label: l10n.phoneActualLaunchMode,
          value: switch (status.currentExecutionMode) {
            final String mode => method(mode),
            null => l10n.phoneLaunchNotObserved,
          },
        ),
        // A live process is that launch: the attempt only adds news once it ended.
        if (status.launchSelectedMode case final selected? when status.currentExecutionMode == null)
          InfoRow(label: l10n.phoneLastLaunchSelection, value: method(selected)),
        if (status.directEngineFallbackReason case final reason?)
          InfoRow(
            label: l10n.phoneDirectRejectedReason,
            value: switch (reason) {
              'incompatibleFiles' => l10n.phoneDirectIncompatibleFiles,
              'notEnoughSpace' => l10n.phoneDirectNotEnoughSpace,
              'migrationFailed' => l10n.phoneDirectMigrationFailed,
              'directFailed' => l10n.phoneDirectLaunchFailed,
              'directSyscallFilter' => l10n.phoneDirectSyscallFilter,
              'tawcrootFailed' => tawcFailureHint(l10n, status, brief: true),
              'tawcrootUnsupported' => l10n.phoneTawcUnsupported,
              'tawcrootNotBundled' || 'tawcrootApiTooOld' => l10n.phoneTawcUnavailable,
              'safeRecovery' => l10n.phoneSafeMode,
              _ => reason,
            },
          ),
        if (status.launchFailureReason case final reason?)
          InfoRow(
            label: l10n.phoneLaunchFailureReason,
            value: reason == 'startFailed'
                ? l10n.phoneLaunchStartFailed
                : reason == 'ohos_node_exited'
                ? l10n.harmonyLaunchNodeExited
                : reason.startsWith('exit:') && int.tryParse(reason.substring(5)) != null
                ? l10n.phoneLaunchExited(reason.substring(5))
                : reason,
          ),
      ],
    );
  }
}

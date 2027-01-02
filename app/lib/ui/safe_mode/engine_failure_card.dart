import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../runtime/runtime_bridge.dart';
import '../../runtime/runtime_state.dart';
import '../../state/android_features.dart';
import '../../state/engine_control.dart';
import '../../state/safe_mode_state.dart';
import '../../state/settings_state.dart';
import '../common/status_chip.dart';
import '../engine/diagnostics_export_card.dart';
import '../engine/engine_status.dart';
import '../engine/file_sharing_actions.dart';
import '../remote/remote_screen.dart';
import '../settings/background_guide_page.dart';
import '../theme/theme.dart';
import 'recovery_actions.dart';
import 'safe_mode_actions.dart';

/// What the failure card says and which buttons it offers, derived from the native
/// classification. Pure, for tests.
class FailureCardModel {
  const FailureCardModel({
    required this.title,
    required this.body,
    required this.primary,
    required this.secondary,
    this.culprits = const [],
    this.detail,
    this.tone = StatusTone.error,
  });

  final String title;
  final String body;

  /// Plugin names worth suspecting.
  final List<String> culprits;

  /// The fatal or launch error line, displayed only in the log sheet.
  final String? detail;
  final FailureAction primary;
  final List<FailureAction> secondary;
  final StatusTone tone;

  static String _launchHint(
    String summary, {
    required bool tawcRecoveryAvailable,
    required bool engineRepairAvailable,
  }) {
    if (tawcRecoveryAvailable) return appL10n.phoneFailureTawcHint;
    if (summary ==
        '/usr/bin/env: error while loading shared libraries: libc.so.6: cannot open shared object file: No such file or directory') {
      return appL10n.engineGuestLibcMissing;
    }
    if (engineRepairAvailable && summary == 'ReferenceError: existsSync is not defined') {
      return appL10n.engineLocalScriptInvalid;
    }
    if (engineRepairAvailable && summary.contains('dsh-web-app/cordis.patch.yml: YAMLException:')) {
      return appL10n.engineBundledOverlayInvalid;
    }
    if (summary.contains('uv_thread_create(')) return appL10n.engineThreadStartFailed;
    // CrashClassifier keeps this assertion verbatim. PRoot versions use different source line numbers.
    if (summary.startsWith('./tracee/event.c:') && summary.endsWith('assertion "IS_IN_SYSENTER(tracee)" failed')) {
      return appL10n.engineProotTraceFailed;
    }
    return appL10n.phoneFailureLaunchHint;
  }

  /// [held]: the engine won't start by itself until someone says so ([EngineControl.shouldAutoStart]).
  static FailureCardModel of(
    RuntimeFailure f, {
    required bool lkgUseful,
    bool hasThirdPartyPlugins = false,
    bool held = false,
    bool tawcRecoveryAvailable = false,
    bool engineRepairAvailable = false,
    bool rootMaintenanceAvailable = false,
  }) {
    if (f.safeMode && f.kind.isFatal) {
      return FailureCardModel(
        title: appL10n.phoneFailureSafeStartup,
        body: appL10n.phoneFailureSafeStartupHint,
        detail: f.summary,
        primary: FailureAction.retry,
        secondary: [
          FailureAction.startNormal,
          if (rootMaintenanceAvailable) FailureAction.enterRootMaintenance,
          FailureAction.showLog,
        ],
      );
    }
    switch (f.kind) {
      case FailureKind.launchFailed:
        if (f.exitCode == 132 && f.summary == 'proot info: vpid 1: terminated with signal 4') {
          return FailureCardModel(
            title: appL10n.phoneFailureLaunch,
            body: appL10n.engineIllegalInstruction,
            detail: f.summary,
            primary: FailureAction.remote,
            secondary: const [FailureAction.retry, FailureAction.showLog],
          );
        }
        return FailureCardModel(
          title: appL10n.phoneFailureLaunch,
          body: _launchHint(
            f.summary ?? '',
            tawcRecoveryAvailable: tawcRecoveryAvailable,
            engineRepairAvailable: engineRepairAvailable,
          ),
          detail: f.causeUnknown ? null : f.summary,
          primary: tawcRecoveryAvailable ? FailureAction.retryWithTawcroot : FailureAction.retry,
          secondary: [
            if (tawcRecoveryAvailable) FailureAction.retry,
            if (engineRepairAvailable) FailureAction.reinstallEngine,
            // HarmonyOS: a safe run that couldn't launch can still go back to the person's own configuration.
            if (f.safeMode && f.causeUnknown) FailureAction.startNormal,
            if (rootMaintenanceAvailable) FailureAction.enterRootMaintenance,
            FailureAction.remote,
            FailureAction.showLog,
          ],
        );
      case FailureKind.killed:
        if (f.causeUnknown) {
          return _unclean(f, lkgUseful: lkgUseful, hasThirdPartyPlugins: hasThirdPartyPlugins, held: held);
        }
        return FailureCardModel(
          title: f.unconfirmedProcessExit ? appL10n.engineExitUnconfirmed : appL10n.phoneFailureKilled,
          body: !f.unconfirmedProcessExit
              ? appL10n.phoneFailureKilledHint
              : f.summary == null
              ? appL10n.engineExitUnconfirmedHint(f.exitCode)
              : appL10n.engineExitSignalHint,
          detail: f.unconfirmedProcessExit ? f.summary : null,
          primary: FailureAction.retry,
          secondary: const [FailureAction.background, FailureAction.showLog],
          tone: StatusTone.warn,
        );
      case FailureKind.noSpace:
        return FailureCardModel(
          title: appL10n.commonStorageFull,
          body: appL10n.phoneFailureNoSpaceHint,
          primary: FailureAction.retry,
          secondary: const [FailureAction.showLog],
        );
      case FailureKind.startupFailed:
      case FailureKind.crashedEarly:
      case FailureKind.crashedLate:
        final culprits = f.culprits;
        final title = switch (f.kind) {
          FailureKind.startupFailed => appL10n.phoneFailureStartup,
          FailureKind.crashedEarly => appL10n.phoneFailureCrashedEarly,
          _ => appL10n.phoneFailureCrashedLate,
        };
        final cause = culprits.isNotEmpty
            ? appL10n.phoneFailurePlugins(culprits.take(2).join(appL10n.phonePluginQuoteSeparator))
            : f.requiredRows.isNotEmpty
            ? appL10n.phoneFailureRequired(f.requiredRows.take(3).join(appL10n.phoneListSeparator))
            : appL10n.phoneFailureFatal;
        return FailureCardModel(
          title: title,
          body: cause,
          culprits: culprits,
          detail: f.summary,
          primary: lkgUseful ? FailureAction.restoreLkg : FailureAction.enterSafe,
          secondary: lkgUseful
              ? [
                  if (hasThirdPartyPlugins) FailureAction.disableThirdParty,
                  FailureAction.enterSafe,
                  FailureAction.showLog,
                  FailureAction.retry,
                  if (rootMaintenanceAvailable && f.kind != FailureKind.crashedLate) FailureAction.enterRootMaintenance,
                ]
              : [
                  if (hasThirdPartyPlugins) FailureAction.disableThirdParty,
                  FailureAction.retry,
                  FailureAction.showLog,
                  if (rootMaintenanceAvailable && f.kind != FailureKind.crashedLate) FailureAction.enterRootMaintenance,
                ],
        );
    }
  }

  /// HarmonyOS's engine runs in the app's process, so a configuration that breaks it
  /// reads the same as the system reclaiming the app, and its failures are only
  /// ever this or [FailureKind.launchFailed]. The ways out are on offer either way;
  /// they come first once it has happened enough that the engine waits.
  static FailureCardModel _unclean(
    RuntimeFailure f, {
    required bool lkgUseful,
    required bool hasThirdPartyPlugins,
    required bool held,
  }) {
    final rescue = [
      if (lkgUseful) FailureAction.restoreLkg,
      if (hasThirdPartyPlugins) FailureAction.disableThirdParty,
      FailureAction.enterSafe,
    ];
    final (primary, rest) = f.safeMode
        ? (FailureAction.retry, const [FailureAction.startNormal])
        : held
        ? (rescue.first, [...rescue.skip(1), FailureAction.retry])
        : (FailureAction.retry, rescue);
    return FailureCardModel(
      title: appL10n.harmonyFailureUnclean,
      body: appL10n.harmonyFailureUncleanHint,
      primary: primary,
      secondary: [...rest, FailureAction.background, FailureAction.showLog],
      tone: StatusTone.warn,
    );
  }
}

enum FailureAction {
  restoreLkg,
  disableThirdParty,
  enterSafe,
  enterRootMaintenance,
  retry,
  retryWithTawcroot,
  reinstallEngine,
  startNormal,
  background,
  remote,
  showLog;

  String get label => switch (this) {
    FailureAction.restoreLkg => appL10n.phoneFailureRestore,
    FailureAction.disableThirdParty => appL10n.phoneFailureDisableThirdParty,
    FailureAction.enterSafe => appL10n.phoneFailureEnterSafe,
    FailureAction.enterRootMaintenance => appL10n.fileSharingFailureAction,
    FailureAction.retry => appL10n.commonRetry,
    FailureAction.retryWithTawcroot => appL10n.phoneFailureRetryWithTawcroot,
    FailureAction.reinstallEngine => appL10n.phoneFailureReinstallEngine,
    FailureAction.startNormal => appL10n.phoneFailureStartNormal,
    FailureAction.background => appL10n.phoneEngineKeepAlive,
    FailureAction.remote => appL10n.commonRemoteHost,
    FailureAction.showLog => appL10n.commonViewLogs,
  };
}

/// An interrupted HarmonyOS boot record can just mean the OS reclaimed the
/// app. With manual start, leave that first notice on the engine page. A
/// current process exit carries an error or launch failure and stays visible.
final homeEngineFailureProvider = Provider<bool>((ref) {
  final status = ref.watch(localRuntimeProvider.select((s) => s.status));
  if (!EngineFailureCard.visibleFor(status)) return false;
  final failure = status.failure!;
  final uncleanBoot =
      failure.kind == FailureKind.killed &&
      failure.causeUnknown &&
      !failure.safeMode &&
      failure.exitCode == 0 &&
      status.error == null &&
      status.launchFailureReason == null &&
      status.strikes < 2 &&
      EngineControl.shouldAutoStart(status);
  return !uncleanBoot || ref.watch(settingsProvider.select((s) => s.autoStartLocal));
});

/// Card for an engine that stopped on its own: why, and what to do about it. Renders
/// nothing unless there is a failure and the engine is idle, so it can be dropped into
/// any screen (engine page, sessions drawer empty state, chat).
class EngineFailureCard extends ConsumerWidget {
  const EngineFailureCard({super.key, this.padding = EdgeInsets.zero});

  final EdgeInsetsGeometry padding;

  static bool visibleFor(RuntimeStatus status) =>
      status.failure != null &&
      !isLocalStartupFailure(status) &&
      (status.phase == RuntimePhase.error || status.phase == RuntimePhase.installed);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final status = ref.watch(localRuntimeProvider.select((s) => s.status));
    final failure = status.failure;
    if (failure == null || !visibleFor(status)) return const SizedBox.shrink();
    final held = !EngineControl.shouldAutoStart(status);
    final lkg = (failure.kind.isFatal || failure.causeUnknown) && !failure.safeMode
        ? ref.watch(lastKnownGoodProvider).value
        : null;
    final thirdParty = (failure.kind.isFatal || failure.causeUnknown) && !failure.safeMode
        ? ref.watch(thirdPartyPluginsProvider).value ?? const <String>[]
        : const <String>[];
    final rootMaintenanceAvailable =
        ref.watch(androidSystemFeaturesProvider) && status.safShareAvailable && !status.rootMaintenanceEnabled;
    final model = FailureCardModel.of(
      failure,
      lkgUseful: lkg?.useful ?? false,
      hasThirdPartyPlugins: thirdParty.isNotEmpty,
      held: held,
      tawcRecoveryAvailable: status.tawcRecoveryAvailable,
      engineRepairAvailable:
          ref.watch(operatingSystemProvider) == 'android' && SafeModeActions.canReinstallEngine(status),
      rootMaintenanceAvailable: rootMaintenanceAvailable,
    );
    final hazards = failure.safeMode && failure.kind.isFatal
        ? ref.watch(safePreflightProvider).value ?? const <SafeHazard>[]
        : const <SafeHazard>[];
    final theme = Theme.of(context);
    final colors = DshColors.of(context);

    void run(FailureAction action) {
      switch (action) {
        case FailureAction.restoreLkg:
          unawaited(SafeModeActions.restoreLastKnownGood(context));
        case FailureAction.disableThirdParty:
          unawaited(SafeModeActions.disableThirdPartyPlugins(context));
        case FailureAction.enterSafe:
          unawaited(SafeModeActions.enter(context));
        case FailureAction.enterRootMaintenance:
          unawaited(FileSharingActions.enableRootMaintenance(context));
        case FailureAction.retry:
          unawaited(SafeModeActions.retry(context));
        case FailureAction.retryWithTawcroot:
          unawaited(SafeModeActions.retryWithTawcroot(context));
        case FailureAction.reinstallEngine:
          unawaited(SafeModeActions.reinstallEngine(context));
        case FailureAction.startNormal:
          unawaited(SafeModeActions.startNormal(context));
        case FailureAction.showLog:
          unawaited(SafeModeActions.showFailureLog(context, summary: model.detail));
        case FailureAction.background:
          unawaited(Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => const BackgroundGuidePage())));
        case FailureAction.remote:
          unawaited(Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => const RemoteScreen())));
      }
    }

    return Padding(
      padding: padding,
      child: GlassSurface(
        tier: GlassTier.card,
        borderRadius: AppShape.radiusLg,
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                AnimatedStatusDot(tone: model.tone, size: 8),
                const SizedBox(width: 10),
                Expanded(child: Text(model.title, style: theme.textTheme.titleMedium)),
                Text(
                  SafeModeActions.formatWhen(failure.at),
                  style: AppType.tabular(theme.textTheme.labelSmall!.copyWith(color: colors.textTertiary)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(model.body, style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
            // Where there is no safe mode to fall back on, this is what two in a row do.
            if (failure.causeUnknown && held) ...[
              const SizedBox(height: 8),
              Text(
                l10n.harmonyFailureHeld,
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ],
            for (final h in hazards) ...[
              const SizedBox(height: 10),
              Text(h.path, style: AppType.monoLabel(color: colors.textTertiary)),
              Text(
                h.kind == 'homePatch' ? l10n.phoneFailureGlobalPatch : l10n.phoneFailureEnvironment,
                style: theme.textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 14),
            RecoveryActions(
              primaryLabel: hazards.isNotEmpty ? SafeModeActions.moveAsideLabel(hazards) : model.primary.label,
              onPrimary: hazards.isNotEmpty
                  ? () => unawaited(SafeModeActions.moveAsideAndRetry(context, hazards))
                  : () => run(model.primary),
              secondary: [
                for (final action in model.secondary)
                  if (action != FailureAction.showLog) (label: action.label, onPressed: () => run(action)),
              ],
              onLog: () => run(FailureAction.showLog),
              onExport: () => unawaited(showDiagnosticsExportSheet(context)),
            ),
          ],
        ),
      ),
    );
  }
}

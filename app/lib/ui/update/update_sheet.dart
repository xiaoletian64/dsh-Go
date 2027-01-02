import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData, PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/root_state.dart' show localRootUnlockedProvider;
import '../../state/star_prompt.dart' show starPromptGateProvider, starPromptProvider;
import '../../state/update_state.dart';
import '../../update/release.dart' show releaseNotesFor;
import '../../update/privileged_installer.dart';
import '../../update/update_config.dart';
import '../chat/render/markdown_body.dart';
import '../common/app_sheet.dart';
import '../common/confirm_dialog.dart';
import '../common/empty_view.dart';
import '../common/risk_notice.dart';
import '../common/sheet_title_bar.dart';
import '../common/smooth_size.dart';
import '../settings/settings_widgets.dart' show SettingsSection, SettingsTile;
import '../shell/brand_mark.dart';
import '../star/star_prompt_dialog.dart' show openStarProject;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../common/brief_notice.dart';
import 'update_route_section.dart';

/// The update offer: version, size, notes, and the download → install flow
/// (progress lives in [appUpdateProvider], so closing the sheet doesn't stop it).
Future<void> showUpdateSheet(BuildContext context) =>
    showAppSheet<void>(context, isScrollControlled: true, builder: (_) => const UpdateSheet());

/// Looks for an update on request (设置 → 关于): opens the sheet when there is
/// one, otherwise says so in a snack bar.
Future<void> checkForUpdates(BuildContext context, WidgetRef ref) async {
  final controller = ref.read(appUpdateProvider.notifier);
  await controller.ready;
  if (!context.mounted) return;
  final update = ref.read(appUpdateProvider);
  if (update.hasSelfUpdateResult || (update.busy && update.hasUpdate)) return showUpdateSheet(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final phase = await controller.check();
  if (!context.mounted) return;
  switch (phase) {
    case UpdateCheckPhase.available:
      await showUpdateSheet(context);
    case UpdateCheckPhase.upToDate:
      messenger?.showBriefNotice(context.l10n.updateUpToDate);
    case UpdateCheckPhase.unavailable:
      messenger?.showSnackBar(SnackBar(content: Text(context.l10n.updateCheckUnavailable)));
    case UpdateCheckPhase.idle || UpdateCheckPhase.checking:
  }
}

/// "180.1 MB".
String formatUpdateSize(int bytes) => '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';

/// What went wrong, for the person: (title, explanation).
(String, String) describeUpdateProblem(UpdateProblem problem, {int? size, String? installErrorCode}) => switch (problem) {
  UpdateProblem.network => (appL10n.updateDownloadInterrupted, appL10n.updateDownloadInterruptedMessage),
  UpdateProblem.unavailable => (appL10n.updateDownloadUnavailable, appL10n.updateDownloadUnavailableMessage),
  UpdateProblem.checksum => (appL10n.updateChecksumFailed, appL10n.updateChecksumFailedMessage),
  UpdateProblem.noChecksum => (appL10n.updateChecksumMissing, appL10n.updateChecksumMissingMessage),
  UpdateProblem.storage => (appL10n.updateStorageWriteFailed, appL10n.updateStorageWriteFailedMessage),
  UpdateProblem.noSpace => (
    appL10n.commonStorageFull,
    size == null ? appL10n.updateFreeSpaceRetry : appL10n.updateSpaceRequired(formatUpdateSize(size * 2)),
  ),
  UpdateProblem.permissionUnavailable => (appL10n.updateSettingsOpenFailed, appL10n.updateSettingsOpenFailedMessage),
  UpdateProblem.installCancelled => (appL10n.updateInstallCancelled, appL10n.updateInstallCancelledMessage),
  UpdateProblem.installUnconfirmed => (appL10n.updateInstallUnconfirmed, appL10n.updateInstallUnconfirmedMessage),
  UpdateProblem.signature => (appL10n.updateSignatureMismatch, appL10n.updateSignatureMismatchMessage),
  UpdateProblem.signatureUnavailable => (appL10n.updateSignatureUnavailable, appL10n.updateSignatureUnavailableMessage),
  UpdateProblem.notDsh => (appL10n.updateWrongPackage, appL10n.updateWrongPackageMessage),
  UpdateProblem.downgrade => (appL10n.updateDowngradeBlocked, appL10n.updateDowngradeBlockedMessage),
  UpdateProblem.incompatible => (appL10n.updateIncompatible, appL10n.updateIncompatibleMessage),
  UpdateProblem.invalid when installErrorCode == AppUpdateState.apkInspectionFailedCode => (
    appL10n.updatePackageCorrupt,
    appL10n.updatePackageUnreadableMessage,
  ),
  UpdateProblem.invalid => (appL10n.updatePackageCorrupt, appL10n.updatePackageCorruptMessage),
  UpdateProblem.blocked => (appL10n.updateInstallBlocked, appL10n.updateInstallBlockedMessage),
  UpdateProblem.installFailed => (appL10n.updateInstallIncomplete, appL10n.updateInstallIncompleteMessage),
};

/// Use the release page as the primary action for package conflicts and system blocks.
const _showReleasePage = {
  UpdateProblem.blocked,
  UpdateProblem.signature,
  UpdateProblem.signatureUnavailable,
  UpdateProblem.notDsh,
  UpdateProblem.noChecksum,
  UpdateProblem.incompatible,
  UpdateProblem.downgrade,
};

/// The verified package is still available to retry after the user resolves an installation problem.
const _installProblems = {UpdateProblem.installFailed, UpdateProblem.blocked};

/// An install that was cancelled, or whose result never came back: the package is ready again.
const _installUnfinished = {UpdateProblem.installCancelled, UpdateProblem.installUnconfirmed};

String _date(DateTime t) {
  final local = t.toLocal();
  return '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')}';
}

class UpdateSheet extends ConsumerStatefulWidget {
  const UpdateSheet({super.key});

  @override
  ConsumerState<UpdateSheet> createState() => _UpdateSheetState();
}

class _UpdateSheetState extends ConsumerState<UpdateSheet> {
  final _adbPort = TextEditingController();

  @override
  void dispose() {
    _adbPort.dispose();
    super.dispose();
  }

  int? get _port => int.tryParse(_adbPort.text);
  bool get _validPort => _adbPort.text.isEmpty || (_port != null && _port! >= 1 && _port! <= 65535);

  /// The route on screen: a Root route left behind by a removed Root plugin
  /// reads as the normal installer (the controller drops it too once idle).
  UpdateInstallRoute _route(AppUpdateState update) =>
      update.installRoute == UpdateInstallRoute.root && !ref.read(localRootUnlockedProvider)
      ? UpdateInstallRoute.system
      : update.installRoute;

  Future<void> _submitInstall({bool retry = false}) async {
    if (!mounted) return;
    final update = ref.read(appUpdateProvider);
    if (update.busy || update.loadingInstallStatus) return;
    final route = _route(update);
    if (route == UpdateInstallRoute.shizuku &&
        update.privilegedStatus.shizukuUid != null && update.privilegedStatus.shizukuUid != 2000) {
      return;
    }
    final rawPort = route == UpdateInstallRoute.adb ? _adbPort.text : '';
    final port = rawPort.isEmpty ? null : int.tryParse(rawPort);
    // A queued callback may run before the invalid input disables its button.
    if (rawPort.isNotEmpty && (port == null || port < 1 || port > 65535)) return;
    if (route == UpdateInstallRoute.root && (!await confirmRisk(context, RiskNotices.selfUpdateRoot) || !mounted)) return;
    final controller = ref.read(appUpdateProvider.notifier);
    if (retry) {
      unawaited(controller.retry(port: port));
    } else {
      unawaited(controller.install(route: route, port: port));
    }
  }

  static const _buttonSize = Size.fromHeight(48);
  static const _buttonPadding = EdgeInsets.symmetric(horizontal: 12);

  /// 「导出安装包」: says what signing by hand costs, then copies the verified
  /// download into `Download/DSH-Go` and shows where it landed.
  Future<void> _exportApk() async {
    final l10n = appL10n;
    final save = await showConfirm(
      context,
      title: l10n.updateExportApkTitle,
      body: l10n.updateExportApkMessage,
      action: l10n.updateExportApk,
    );
    if (!save || !mounted) return;
    final where = await ref.read(appUpdateProvider.notifier).exportApk();
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          where == null
              ? l10n.updateExportApkFailed
              // `Download/DSH-Go/x.apk`, named as the rest of the app names it.
              : l10n.updateExportApkDone(where.replaceFirst(RegExp(r'^Download/'), '')),
        ),
      ),
    );
  }

  Future<void> _copyText(BuildContext context, String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (context.mounted) showBriefNotice(context, context.l10n.commonCopied);
    } on PlatformException {
      if (context.mounted) showBriefNotice(context, context.l10n.commonFailedTryAgain);
    }
  }

  Future<void> _openPage(BuildContext context, Uri? page) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final uri = page ?? githubReleasesPage;
    final ok = await launchUrl(uri, mode: LaunchMode.externalApplication).catchError((_) => false);
    if (!ok) messenger?.showSnackBar(SnackBar(content: Text(appL10n.updateBrowserOpenFailed(uri.host, uri.path))));
  }

  @override
  Widget build(BuildContext context) {
    // The download you watched came through and checked out: ready to install.
    ref.listen(appUpdateProvider.select((u) => u.task), (prev, next) {
      if (next == UpdateTaskPhase.ready && (prev == UpdateTaskPhase.downloading || prev == UpdateTaskPhase.verifying)) {
        Feel.finished();
      }
    });
    final l10n = context.l10n;
    final update = ref.watch(appUpdateProvider);
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final latest = update.latest;
    if (latest == null) {
      // The offer went away (installed elsewhere, or a check found nothing newer).
      return SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(l10n.updateCheck),
            if (_selfUpdateStatus(context, update) case final status?)
              Padding(
                padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 8, SheetTitleBar.inset, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  spacing: 16,
                  children: [
                    status,
                    if (update.selfUpdate.unresolved) ...[
                      Text(
                        l10n.updateCurrentVersion(update.current.name),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                      ),
                      _pendingActions(context, update),
                    ],
                  ],
                ),
              )
            else
              EmptyView(
                icon: AppIcons.completed,
                title: l10n.updateUpToDateVersion(update.current.name),
                compact: true,
                padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 8, SheetTitleBar.inset, 32),
              ),
          ],
        ),
      );
    }
    // The patch's size when one applies: what the download really is.
    final size = update.downloadSize;
    // Allow verification before granting install permission, as well as after a system warning.
    final apkReference = switch (update.task) {
      UpdateTaskPhase.ready || UpdateTaskPhase.needsPermission || UpdateTaskPhase.failed => update.apkReference,
      _ => null,
    };
    final facts = [
      l10n.updateCurrentVersion(update.current.name),
      ?(size == null ? null : formatUpdateSize(size)),
      ?(latest.publishedAt == null ? null : _date(latest.publishedAt!)),
    ].join(' · ');

    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetTitleBar(
            update.checkFailure == null ? l10n.updateNewVersionFound : l10n.updateTileUnavailable,
            actions: [
              if (update.installerLink case final installer?) ...[
                if (update.task != UpdateTaskPhase.failed || !_showReleasePage.contains(update.problem))
                  SheetIconButton(
                    icon: AppIcons.openExternal,
                    tooltip: l10n.updateOpenReleasePage,
                    onPressed: () => _openPage(context, update.releasePage),
                  ),
                SheetIconButton(
                  icon: AppIcons.copy,
                  tooltip: l10n.updateCopyDownloadLink,
                  onPressed: () => _copyText(context, installer.toString()),
                ),
              ],
            ],
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      const BrandMark(size: 52, tile: true),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    update.desktopInstaller ? 'DSH Go ${latest.version.name}' : 'DSH ${latest.version.name}',
                                    style: theme.textTheme.titleLarge,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                if (update.desktopInstaller) ...[
                                  const SizedBox(width: 8),
                                  DecoratedBox(
                                    decoration: ShapeDecoration(
                                      color: theme.colorScheme.primary.withValues(alpha: 0.12),
                                      shape: AppShape.pill,
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                      child: Text(
                                        '${update.current.name} → ${latest.version.name}',
                                        style: AppType.tabular(
                                          theme.textTheme.labelSmall!.copyWith(
                                            color: theme.colorScheme.primary,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 2),
                            Text(facts, style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary)),
                            if (latest.apkFor(update.flavor)?.runtimeVersion case final runtime?)
                              Text(
                                '${l10n.phoneEngineRuntime} · $runtime',
                                style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  // What goes on changes while the sheet is open; the notes below move along.
                  SmoothSize(
                    duration: AppMotion.of(context, AppMotion.standard),
                    curve: AppMotion.std,
                    alignment: Alignment.topCenter,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_status(context, update) case final status?) ...[status, const SizedBox(height: 16)],
                        if (_choosesRoute(update)) ...[
                          UpdateRouteSection(
                            update: update,
                            route: _route(update),
                            port: _adbPort,
                            validPort: _validPort,
                            onPortChanged: () => setState(() {}),
                          ),
                          const SizedBox(height: 16),
                        ],
                        if (_packageRows(context, update, apkReference) case final rows when rows.isNotEmpty) ...[
                          SheetGroup(margin: EdgeInsets.zero, children: rows),
                          const SizedBox(height: 16),
                        ],
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
                    child: Text(l10n.updateReleaseNotes, style: SettingsSection.titleStyle(context)),
                  ),
                  SheetGroup(
                    margin: EdgeInsets.zero,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                        // Full width, so the notes start at 16 however short they are.
                        child: SizedBox(
                          width: double.infinity,
                          // In the app's language only (Chinese when the
                          // release has none in it).
                          child: switch (releaseNotesFor(latest, Localizations.localeOf(context).languageCode)) {
                            '' => Text(l10n.updateNoReleaseNotes, style: theme.textTheme.bodyMedium),
                            final notes => MarkdownBody(text: notes, selectable: false),
                          },
                        ),
                      ),
                    ],
                  ),
                  if (!update.noticeOnly &&
                      update.problem != UpdateProblem.signature &&
                      update.problem != UpdateProblem.signatureUnavailable)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
                      child: Text(
                        l10n.updateInstallKeepsData,
                        style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 16, SheetTitleBar.inset, 8),
            child: _actions(context, ref, update),
          ),
        ],
      ),
    );
  }

  bool _choosesRoute(AppUpdateState update) =>
      !update.desktopInstaller &&
      !update.busy &&
      (update.task == UpdateTaskPhase.ready ||
          update.task == UpdateTaskPhase.needsPermission ||
          update.task == UpdateTaskPhase.failed && _installProblems.contains(update.problem));

  /// What else can be done with the package already here.
  List<Widget> _packageRows(BuildContext context, AppUpdateState update, String? apkReference) {
    final l10n = context.l10n;
    final controller = ref.read(appUpdateProvider.notifier);
    final ready = update.task == UpdateTaskPhase.ready;
    final failed = update.task == UpdateTaskPhase.failed;
    // Android can also open the verified APK with the user's installer.
    final systemInstaller =
        _route(update) == UpdateInstallRoute.system &&
        (ready && (_installUnfinished.contains(update.problem) || update.apkHere && !update.desktopInstaller) ||
            failed && update.problem == UpdateProblem.installFailed);
    return [
      if (systemInstaller)
        SettingsTile(
          key: const ValueKey('update-system-installer'),
          title: update.desktopInstaller ? l10n.updateDesktopOpenInstaller : l10n.updateInstallWithSystem,
          onTap: () async {
            final messenger = ScaffoldMessenger.maybeOf(context);
            if (!await controller.installWithSystem() && mounted && ref.read(appUpdateProvider).task == update.task) {
              messenger?.showSnackBar(SnackBar(content: Text(appL10n.updateSystemInstallerFailed)));
            }
          },
        ),
      // The verified package is still here: it can be saved to sign by hand (Android only).
      if (update.apkHere && !update.desktopInstaller && (ready || failed))
        SettingsTile(
          key: const ValueKey('update-export-apk'),
          title: l10n.updateExportApk,
          onTap: () => unawaited(_exportApk()),
        ),
      if (apkReference != null)
        SettingsTile(
          title: l10n.updateCopyApkDetails,
          chevron: false,
          onTap: () => _copyText(context, apkReference),
        ),
    ];
  }

  Widget? _selfUpdateStatus(BuildContext context, AppUpdateState update) {
    final pending = update.selfUpdate;
    if (pending.state == SelfUpdatePendingState.none) return null;
    final l10n = context.l10n;
    final colors = DshColors.of(context);
    final verified = pending.verified;
    final (title, message) = switch (pending.state) {
      SelfUpdatePendingState.pending => (l10n.selfUpdatePendingTitle, l10n.selfUpdatePendingMessage),
      SelfUpdatePendingState.unknown => (l10n.selfUpdateUnknownTitle, l10n.selfUpdateUnknownMessage),
      SelfUpdatePendingState.installed || SelfUpdatePendingState.superseded => (
        l10n.selfUpdateVerifiedTitle, l10n.selfUpdateVerifiedVersion(update.current.name, update.current.build ?? 0),
      ),
      _ => (l10n.selfUpdateFailedTitle, l10n.selfUpdateFailedMessage),
    };
    return _Notice(
      icon: verified ? AppIcons.completed : AppIcons.info,
      background: verified ? colors.successContainer : colors.warningContainer,
      foreground: verified ? colors.onSuccessContainer : colors.onWarningContainer,
      title: title,
      text: [message, if (pending.errorCode case final code?) l10n.selfUpdateErrorCode(code)].join('\n'),
    );
  }

  Widget? _status(BuildContext context, AppUpdateState update) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final scheme = theme.colorScheme;
    if (update.noticeOnly) {
      return _Notice(
        icon: AppIcons.info,
        background: colors.infoContainer,
        foreground: colors.onInfoContainer,
        title: l10n.harmonyUpdateNoticeTitle,
        text: update.noticePage == null ? l10n.harmonyUpdateNoticeNoPage : l10n.harmonyUpdateNoticeText,
      );
    }
    if (_selfUpdateStatus(context, update) case final status?) return status;
    if (update.asset == null) {
      final abi = update.flavor?.name;
      return _Notice(
        icon: AppIcons.info,
        background: colors.infoContainer,
        foreground: colors.onInfoContainer,
        title: l10n.updateNoCompatiblePackage,
        text: abi == null ? l10n.updateNoPackage : l10n.updateNoAbiPackage(abi),
      );
    }
    switch (update.task) {
      case UpdateTaskPhase.downloading:
        final progress = update.progress;
        final amount = update.total == null
            ? formatUpdateSize(update.received)
            : '${formatUpdateSize(update.received)} / ${formatUpdateSize(update.total!)}';
        return _Progress(
          title: progress == null ? l10n.updateDownloading : l10n.updateDownloadingPercent((progress * 100).floor()),
          trailing: amount,
          value: progress,
          note: [
            if (update.source case final source?) l10n.updateDownloadSource(source),
            l10n.updateDownloadInBackgroundNote,
          ].join(' · '),
        );
      case UpdateTaskPhase.verifying:
        return _Progress(title: l10n.updateVerifyingPackage, note: l10n.updateVerifyingPackageNote);
      case UpdateTaskPhase.installing:
        return _Progress(
          title: l10n.updateInstalling,
          note: update.desktopInstaller
              ? l10n.updateDesktopInstallingNote
              : switch (update.installRoute) {
                  UpdateInstallRoute.system => l10n.updateConfirmInstallNote,
                  UpdateInstallRoute.root => l10n.selfUpdateRootHint,
                  _ => l10n.selfUpdateNativeConfirm,
                },
        );
      case UpdateTaskPhase.ready:
        final unfinished = _installUnfinished.contains(update.problem);
        final (title, text) = unfinished
            ? describeUpdateProblem(update.problem!)
            : (l10n.updatePackageDownloaded, l10n.updateReadyToInstall);
        return _Notice(
          icon: unfinished ? AppIcons.info : AppIcons.completed,
          background: unfinished ? scheme.surfaceContainerHighest : colors.successContainer,
          foreground: unfinished ? scheme.onSurfaceVariant : colors.onSuccessContainer,
          title: title,
          text: text,
        );
      case UpdateTaskPhase.needsPermission:
        final unavailable = update.problem == UpdateProblem.permissionUnavailable;
        final (title, text) = unavailable
            ? describeUpdateProblem(UpdateProblem.permissionUnavailable)
            : (l10n.updateAllowInstall, l10n.updateAllowInstallMessage);
        return _Notice(
          icon: AppIcons.permissions,
          background: colors.warningContainer,
          foreground: colors.onWarningContainer,
          title: title,
          text: text,
        );
      case UpdateTaskPhase.failed:
        final (title, text) = describeUpdateProblem(
          update.problem ?? UpdateProblem.installFailed,
          size: update.asset?.size,
          installErrorCode: update.installErrorCode,
        );
        return _Notice(
          icon: AppIcons.error,
          background: colors.dangerContainer,
          foreground: colors.onDangerContainer,
          title: title,
          text: [text, if (update.installErrorCode case final code?) l10n.selfUpdateErrorCode(code)].join('\n'),
        );
      case UpdateTaskPhase.idle:
        return null;
    }
  }

  Widget _pair(String secondary, VoidCallback? onSecondary, String primary, VoidCallback? onPrimary) => Row(
    children: [
      Expanded(child: _quiet(secondary, onSecondary)),
      const SizedBox(width: 12),
      Expanded(
        child: FilledButton(
          style: FilledButton.styleFrom(minimumSize: _buttonSize, padding: _buttonPadding),
          onPressed: onPrimary,
          child: Text(primary, textAlign: TextAlign.center),
        ),
      ),
    ],
  );

  /// The other button, as in [ConfirmDialog]: a light fill, no outline.
  Widget _quiet(String label, VoidCallback? onPressed) {
    final ink = Theme.of(context).colorScheme.onSurface;
    return FilledButton(
      style: FilledButton.styleFrom(
        minimumSize: _buttonSize,
        padding: _buttonPadding,
        foregroundColor: ink,
        backgroundColor: ink.withValues(alpha: 0.06),
      ),
      onPressed: onPressed,
      child: Text(label, textAlign: TextAlign.center),
    );
  }

  /// An install whose result isn't known: look it up, or (the system asks first) stop waiting.
  Widget _pendingActions(BuildContext context, AppUpdateState update) {
    final l10n = context.l10n;
    final controller = ref.read(appUpdateProvider.notifier);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _pair(
          l10n.commonClose,
          () => Navigator.of(context).pop(),
          l10n.selfUpdateReadResult,
          () => unawaited(controller.reconcileSelfUpdate()),
        ),
        if (update.selfUpdate.state == SelfUpdatePendingState.unknown && update.selfUpdate.canAcknowledge)
          TextButton(
            key: const ValueKey('update-end-waiting'),
            onPressed: update.loadingInstallStatus ? null : () => unawaited(controller.acknowledgeUnknownSelfUpdate()),
            child: Text(l10n.selfUpdateEndWaiting),
          ),
      ],
    );
  }

  Widget _actions(BuildContext context, WidgetRef ref, AppUpdateState update) {
    final l10n = context.l10n;
    final controller = ref.read(appUpdateProvider.notifier);
    void close() => Navigator.of(context).pop();
    final page = update.releasePage;

    Widget busy(String label) => FilledButton(
      style: FilledButton.styleFrom(minimumSize: _buttonSize),
      onPressed: null,
      child: Text(label),
    );

    // HarmonyOS only offers the release page, and only one the feed really names.
    if (update.noticeOnly) {
      final notice = update.noticePage;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (notice == null)
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: _buttonSize),
              onPressed: close,
              child: Text(l10n.commonClose),
            )
          else
            _pair(l10n.commonLater, close, l10n.updateOpenReleasePage, () => unawaited(_openPage(context, notice))),
          if (!update.isSkipped)
            TextButton(
              onPressed: () {
                unawaited(controller.skipLatest());
                close();
              },
              child: Text(l10n.updateSkipVersion),
            ),
        ],
      );
    }
    if (update.selfUpdate.unresolved) return _pendingActions(context, update);
    if (update.asset == null) {
      return _pair(l10n.commonLater, close, l10n.updateOpenReleasePage, () => unawaited(_openPage(context, page)));
    }
    switch (update.task) {
      case UpdateTaskPhase.idle:
        // Public builds also ask for a star here, until the star prompt is answered.
        final askStar = ref.watch(starPromptGateProvider) && !ref.watch(starPromptProvider).finished;
        void star() => unawaited(
          openStarProject(ProviderScope.containerOf(context, listen: false), ScaffoldMessenger.maybeOf(context)),
        );
        const tight = EdgeInsets.symmetric(horizontal: 8);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (askStar)
              Row(
                children: [
                  Expanded(child: _quiet(l10n.commonLater, close)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      key: const ValueKey('update-star'),
                      style: FilledButton.styleFrom(minimumSize: _buttonSize, padding: tight),
                      onPressed: star,
                      icon: const Icon(AppIcons.starProject, size: 18),
                      label: Text(l10n.updateStarProject),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton(
                      style: FilledButton.styleFrom(minimumSize: _buttonSize, padding: tight),
                      onPressed: () => unawaited(controller.startDownload()),
                      child: Text(l10n.updateUpdateNow),
                    ),
                  ),
                ],
              )
            else
              _pair(l10n.commonLater, close, l10n.updateUpdateNow, () => unawaited(controller.startDownload())),
            if (!update.isSkipped)
              TextButton(
                onPressed: () {
                  unawaited(controller.skipLatest());
                  close();
                },
                child: Text(l10n.updateSkipVersion),
              ),
          ],
        );
      case UpdateTaskPhase.downloading:
        return _pair(l10n.updateCancelDownload, controller.cancelDownload, l10n.updateDownloadInBackground, close);
      case UpdateTaskPhase.verifying:
        return busy(l10n.updateVerifying);
      case UpdateTaskPhase.installing:
        return busy(l10n.updateInstallingBusy);
      case UpdateTaskPhase.ready:
        final route = _route(update);
        final unsupportedUid = route == UpdateInstallRoute.shizuku &&
            update.privilegedStatus.shizukuUid != null && update.privilegedStatus.shizukuUid != 2000;
        final installLabel = update.desktopInstaller ? l10n.updateDesktopInstallRestart : l10n.commonInstall;
        return _pair(
          l10n.commonLater,
          close,
          installLabel,
          update.loadingInstallStatus || !_validPort || unsupportedUid ? null : () => _submitInstall(),
        );
      case UpdateTaskPhase.needsPermission:
        if (_route(update) != UpdateInstallRoute.system) {
          return _pair(l10n.commonLater, close, l10n.commonInstall,
            update.loadingInstallStatus || !_validPort ? null :
              () => _submitInstall());
        }
        return _pair(
          l10n.commonLater,
          close,
          l10n.updateOpenPermissionSettings,
          () => unawaited(controller.requestInstallPermission()),
        );
      case UpdateTaskPhase.failed:
        final retryInstall = update.loadingInstallStatus || !_validPort ? null : () => _submitInstall(retry: true);
        if (_showReleasePage.contains(update.problem)) {
          final blocked = update.problem == UpdateProblem.blocked;
          return _pair(
            blocked ? l10n.commonRetry : l10n.commonClose,
            blocked ? retryInstall : close,
            l10n.updateOpenReleasePage,
            () => unawaited(_openPage(context, page)),
          );
        }
        return _pair(l10n.commonLater, close, l10n.commonRetry, retryInstall);
    }
  }
}

/// Tinted box: icon, title, explanation.
class _Notice extends StatelessWidget {
  const _Notice({
    required this.icon,
    required this.background,
    required this.foreground,
    required this.title,
    required this.text,
  });

  final IconData icon;
  final Color background;
  final Color foreground;
  final String title;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: ShapeDecoration(color: background, shape: Squircle.border(AppShape.md)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(icon, size: 20, color: foreground),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: theme.textTheme.titleSmall?.copyWith(color: foreground)),
                  const SizedBox(height: 2),
                  Text(text, style: theme.textTheme.bodyMedium?.copyWith(color: foreground, height: 1.5)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Title, optional amount, a thin bar (indeterminate when [value] is null), note.
class _Progress extends StatelessWidget {
  const _Progress({required this.title, required this.note, this.trailing, this.value});

  final String title;
  final String? trailing;
  final double? value;
  final String note;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: Text(title, style: theme.textTheme.titleSmall)),
            if (trailing case final trailing?)
              Text(trailing, style: AppType.monoLabel(color: theme.colorScheme.onSurfaceVariant)),
          ],
        ),
        const SizedBox(height: 8),
        ClipRRect(
          borderRadius: AppShape.radiusXs,
          child: LinearProgressIndicator(value: value, minHeight: 4),
        ),
        const SizedBox(height: 8),
        Text(note, style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary)),
      ],
    );
  }
}

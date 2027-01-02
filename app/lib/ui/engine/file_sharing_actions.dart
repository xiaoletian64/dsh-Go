import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../runtime/runtime_state.dart';
import '../../state/engine_control.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/confirm_dialog.dart';
import '../phone/phone_form_sheet.dart' show PhoneTextSheet;
import '../settings/settings_widgets.dart';

/// Shared dialogs and controller calls for Android SAF directory sharing and
/// rootfs maintenance mode (settings, banners, and startup failure cards).
abstract final class FileSharingActions {
  static String describeError(L10n l10n, Object error) => switch (error) {
    MissingPluginException() => l10n.fileSharingUnavailable,
    PlatformException(code: 'runtime_not_stopped') => l10n.phoneSafeStopIncomplete,
    PlatformException(code: 'saf_share_save_failed') => l10n.fileSharingSaveFailed,
    PlatformException(code: 'root_maintenance_active') => l10n.fileSharingErrorLocked,
    PlatformException(code: 'home_backup_unavailable') => l10n.fileSharingBackupUnavailable,
    PlatformException(code: 'home_backup_destination') => l10n.fileSharingBackupDestination,
    PlatformException(code: 'home_backup_failed') => l10n.fileSharingBackupFailed,
    _ => l10n.fileSharingErrorFailed,
  };

  /// Confirms with the user, stops the engine cleanly, and turns on rootfs
  /// maintenance mode. Returns true only when enabled.
  static Future<bool> enableRootMaintenance(BuildContext context, {bool showErrorNotice = true}) async {
    final l10n = context.l10n;
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final confirmed = await showConfirm(
      context,
      title: l10n.fileSharingEnableRootTitle,
      body: l10n.fileSharingEnableRootBody,
      action: l10n.fileSharingEnableRootConfirm,
      danger: true,
    );
    if (!confirmed) return false;
    try {
      await EngineControl.setRootMaintenance(container, enabled: true);
      return true;
    } catch (error) {
      if (showErrorNotice && messenger != null && messenger.mounted) {
        messenger.showSnackBar(SnackBar(content: Text(describeError(l10n, error))));
      }
      if (!showErrorNotice) rethrow;
      return false;
    }
  }

  /// Turns off rootfs maintenance mode and optionally starts the engine again.
  static Future<bool> disableRootMaintenance(
    BuildContext context, {
    bool restart = true,
    bool showErrorNotice = true,
  }) async {
    final l10n = context.l10n;
    final container = ProviderScope.containerOf(context, listen: false);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await EngineControl.setRootMaintenance(container, enabled: false, restartAfterDisable: restart);
      return true;
    } catch (error) {
      if (showErrorNotice && messenger != null && messenger.mounted) {
        messenger.showSnackBar(SnackBar(content: Text(describeError(l10n, error))));
      }
      if (!showErrorNotice) rethrow;
      return false;
    }
  }

  static Future<void> backupHome(BuildContext context) async {
    final l10n = context.l10n;
    var dshOnly = false;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (_) => ConfirmDialog(
        title: l10n.fileSharingBackupAsk,
        body: l10n.fileSharingBackupBody,
        action: l10n.fileSharingBackupConfirm,
        content: StatefulBuilder(
          builder: (_, update) => SettingsSwitchTile(
            key: const ValueKey('saf-backup-dsh-only'),
            title: l10n.fileSharingBackupDshOnly,
            subtitle: l10n.fileSharingBackupDshOnlyHint,
            value: dshOnly,
            onChanged: (value) => update(() => dshOnly = value),
          ),
        ),
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final bridge = ProviderScope.containerOf(context, listen: false).read(runtimeBridgeProvider);
    final result = await bridge.backupHome(dshOnly: dshOnly);
    if (result != null && messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(l10n.fileSharingBackupSaved(result.files, result.skipped))));
    }
  }

  /// Attempts to launch Android DocumentsUI for [scope]; falls back to an
  /// explicit manual mount guide when the ROM hides DocumentsUI or no switch is on.
  static Future<void> openExternalFiles(BuildContext context, {required String scope}) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final status = container.read(localRuntimeProvider).status;
    final hasOpenScope = status.workspaceShareEnabled || status.rootMaintenanceEnabled;
    if (!hasOpenScope) {
      await showMountGuide(context, needsSwitchFirst: true);
      return;
    }
    final opened = await container.read(runtimeBridgeProvider).openDocumentsUi(scope: scope);
    if (!opened && context.mounted) {
      await showMountGuide(context);
    }
  }

  /// Shows clear SAF mounting steps for MT Manager / Material Files.
  static Future<void> showMountGuide(BuildContext context, {bool needsSwitchFirst = false}) {
    final l10n = context.l10n;
    return showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (_) => PhoneTextSheet(
        key: const ValueKey('file-sharing-mount-guide'),
        title: l10n.fileSharingMountGuideTitle,
        paragraphs: [if (needsSwitchFirst) l10n.fileSharingMountGuideEnableFirst, l10n.fileSharingMountGuideBody],
      ),
    );
  }
}

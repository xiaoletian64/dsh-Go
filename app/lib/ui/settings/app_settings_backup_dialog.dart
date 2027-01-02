import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/app_settings_backup.dart';
import '../../state/artifacts.dart' show savedInChosenPlace, saveWindowDismissed;
import '../../state/attachments.dart';
import '../../state/hosts_state.dart';
import '../../state/settings_state.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/confirm_dialog.dart';
import '../engine_settings/field_sheets.dart' show FieldSheetFrame, SheetActions, SheetHelper;
import '../share_code/share_out.dart';
import '../theme/theme.dart';
import 'settings_widgets.dart';

enum _BackupAction { save, saveWithSsh, open }

Future<void> showAppSettingsBackup(BuildContext context, WidgetRef ref) async {
  final l = context.l10n;
  var includeSsh = false;
  final action = await showAppSheet<_BackupAction>(
    context,
    isScrollControlled: true,
    builder: (sheet) => StatefulBuilder(
      builder: (_, update) => FieldSheetFrame(
        title: l.hubBackupTitle,
        actions: SheetActions(
          secondary: OutlinedButton(
            onPressed: () => Navigator.pop(sheet, _BackupAction.open),
            child: Text(l.hubBackupOpen),
          ),
          primary: FilledButton(
            onPressed: () => Navigator.pop(sheet, includeSsh ? _BackupAction.saveWithSsh : _BackupAction.save),
            child: Text(l.hubBackupSave),
          ),
        ),
        children: [
          SheetGroup(
            margin: EdgeInsets.zero,
            children: [
              SettingsSwitchTile(
                title: l.hubBackupSsh,
                subtitle: l.hubBackupSshHint,
                value: includeSsh,
                onChanged: (v) => update(() => includeSsh = v),
              ),
            ],
          ),
          SheetHelper(helper: l.hubBackupInfo),
        ],
      ),
    ),
  );
  if (action == null || !context.mounted) return;

  final messenger = ScaffoldMessenger.of(context);
  final settings = ref.read(settingsProvider.notifier);
  if (action != _BackupAction.open) {
    final ssh = action == _BackupAction.saveWithSsh;
    try {
      await Future.wait([settings.ready, if (ssh) ref.read(hostsProvider.notifier).ready]);
      if (!context.mounted) return;
      if (ssh && !ref.read(hostsProvider).loaded) {
        messenger.showBriefNotice(l.chatReadFailed);
        return;
      }
      final text = AppSettingsBackup.encode(
        ref.read(settingsProvider),
        hosts: ssh ? ref.read(hostsProvider).ssh : const [],
      );
      final where = await ref.read(shareOutProvider).save('dsh-go-settings.json', text, mime: 'application/json');
      if (messenger.mounted) {
        messenger.showBriefNotice(savedInChosenPlace(where) ? l.harmonySaved : l.featuresExportSavedTo(where));
      }
    } catch (error) {
      if (messenger.mounted && !saveWindowDismissed(error)) messenger.showBriefNotice(l.commonSaveFailedRetry);
    }
    return;
  }

  final AppSettingsBackup backup;
  try {
    final text = await ref.read(attachmentPickerProvider).pickTextFile(maxBytes: 1024 * 1024);
    if (text == null || !context.mounted) return;
    backup = AppSettingsBackup.parse(text);
  } catch (error) {
    if (messenger.mounted && !saveWindowDismissed(error)) {
      messenger.showBriefNotice(error is FormatException ? l.hubBackupInvalid : l.chatReadFailed);
    }
    return;
  }
  String address(SshHostConfig h) => switch (h.dshMode) {
    SshDshMode.managed => '${h.address} · ${l.remoteManaged}',
    SshDshMode.none => '${h.address} · ${l.remoteAgentsOnly}',
    SshDshMode.attachOnly when h.customDshHost =>
      '${h.address} → ${Uri(host: h.remoteHost, port: h.remotePort).authority}',
    SshDshMode.attachOnly => '${h.address} · ${l.remoteDshPort} ${h.remotePort}',
  };

  final confirmed = await showAppDialog<bool>(
    context: context,
    builder: (dialog) => ConfirmDialog(
      title: l.hubBackupRestoreTitle,
      body: [l.hubBackupConfirm, if (backup.hosts.isNotEmpty) l.hubBackupHosts].join('\n'),
      content: backup.hosts.isEmpty
          ? null
          : Text(
              backup.hosts.map(address).toSet().join('\n'),
              textAlign: TextAlign.center,
              style: Theme.of(dialog).textTheme.bodySmall?.copyWith(color: DshColors.of(dialog).textTertiary),
            ),
      action: l.hubBackupRestore,
    ),
  );
  if (confirmed != true || !context.mounted) return;
  final hosts = backup.hosts.isEmpty ? null : ref.read(hostsProvider.notifier);
  try {
    final ok = await backup.apply(settings) && (await hosts?.addSshAddresses(backup.hosts) ?? true);
    if (messenger.mounted) messenger.showBriefNotice(ok ? l.hubBackupSaved : l.hubBackupFailed);
  } catch (_) {
    if (messenger.mounted) messenger.showBriefNotice(l.hubBackupFailed);
  }
}

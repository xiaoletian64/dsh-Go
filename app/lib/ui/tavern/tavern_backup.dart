// 酒馆设置 › 数据: the whole tavern backed up to one ZIP and handed to the share
// sheet; a ZIP restored over it after asking. Files go by path, not through
// memory: a backup holds every card, chat and Live2D model.

import 'dart:async';
import 'dart:io';

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../l10n/l10n.dart';
import '../../state/attachments.dart' show formatBytes;
import '../../tavern/tavern_archive.dart';
import '../../tavern/tavern_provider.dart';
import '../../tavern/tavern_storage.dart';
import '../common/brief_notice.dart';
import 'tavern_widgets.dart';

/// Hands the backup at a path to the share sheet (save to Files, send to
/// oneself). Tests swap it.
final tavernBackupShareProvider = Provider<Future<void> Function(String path, String name)>(
  (ref) => (path, name) async {
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(path, mimeType: 'application/zip', name: name)],
        fileNameOverrides: [name],
      ),
    );
  },
);

/// Restores the ZIP at a path over the tavern: the engine closed first, and
/// opened again after whether or not it worked (a bad archive leaves the old
/// data as it was). Tests swap it.
final tavernRestoreProvider = Provider<Future<TavernBackupInfo> Function(String archivePath)>(
  (ref) => (archivePath) async {
    await ref.read(tavernProvider).close();
    try {
      final support = await getApplicationSupportDirectory();
      return await restoreTavernDirectory(archivePath, '${support.path}/tavern');
    } finally {
      ref.invalidate(tavernProvider);
      ref.invalidate(tavernStorageProvider);
    }
  },
);

/// [bytes] as people read a size: KB below a megabyte, else MB.
String tavernSize(int bytes) =>
    bytes < 1024 * 1024 ? '${(bytes / 1024).ceil()} KB' : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

/// A backup's file name, by when it was made.
String tavernBackupName(DateTime at) {
  String two(int n) => n.toString().padLeft(2, '0');
  return 'dshgo-tavern-${at.year}${two(at.month)}${two(at.day)}-${two(at.hour)}${two(at.minute)}.zip';
}

// A recipient may still read a previous share by path. Reserve both the path
// and its basename before the engine atomically publishes the next ZIP.
Future<File> _reserveBackupFile(Directory directory, String name) async {
  await directory.create(recursive: true);
  final stem = name.substring(0, name.length - '.zip'.length);
  for (var number = 1; ; number++) {
    final candidate = number == 1 ? name : '$stem-$number.zip';
    final file = File('${directory.path}/$candidate');
    try {
      return await file.create(exclusive: true);
    } on PathExistsException {
      continue;
    }
  }
}

/// Backs the tavern up and hands the ZIP on; says how it went.
Future<void> backupTavern(BuildContext context, WidgetRef ref) async {
  final l10n = context.l10n;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final tavern = ref.read(tavernProvider);
  final share = ref.read(tavernBackupShareProvider);
  final name = tavernBackupName(DateTime.now());
  final getDirectory = ref.read(tavernArchiveDirProvider);
  messenger?.showBriefNotice(l10n.tavernBackingUp);
  File? file;
  final TavernBackupInfo info;
  try {
    file = await _reserveBackupFile(await getDirectory(), name);
    info = await tavern.backup(file.path);
  } on Object catch (e) {
    if (file != null) {
      try {
        await file.delete();
      } on FileSystemException {
        // A temporary file may already have been cleaned up.
      }
    }
    messenger?.showBriefNotice(l10n.tavernBackupFailed('$e'));
    return;
  }
  messenger?.showBriefNotice(l10n.tavernBackedUp(info.fileCount, tavernSize(info.totalBytes)));
  try {
    await share(file.path, file.uri.pathSegments.last);
  } on Object catch (e) {
    messenger?.showBriefNotice(l10n.tavernBackupFailed('$e'));
  }
}

/// Picks a backup, asks, and restores it over the tavern; says how it went.
Future<void> restoreTavern(BuildContext context, WidgetRef ref) async {
  final l10n = context.l10n;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final restore = ref.read(tavernRestoreProvider);
  try {
    await ref.read(tavernBackupPickerProvider)((path) async {
      if (!context.mounted) return;
      final ok = await confirmTavernDelete(
        context,
        title: l10n.tavernRestoreTitle,
        message: l10n.tavernRestoreMessage,
        action: l10n.tavernRestoreAction,
      );
      if (!ok) return;
      messenger?.showBriefNotice(l10n.tavernRestoring);
      final info = await restore(path);
      messenger?.showBriefNotice(l10n.tavernRestored(info.fileCount));
    });
  } on Object catch (e) {
    messenger?.showBriefNotice(l10n.tavernRestoreFailed('$e'));
  }
}

final tavernPromptLimitProvider = FutureProvider.autoDispose<bool>((ref) async {
  final settings = await ref.watch(tavernProvider).readSettings();
  return settings['limitInspectionPrompts'] == true;
});

Future<void> setTavernPromptLimit(BuildContext context, WidgetRef ref, bool value) async {
  try {
    await ref.read(tavernProvider).setSettings({'limitInspectionPrompts': value});
  } on Object catch (error) {
    if (context.mounted) ScaffoldMessenger.maybeOf(context)?.showBriefNotice(context.l10n.tavernGroupSaveFailed('$error'));
  } finally {
    if (context.mounted) ref.invalidate(tavernPromptLimitProvider);
  }
}

Future<void> cleanupTavernPrompts(BuildContext context, WidgetRef ref) async {
  final l10n = context.l10n;
  final ok = await confirmTavernDelete(
    context,
    title: l10n.tavernPromptCleanupTitle,
    message: l10n.tavernPromptCleanupConfirm,
    action: l10n.commonClear,
  );
  if (!ok || !context.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger?.showBriefNotice(l10n.tavernPromptCleaning);
  try {
    final result = await ref.read(tavernProvider).cleanupInspectionPrompts();
    if (context.mounted) ref.invalidate(tavernStorageProvider);
    messenger?.showBriefNotice(
      result.compacted
          ? l10n.tavernPromptCleaned(result.removed, formatBytes(result.freedBytes))
          : l10n.tavernPromptCompactFailed(result.removed),
    );
  } on Object catch (error) {
    messenger?.showBriefNotice(
      error is TavernModelException && error.kind == TavernFailure.busy
          ? l10n.tavernPromptCleanupBusy
          : l10n.tavernPromptCleanupFailed,
    );
  }
}

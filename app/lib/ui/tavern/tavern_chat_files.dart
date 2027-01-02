// SillyTavern chat files: bring a character's .jsonl chats over from ST, and hand a chat back as .jsonl (the current path first, then its
// other branches). Picking and sharing are providers so tests can swap them.

import 'dart:async';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show compute, Uint8List;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../l10n/l10n.dart';
import '../../state/android_features.dart';
import '../../state/attachments.dart' show OhosAttachmentPicker;
import '../../tavern/tavern_provider.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../engine_settings/field_sheets.dart' show FieldSheetFrame;
import '../settings/settings_widgets.dart';

/// Picks one or more files; an empty list when nothing was picked.
final tavernChatPickerProvider = Provider<Future<List<TavernChatFile>> Function()>((ref) {
  if (ref.watch(operatingSystemProvider) == 'ohos') {
    // file://docs/... is a permission grant, not a Dart file path. Preserve
    // card PNG metadata and the original display name, including its extension.
    return () => OhosAttachmentPicker.useDocuments((entries) async => [
      for (final entry in entries) TavernChatFile(fileName: entry.name, bytes: await File(entry.path!).readAsBytes()),
    ]);
  }
  return () async => [
    for (final file in await FilePicker.pickFiles()) TavernChatFile(fileName: file.name, bytes: await file.readAsBytes()),
  ];
});

/// Reports failures from the picker or from reading its selected files.
Future<List<TavernChatFile>> pickTavernFiles(BuildContext context, WidgetRef ref) async {
  try {
    return await ref.read(tavernChatPickerProvider)();
  } on Object catch (e) {
    if (context.mounted) {
      showBriefNotice(context, context.l10n.tavernImportChatsFailed(e.toString().split('\n').first));
    }
    return const [];
  }
}

/// Hands chat files to the system share sheet, through the app cache.
final tavernChatSinkProvider = Provider<Future<void> Function(List<TavernChatFile> files)>(
  (ref) => (files) async {
    final dir = Directory('${(await getTemporaryDirectory()).path}/tavern_export');
    await dir.create(recursive: true);
    final shared = <XFile>[];
    for (final f in files) {
      final file = File('${dir.path}/${f.fileName}');
      await file.writeAsBytes(f.bytes, flush: true);
      shared.add(XFile(file.path, mimeType: tavernFileMime(f.fileName), name: f.fileName));
    }
    await SharePlus.instance.share(ShareParams(files: shared, fileNameOverrides: [for (final f in files) f.fileName]));
  },
);

/// Imports picked ST .jsonl chats into [characterId]; says how it went, and
/// shows what the import noticed (missing lorebooks and the like).
Future<void> importTavernChats(BuildContext context, WidgetRef ref, String characterId) async {
  final l10n = context.l10n;
  final messenger = ScaffoldMessenger.of(context);
  final picked = await pickTavernFiles(context, ref);
  if (picked.isEmpty) return;
  final files = [
    for (final f in picked)
      if (f.fileName.toLowerCase().endsWith('.jsonl')) f,
  ];
  if (files.isEmpty) {
    messenger.showSnackBar(SnackBar(content: Text(l10n.tavernOnlyJsonl)));
    return;
  }
  final TavernChatImportResult result;
  try {
    result = await ref.read(tavernProvider).importChats(characterId, files);
  } on Object catch (e) {
    // The engine names the file and line it stopped at; say that much.
    final line = e.toString().split('\n').first;
    messenger.showSnackBar(SnackBar(content: Text(l10n.tavernImportChatsFailed(line))));
    return;
  }
  messenger.showSnackBar(SnackBar(content: Text(l10n.tavernImportedChats(result.chatIds.length))));
  if (result.notices.isEmpty || !context.mounted) return;
  await showAppSheet<void>(
    context,
    isScrollControlled: true,
    builder: (_) => FieldSheetFrame(
      key: const ValueKey('tavern-import-notices'),
      title: l10n.tavernImportNoticesTitle,
      children: [
        SheetGroup(
          margin: const EdgeInsets.only(bottom: 12),
          children: [for (final notice in result.notices) SettingsTile(title: notice)],
        ),
      ],
    ),
  );
}

typedef TavernChatSave = Future<Uri?> Function(TavernChatFile file);

/// A document picker writes the bytes directly to the chosen destination.
final tavernChatSaveProvider = Provider<TavernChatSave?>((ref) {
  if (ref.watch(operatingSystemProvider) == 'ohos') return null;
  return (file) =>
      FilePicker.saveFile(fileName: file.fileName, bytes: file.bytes, mimeType: tavernFileMime(file.fileName));
});

/// Keep every branch and its relative JSONL name together in one save dialog.
TavernChatFile bundleTavernBranches(List<TavernChatFile> files) {
  final archive = Archive();
  for (final file in files) {
    archive.add(ArchiveFile.bytes(file.fileName, file.bytes));
  }
  return TavernChatFile(
    fileName: files.first.fileName.replaceFirst(RegExp(r'\.jsonl$', caseSensitive: false), '.zip'),
    bytes: Uint8List.fromList(ZipEncoder().encode(archive)),
  );
}

/// Shares the individual ST .jsonl files, or saves them to a chosen location.
Future<void> exportTavernChat(
  BuildContext context,
  WidgetRef ref,
  String chatId, {
  required String title,
  TavernChatSave? save,
}) async {
  final l10n = context.l10n;
  final messenger = ScaffoldMessenger.of(context);
  final sink = ref.read(tavernChatSinkProvider);
  try {
    final files = await ref.read(tavernProvider).exportChat(chatId, fileName: tavernChatFileName(title));
    if (save == null) {
      await sink(files);
      return;
    }
    final output = files.length == 1 ? files.single : await compute(bundleTavernBranches, files);
    if (!context.mounted) return;
    if (await save(output) != null && context.mounted) showBriefNotice(context, l10n.commonSaved);
  } on Object {
    if (messenger.mounted) messenger.showSnackBar(SnackBar(content: Text(l10n.tavernExportChatFailed)));
  }
}

/// What a file handed on is, from its name: chats, books, text.
String tavernFileMime(String fileName) => switch (fileName.split('.').last.toLowerCase()) {
  'epub' => 'application/epub+zip',
  'zip' => 'application/zip',
  'txt' => 'text/plain',
  _ => 'application/x-ndjson',
};

/// `<title>.jsonl` (or another [extension]) without path or reserved characters.
String tavernChatFileName(String title, {String extension = 'jsonl'}) {
  final safe = title.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_').trim();
  return '${safe.isEmpty ? 'chat' : safe}.$extension';
}

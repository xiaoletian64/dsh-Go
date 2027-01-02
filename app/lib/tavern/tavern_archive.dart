// Backups, DeepSeek history and Live2D all need a seekable ZIP.
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../state/android_features.dart';
import '../state/attachments.dart' show OhosAttachmentPicker;

final tavernArchiveDirProvider = Provider<Future<Directory> Function()>((ref) => getTemporaryDirectory);

/// Keep temporary access until the importer and its confirmation sheet finish.
typedef TavernArchivePicker = Future<void> Function(Future<void> Function(String path) use);

/// A complete backup may exceed both the single-file and message budgets.
final tavernBackupPickerProvider = Provider<TavernArchivePicker>((ref) {
  if (ref.watch(operatingSystemProvider) == 'ohos') return OhosAttachmentPicker.useBackup;
  return ref.watch(tavernArchivePickerProvider);
});

final tavernArchivePickerProvider = Provider<TavernArchivePicker>((ref) {
  if (ref.watch(operatingSystemProvider) == 'ohos') {
    return (use) => OhosAttachmentPicker.useDocuments((entries) async {
      if (entries.isNotEmpty) await use(entries.single.path!);
    }, limit: 1);
  }
  final getDirectory = ref.watch(tavernArchiveDirProvider);
  return (use) async {
    final file = await FilePicker.pickFile();
    if (file == null) return;
    final path = file.path;
    if (path != null) return use(path);

    // Android document providers can return only a content URI. Stream it
    // once instead of loading an entire backup into memory.
    final scratch = await (await getDirectory()).createTemp('tavern-import-');
    try {
      final copy = File('${scratch.path}/archive.zip');
      final sink = copy.openWrite();
      try {
        await sink.addStream(file.readAsByteStream());
      } finally {
        await sink.close();
      }
      await use(copy.path);
    } finally {
      await scratch.delete(recursive: true);
    }
  };
});

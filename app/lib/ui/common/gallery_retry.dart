import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;

import '../../l10n/l10n.dart';
import 'app_dialog.dart';

/// An album provider can return an unreadable URI. Only the user can choose
/// to replace it, and the original destination must still own the request.
Future<T?> pickGalleryOrFile<T>(
  BuildContext context, {
  required Future<T?> Function() gallery,
  required Future<T?> Function() files,
  required bool Function() current,
}) async {
  try {
    return await gallery();
  } on PlatformException catch (error) {
    if (error.code != 'missing_valid_image_uri' && error.code != 'no_valid_image_uri') rethrow;
    if (!context.mounted || !current()) return null;
    final retry = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(dialog.l10n.chatReadImageFailed),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(dialog.l10n.commonCancel)),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(dialog.l10n.chatFile)),
        ],
      ),
    );
    if (retry != true || !context.mounted || !current()) return null;
    return files();
  }
}

/// The document picker can open a photo even when the album provider failed.
Future<PlatformFile?> pickImageDocument() => FilePicker.pickFile(
  type: FileType.custom,
  allowedExtensions: const ['jpg', 'jpeg', 'png', 'webp', 'gif', 'heic', 'heif'],
);

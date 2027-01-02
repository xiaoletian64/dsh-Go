import 'dart:io';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';

/// The native dialog returns only a path. Large files never need to be
/// loaded into Dart memory, and canceling does not create a download.
Future<File?> desktopSaveLocation(String name) async {
  final location = await FileSelectorPlatform.instance.getSaveLocation(options: SaveDialogOptions(suggestedName: name));
  return location == null ? null : File(location.path);
}

Future<bool> sameDesktopFile(File source, File target) async {
  if (!await target.exists() || !await source.exists()) return false;
  return FileSystemEntity.identical(await source.resolveSymbolicLinks(), await target.resolveSymbolicLinks());
}

Future<String> copyDesktopFile(File source, File target) async {
  if (await sameDesktopFile(source, target)) return target.path;
  return (await source.copy(target.path)).path;
}

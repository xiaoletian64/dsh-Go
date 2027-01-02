import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/agent_backend_state.dart';
import '../state/android_features.dart';

const desktopNextName = 'DSH NEXT';

/// NEXT's Windows executable is a desktop app, not a standalone dsh CLI.
/// Locate it without starting it or reading the user's profile or login links.
Future<bool> findDesktopNext(Map<String, String> env) async {
  final local = env['LOCALAPPDATA'];
  final roots = [
    ?env['DSH_GO_HARNESS_HOME'],
    if (local != null) '$local/Programs/$desktopNextName',
    for (final key in ['PROGRAMFILES', 'PROGRAMFILES(X86)'])
      if (env[key] case final dir?) '$dir/$desktopNextName',
  ];
  for (final root in roots) {
    if (Directory(root).isAbsolute && await File('$root/$desktopNextName.exe').exists()) return true;
  }
  return false;
}

final desktopNextFoundProvider = FutureProvider.autoDispose<bool>((ref) {
  if (ref.watch(operatingSystemProvider) != 'windows') return false;
  ref.watch(agentBackendsScanProvider.select((scan) => scan.lastCompletedAt));
  return findDesktopNext(Platform.environment);
});

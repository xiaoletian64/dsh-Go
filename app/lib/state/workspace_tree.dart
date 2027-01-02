import 'package:dsh_client/dsh_client.dart';

String? normalizeWorkspacePath(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final isWindowsDrive =
      trimmed.length >= 3 &&
      _isAsciiLetter(trimmed.codeUnitAt(0)) &&
      trimmed.codeUnitAt(1) == 0x3A && // ':'
      (trimmed.codeUnitAt(2) == 0x5C || trimmed.codeUnitAt(2) == 0x2F);
  final isUnc = trimmed.startsWith(r'\\') || trimmed.startsWith('//');
  if (isWindowsDrive || isUnc) {
    var normalized = trimmed.replaceAll('/', r'\');
    if (isWindowsDrive) {
      while (normalized.length > 3 && normalized.endsWith(r'\')) {
        normalized = normalized.substring(0, normalized.length - 1);
      }
    } else {
      while (normalized.length > 2 && normalized.endsWith(r'\')) {
        normalized = normalized.substring(0, normalized.length - 1);
      }
    }
    return normalized.toLowerCase();
  }
  if (trimmed.startsWith('/')) {
    var normalized = trimmed;
    while (normalized.length > 1 && normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }
  return null;
}

bool _isAsciiLetter(int code) => (code >= 0x41 && code <= 0x5A) || (code >= 0x61 && code <= 0x7A);

/// A workspace belongs under its closest *registered* ancestor. This changes
/// header order only. A conversation still belongs to its original workspace.
Map<String, String> registeredProjectParents(List<Workspace> workspaces) {
  final owners = <String, String>{};
  final paths = <String, String>{};
  for (final workspace in workspaces) {
    final path = normalizeWorkspacePath(workspace.path);
    if (path == null) continue;
    final separator = path.startsWith('/') ? '/' : r'\';
    final key = path.endsWith(separator) ? path : '$path$separator';
    owners.putIfAbsent(key, () => workspace.workspaceId);
    paths[workspace.workspaceId] = key;
  }
  final parents = <String, String>{};
  for (final MapEntry(key: id, value: path) in paths.entries) {
    final separator = path[path.length - 1];
    for (var i = path.length - 2; i >= 0; i--) {
      if (path[i] != separator) continue;
      final parent = owners[path.substring(0, i + 1)];
      if (parent == null) continue;
      parents[id] = parent;
      break;
    }
  }
  return parents;
}

/// Keep the original (including local pins) order among siblings, and leave
/// conversations outside the registry at the end.
Iterable<(Workspace?, List<T>, int)> visibleProjectRows<T>(
  Map<Workspace?, List<T>> groups,
  Map<String, String> parents,
  Set<String> collapsed,
) sync* {
  if (parents.isEmpty) {
    for (final entry in groups.entries) {
      yield (entry.key, entry.value, 0);
    }
    return;
  }
  final children = <String?, List<Workspace>>{};
  for (final project in groups.keys.whereType<Workspace>()) {
    (children[parents[project.workspaceId]] ??= []).add(project);
  }
  Iterable<(Workspace?, List<T>, int)> walk(String? parent, int depth) sync* {
    for (final project in children[parent] ?? const <Workspace>[]) {
      yield (project, groups[project]!, depth);
      if (!collapsed.contains(project.workspaceId)) yield* walk(project.workspaceId, depth + 1);
    }
  }

  yield* walk(null, 0);
  if (groups[null] case final rows?) yield (null, rows, 0);
}

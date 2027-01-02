import 'errors.dart';
import 'json.dart';
import 'plugins_api.dart' show compareSemver;
import 'session_api.dart';

// HTTP can serve a file before the mux has identified its release. Learn
// only the wire format, scoped to the current connection, never a directory.
final _usesLocation = Expando<bool>();

final _windowsDrive = RegExp(r'^[a-zA-Z]:[/\\]');
bool _windows(String path) => path.startsWith(r'\\') || _windowsDrive.hasMatch(path);
bool _absolute(String path) => path.startsWith('/') || _windows(path);

String _resolve(String directory, String path) {
  if (_absolute(path)) return path;
  if (path.isEmpty || path == '.') return directory;
  final windows = _windows(directory);
  final separator = windows ? r'\' : '/';
  final prefix = directory.endsWith('/') || directory.endsWith(separator) ? directory : '$directory$separator';
  return prefix + (windows ? path.replaceAll('/', separator) : path);
}

/// Workspace reads before 0.4 accept a session-relative path. Newer Hosts
/// require an absolute location on the Session's execution host.
extension WorkspaceLocations on DshClient {
  bool get usesWorkspaceLocation {
    final version = carrier.hostVersion;
    return _usesLocation[mux.generation ?? this] == true ||
        (version != null && compareSemver(version, '0.4.0-rc.1') >= 0);
  }

  bool requiresWorkspaceLocation(String endpoint, Object error) {
    // A descriptor rejection is pre-dispatch. Permission and filesystem
    // errors are already the Host's answer and must never retry elsewhere.
    if (error is! DshRemoteException ||
        error.code != 'gateway/arguments-invalid' ||
        error.details['endpoint'] != endpoint ||
        !error.message.contains('missing "location"') ||
        !error.message.contains('unexpected "path"')) {
      return false;
    }
    _usesLocation[mux.generation ?? this] = true;
    return true;
  }

  Future<JsonMap> workspaceLocation(String sessionId, String path) async {
    final values = (await projections(sessionId))?.values;
    // workingDirectory may just be a local stand-in for a remote workspace.
    final host = values?['workingDirectoryHost'];
    final hostId = asString(asMap(host)?['id']);
    final cwd = host == null ? asString(values?['workingDirectory']) : asString(asMap(host)?['cwd']);
    if (cwd == null || !_absolute(cwd) || (host != null && (hostId == null || hostId.isEmpty))) {
      throw const DshRemoteException('workspace-file/host-unavailable', 'Cannot resolve the Session working directory');
    }
    return {
      'workspaceFileScopeId': sessionId,
      'location': {'path': _resolve(cwd, path), 'hostId': ?hostId},
    };
  }

  Future<({JsonMap target, Object? value})> workspaceRead(
    String endpoint,
    String sessionId,
    String path, [
    JsonMap params = const {},
  ]) async {
    if (!usesWorkspaceLocation) {
      final target = {'workspaceFileScopeId': sessionId, 'path': path};
      try {
        return (target: target, value: await rpc.call(endpoint, {...target, ...params}));
      } catch (error) {
        if (!requiresWorkspaceLocation(endpoint, error)) rethrow;
      }
    }
    final target = await workspaceLocation(sessionId, path);
    return (target: target, value: await rpc.call(endpoint, {...target, ...params}));
  }
}

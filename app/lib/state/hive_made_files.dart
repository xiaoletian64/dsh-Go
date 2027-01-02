// The files a finished task of a room made, as the file preview reads them: from the
// Host that holds them, by room and task instead of by conversation.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart' show sha256;
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show FileImage, ImageProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'android_features.dart' show operatingSystemProvider;
import 'artifact_files.dart';
import 'artifacts.dart';
import 'workspace_state.dart';

/// Bytes asked for at a time.
const _windowBytes = 512 * 1024;

/// Text is shown up to this size; one page of it, up to the next (as the Host's own file service).
const _textBytes = 8 * 1024 * 1024;
const _pageChars = 2 * 1024 * 1024;

const _notFound = ArtifactError('workspace-file/not-found');
const _tooLarge = ArtifactError('workspace-file/too-large');
const _changed = ArtifactError('workspace-file/changed');

final _drive = RegExp(r'^[A-Za-z]:[\\/]');
final _webPage = RegExp(r'\.html?$', caseSensitive: false);

/// What is read: a file the task listed, or [asset], one in the folder of the page at [path].
typedef _Target = ({String path, String? asset});

/// One file on its way to the cache, for everybody who asked for it meanwhile.
class _Download {
  int maxBytes = 0;

  /// An open, share or save waits for it: it finishes even when the preview has closed.
  bool kept = false;
  final progress = <void Function(double?)>[];
  Future<File>? file;
}

/// Where one made file comes from. The preview page holds it while open and closes it after.
class HiveMadeOrigin {
  HiveMadeOrigin({
    required this.watch,
    required this.host,
    required this.room,
    required this.task,
    required this.made,
    required this.channel,
    this.cacheRoot,
    this.operatingSystem,
  });

  final HiveWatch watch;

  /// The Host's stable id ([HiveHostView.id]).
  final String host;
  final String room;
  final RoomTask task;
  final RoomMade made;
  final FilesChannel channel;
  final Future<Directory> Function()? cacheRoot;
  final String? operatingSystem;

  /// Names this origin to the preview's widgets. No Host knows it: never send it to one.
  late final String sessionId = 'hive-made:$host/$room/${task.id}/${made.path}';

  late final Artifact artifact = Artifact(
    path: _shownPath(made.path),
    origin: ArtifactOrigin.linked,
    turn: 0,
    description: task.title,
    bytes: made.size,
  );

  late final ArtifactFiles files = _MadeFiles(this);
  late final WorkspaceSource source = _MadeSource(this);

  /// Whether the file differs from when the task finished, and when it was last modified.
  ValueListenable<({bool changed, int? mtimeMs})> get state => _state;
  // Not disposed in [close]: a save may still be reading then.
  final _state = ValueNotifier<({bool changed, int? mtimeMs})>((changed: false, mtimeMs: null));

  /// The file's size as last read; null before that, and once it is gone.
  ValueListenable<int?> get size => _size;
  final _size = ValueNotifier<int?>(null);

  final _changes = StreamController<DshWorkspaceWatchFrame>.broadcast();
  final _downloads = <_Target, _Download>{};

  /// The versions the preview read since it opened or [refresh] last told it of a change, as first
  /// seen; null: not there. A page's styles and scripts count as much as the page.
  final _seen = <_Target, String?>{};

  /// What the preview could not read, and has not since.
  final _failed = <_Target>{};
  bool _oldHost = false;
  bool _closed = false;

  late final _Target _own = (path: made.path, asset: null);

  /// Checks the file again; [source]'s watch tells the preview when it changed or is gone, or
  /// when it can be read after a failure.
  Future<void> refresh() async {
    final own = await _versionOf(_own);
    if (_closed) return;
    if (_failed.isEmpty && _seen.containsKey(_own) && _seen[_own] == own && !await _assetsChanged()) return;
    if (_closed) return;
    // What is still on its way may be of the version before: the preview's next read starts anew.
    _downloads.clear();
    _failed.clear();
    // The preview reads everything again.
    _seen
      ..clear()
      ..[_own] = own;
    _changes.add(DshWorkspaceWatchChange(absolutePath: artifact.path, version: own, absent: own == null));
  }

  Future<bool> _assetsChanged() async {
    final assets = [..._seen.entries.where((each) => each.key != _own)];
    // As many at once as a browser asks for.
    for (var at = 0; at < assets.length && !_closed; at += 6) {
      final same = await Future.wait([
        for (final each in assets.skip(at).take(6)) _versionOf(each.key).then((now) => now == each.value),
      ]);
      if (same.contains(false)) return true;
    }
    return false;
  }

  Future<String?> _versionOf(_Target target) async {
    try {
      return (await _ask(target, 0, 0)).version;
    } on ArtifactError catch (error) {
      if (!identical(error, _notFound)) rethrow;
      return null;
    }
  }

  /// Ends the preview's own reads. An open, share or save already under way finishes.
  void close() {
    _closed = true;
    unawaited(_changes.close());
  }

  /// A path relative to the member's folder reads as absolute, or the preview would ask what it is relative to.
  static String _shownPath(String path) =>
      path.startsWith('/') || path.startsWith(r'\\') || _drive.hasMatch(path) ? path : '/$path';

  /// The listed file the preview knows by [path], other than this one.
  RoomMade? listedAt(String path) =>
      path == artifact.path ? null : task.made.where((each) => _shownPath(each.path) == path).firstOrNull;

  _Target _targetOf(String path) {
    if (path == artifact.path) return _own;
    if (listedAt(path) case final listed?) return (path: listed.path, asset: null);
    final page = artifact.path, folder = page.substring(0, page.lastIndexOf(RegExp(r'[/\\]')) + 1);
    if (!_webPage.hasMatch(page) || !path.startsWith(folder)) throw _notFound;
    final asset = path.substring(folder.length);
    return (path: made.path, asset: _drive.hasMatch(page) ? asset.replaceAll(r'\', '/') : asset);
  }

  /// A read of the preview's, or of a [download].
  Future<HiveMadeWindow> _read(_Target target, int offset, int length, [_Download? download]) async {
    if (_closed && !(download?.kept ?? false)) throw const DshClosedException('the preview is closed');
    try {
      final window = await _ask(target, offset, length);
      _failed.remove(target);
      _seen.putIfAbsent(target, () => window.version);
      return window;
    } catch (error) {
      // Pages ask for things that never were there (favicon.ico): no reason to load them again.
      if (target != _own && identical(error, _notFound)) {
        _seen.putIfAbsent(target, () => null);
      } else {
        _failed.add(target);
      }
      rethrow;
    }
  }

  Future<HiveMadeWindow> _ask(_Target target, int offset, int length) async {
    try {
      final window = _oldHost
          ? null
          : await watch.readMade(room, task.id, target.path, asset: target.asset, offset: offset, length: length);
      _oldHost = window == null;
      final got = window ?? await _readWhole(target, offset, length);
      if (target == _own) _tell(got);
      return got;
    } on DshRemoteException catch (error) {
      switch (error.code) {
        case 'agent-backends/not-found' || 'not-found':
          if (target == _own) _tell(null);
          throw _notFound;
        case 'agent-backends/too-large' || 'too-large':
          throw _tooLarge;
        case 'agent-backends/file-changing' || 'file-changing':
          throw _changed;
      }
      rethrow;
    }
  }

  void _tell(HiveMadeWindow? window) {
    _size.value = window?.size;
    _state.value = (changed: window?.changed ?? false, mtimeMs: window?.mtimeMs);
  }

  /// From a Host that has no windows: everything from [offset] on, whatever was asked for, since
  /// each request there carries the whole file.
  Future<HiveMadeWindow> _readWhole(_Target target, int offset, int length) async {
    if (target.asset != null) throw const DshRemoteException('not-found', 'this Host reads listed files only');
    final (:bytes, :size, :mtimeMs, :changed) = await watch.roomMadePreview(room, task.id, target.path);
    if (bytes == null && length > 0) throw _tooLarge;
    return (
      data: bytes == null ? Uint8List(0) : Uint8List.sublistView(bytes, min(offset, size)),
      offset: offset,
      size: size,
      mtimeMs: mtimeMs,
      version: bytes == null ? '$size-$mtimeMs' : _digest(bytes),
      changed: changed,
    );
  }

  /// One version of [target] from [from] on, a window at a time: [length] bytes, or all of it.
  Stream<HiveMadeWindow> _windows(_Target target, {int from = 0, int? length, _Download? download}) async* {
    String? version;
    for (var at = from; ;) {
      final left = length == null ? _windowBytes : from + length - at;
      final window = await _read(target, at, min(left, _windowBytes), download);
      version ??= window.version;
      if (window.version != version || window.data.isEmpty && at < window.size) throw _changed;
      yield window;
      at += window.data.length;
      if (at >= window.size || length != null && at >= from + length) return;
    }
  }

  /// [read] once more when the file changed under it.
  static Future<T> _steady<T>(Future<T> Function() read) async {
    try {
      return await read();
    } on ArtifactError catch (error) {
      if (!identical(error, _changed)) rethrow;
      return read();
    }
  }

  Future<File> _file(
    _Target target, {
    required int maxBytes,
    void Function(double?)? onProgress,
    bool keep = false,
  }) async {
    final download = _downloads.putIfAbsent(target, _Download.new);
    download.maxBytes = max(download.maxBytes, maxBytes);
    if (keep) download.kept = true;
    if (onProgress != null) download.progress.add(onProgress);
    final file = await (download.file ??= _fetch(target, download).whenComplete(() {
      if (identical(_downloads[target], download)) _downloads.remove(target);
    }));
    if (await file.length() > maxBytes) throw _tooLarge;
    return file;
  }

  /// `artifacts/<file>/<version>/<name>`: a version is there whole or not at all, at a path of its own.
  Future<File> _fetch(_Target target, _Download download) async {
    final root = await (cacheRoot ?? getTemporaryDirectory)();
    final key = _digest(utf8.encode([host, room, task.id, target.path, ?target.asset].join('\n')));
    final folder = Directory('${root.path}/artifacts/hive-$key');
    final name = safeArtifactName(baseName(target.asset ?? target.path));
    File at(String version) => File('${folder.path}/${_digest(utf8.encode(version))}/$name');
    if (await folder.exists()) {
      final cached = at((await _read(target, 0, 0, download)).version);
      if (await cached.exists()) return cached;
    }
    return _steady(() => _save(target, download, folder, at));
  }

  Future<File> _save(_Target target, _Download download, Directory folder, File Function(String version) at) async {
    final windows = StreamIterator(_windows(target, download: download));
    Directory? staging;
    try {
      // The first window comes before anything is written: a file that is gone leaves no trace.
      await windows.moveNext();
      final (:size, :version, data: _, offset: _, mtimeMs: _, changed: _) = windows.current;
      if (size > download.maxBytes) throw _tooLarge;
      await folder.create(recursive: true);
      staging = await folder.createTemp('.part-');
      final part = File('${staging.path}/part'), sink = await part.open(mode: FileMode.write);
      try {
        var received = 0;
        do {
          final data = windows.current.data;
          await sink.writeFrom(data);
          received += data.length;
          for (final tell in download.progress) {
            tell(size == 0 ? null : received / size);
          }
        } while (await windows.moveNext());
      } finally {
        await sink.close();
      }
      final file = at(version);
      await file.parent.create(recursive: true);
      await part.rename(file.path);
      // One that a refresh has overtaken clears nothing: what it would call old is what is shown.
      if (identical(_downloads[target], download)) await _dropOlder(folder, file.parent);
      return file;
    } finally {
      await windows.cancel();
      await staging?.delete(recursive: true);
    }
  }

  /// Leaves [current] and the version before it: the preview still on screen, a player or another
  /// app may be reading that one by its path.
  static Future<void> _dropOlder(Directory folder, Directory current) async {
    final older = [
      await for (final each in folder.list())
        if (each is Directory &&
            !baseName(each.path).startsWith('.part-') &&
            baseName(each.path) != baseName(current.path))
          (each, (await each.stat()).modified),
    ]..sort((a, b) => b.$2.compareTo(a.$2));
    for (final (each, _) in older.skip(1)) {
      try {
        await each.delete(recursive: true);
      } on FileSystemException {
        // Windows keeps a file somebody has open; the next version tries again.
      }
    }
  }

  static String _digest(List<int> bytes) => sha256.convert(bytes).toString().substring(0, 32);
}

class _MadeFiles extends ArtifactFiles {
  _MadeFiles(this._origin, {this._keep = false})
    : super(
        connection: null,
        channel: _origin.channel,
        cacheRoot: _origin.cacheRoot,
        operatingSystem: _origin.operatingSystem,
      );

  final HiveMadeOrigin _origin;
  final bool _keep;

  /// Open, share and save read through this twin: the preview's reads end with its page, but what
  /// the person asked for is theirs even after they left it.
  late final _kept = _MadeFiles(_origin, keep: true);

  @override
  bool get canFetch => true;

  @override
  Future<File> materialize(
    String sessionId,
    Artifact artifact, {
    void Function(double? progress)? onProgress,
    int maxBytes = maxRemoteArtifactBytes,
    bool asked = false,
  }) async => _origin._file(_origin._targetOf(artifact.path), maxBytes: maxBytes, onProgress: onProgress, keep: _keep);

  @override
  Future<void> open(String sessionId, Artifact artifact, {bool chooser = false, void Function(double?)? onProgress}) =>
      _keep
      ? super.open(sessionId, artifact, chooser: chooser, onProgress: onProgress)
      : _kept.open(sessionId, artifact, chooser: chooser, onProgress: onProgress);

  @override
  Future<void> share(String sessionId, Artifact artifact, {void Function(double?)? onProgress}) => _keep
      ? super.share(sessionId, artifact, onProgress: onProgress)
      : _kept.share(sessionId, artifact, onProgress: onProgress);

  @override
  Future<String> saveToDownloads(String sessionId, Artifact artifact, {void Function(double?)? onProgress}) => _keep
      ? super.saveToDownloads(sessionId, artifact, onProgress: onProgress)
      : _kept.saveToDownloads(sessionId, artifact, onProgress: onProgress);

  @override
  Future<String?> saveAs(String sessionId, Artifact artifact, {void Function(double?)? onProgress}) => _keep
      ? super.saveAs(sessionId, artifact, onProgress: onProgress)
      : _kept.saveAs(sessionId, artifact, onProgress: onProgress);

  @override
  Future<ImageProvider?> thumbnail(String sessionId, String path, {int? turn}) async {
    if (artifactKindOf(path) != ArtifactKind.image || path.toLowerCase().endsWith('.svg')) return null;
    try {
      return FileImage(await _origin._file(_origin._targetOf(path), maxBytes: maxThumbnailBytes));
    } on ArtifactError {
      return null;
    }
  }
}

class _MadeSource implements WorkspaceSource {
  _MadeSource(this._origin);

  final HiveMadeOrigin _origin;

  @override
  Future<DshFileStat> stat(String path) async {
    final window = await _origin._read(_origin._targetOf(path), 0, 0);
    return DshFileStat(absolutePath: path, version: window.version, bytes: window.size);
  }

  /// From the cached copy: later pages need no second download.
  @override
  Future<DshWorkspaceText> read(String path, {int offset = 1, int limit = 500}) async {
    final file = await _origin._file(_origin._targetOf(path), maxBytes: _textBytes);
    if (await file.openRead(0, 2048).any((bytes) => bytes.contains(0))) {
      throw const ArtifactError('workspace-file/not-text');
    }
    final lines = <String>[], current = StringBuffer();
    var number = 1, taken = 0, eof = true;
    chunks:
    await for (final chunk in file.openRead().transform(const Utf8Decoder(allowMalformed: true))) {
      for (var at = 0; at < chunk.length;) {
        if (number >= offset + limit) {
          eof = false;
          break chunks;
        }
        final end = chunk.indexOf('\n', at);
        if (number >= offset) {
          final piece = chunk.substring(at, end < 0 ? null : end);
          // One endless line would otherwise be laid out whole.
          if ((taken += piece.length) > _pageChars) throw _tooLarge;
          current.write(piece);
        }
        if (end < 0) break;
        if (number >= offset) {
          lines.add(current.toString());
          current.clear();
        }
        number++;
        at = end + 1;
      }
    }
    if (current.isNotEmpty) lines.add(current.toString());
    return DshWorkspaceText(
      text: lines.join('\n'),
      lines: lines.length,
      eof: eof,
      offset: offset,
      absolutePath: path,
      // Each version has a path of its own.
      version: file.path,
      bytes: await file.length(),
    );
  }

  @override
  Future<DshWorkspaceBytes> readWindow(String path, {int offset = 0, required int length}) async {
    final target = _origin._targetOf(path);
    return HiveMadeOrigin._steady(() async {
      final bytes = BytesBuilder(copy: false);
      late HiveMadeWindow last;
      await for (last in _origin._windows(target, from: offset, length: length)) {
        bytes.add(last.data);
      }
      final data = bytes.takeBytes(), wanted = min(data.length, length);
      return DshWorkspaceBytes(
        data: Uint8List.sublistView(data, 0, wanted),
        eof: offset + wanted >= last.size,
        offset: offset,
        absolutePath: path,
        version: last.version,
        bytes: last.size,
      );
    });
  }

  @override
  Stream<DshWorkspaceWatchFrame> watch(String path) => Stream.multi((out) {
    out.add(const DshWorkspaceWatchReady());
    final changes = _origin._changes.stream.listen(out.add, onDone: out.close);
    out.onCancel = changes.cancel;
  });

  @override
  Future<DshWorkspaceListing> list(String path) async => throw const ArtifactError('unsupported');

  @override
  Future<List<FileReferenceCandidate>> search(String query) async => throw const ArtifactError('unsupported');
}

typedef HiveMadeOpener = HiveMadeOrigin Function({
  required HiveWatch watch,
  required String host,
  required String room,
  required RoomTask task,
  required RoomMade made,
});

final hiveMadeOpenerProvider = Provider<HiveMadeOpener>((ref) {
  final channel = ref.watch(filesChannelProvider), operatingSystem = ref.watch(operatingSystemProvider);
  return ({required watch, required host, required room, required task, required made}) => HiveMadeOrigin(
    watch: watch,
    host: host,
    room: room,
    task: task,
    made: made,
    channel: channel,
    operatingSystem: operatingSystem,
  );
});

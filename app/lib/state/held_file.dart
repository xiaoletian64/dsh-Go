// A file no conversation holds (one waiting in a composer, one said in a room), as the file
// preview reads it: its bytes, put into the app's cache the first time they are needed.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';

import 'artifact_files.dart';
import 'artifacts.dart';
import 'workspace_state.dart';

/// Text is shown up to this size.
const _textBytes = 8 * 1024 * 1024;

class HeldFiles extends ArtifactFiles {
  HeldFiles({required this.path, required this.load, required super.channel, super.operatingSystem})
    : super(connection: null);

  /// Where the bytes go. Also the file's path in the preview, so a copied path is a real one.
  final String path;
  final Future<Uint8List> Function() load;

  Future<File>? _file;

  Future<File> get file => _file ??= _write().onError<Object>((error, stack) {
    _file = null; // The next look asks again.
    Error.throwWithStackTrace(error, stack);
  });

  Future<File> _write() async {
    final bytes = await load(), file = File(path);
    await file.parent.create(recursive: true);
    return file.writeAsBytes(bytes, flush: true);
  }

  @override
  bool get canFetch => true;

  /// Only the file itself: what a page or a document names next to it did not come along.
  @override
  Future<File> materialize(
    String sessionId,
    Artifact artifact, {
    void Function(double? progress)? onProgress,
    int maxBytes = maxRemoteArtifactBytes,
    bool asked = false,
  }) async {
    if (artifact.path != path) throw const ArtifactError('missing');
    final held = await file;
    if (await held.length() > maxBytes) throw const ArtifactError('workspace-file/too-large');
    return held;
  }
}

class HeldFileSource implements WorkspaceSource {
  HeldFileSource(this._files);

  final HeldFiles _files;

  Future<File> _at(String path) async => path == _files.path ? _files.file : throw const ArtifactError('missing');

  @override
  Future<DshFileStat> stat(String path) async =>
      DshFileStat(absolutePath: path, version: '', bytes: await (await _at(path)).length());

  @override
  Future<DshWorkspaceText> read(String path, {int offset = 1, int limit = 500}) async {
    final file = await _at(path), size = await file.length();
    if (size > _textBytes) throw const ArtifactError('workspace-file/too-large');
    final bytes = await file.readAsBytes();
    if (bytes.take(2048).contains(0)) throw const ArtifactError('workspace-file/not-text');
    final all = const LineSplitter().convert(utf8.decode(bytes, allowMalformed: true));
    final lines = all.skip(offset - 1).take(limit).toList();
    return DshWorkspaceText(
      text: lines.join('\n'),
      lines: lines.length,
      eof: offset - 1 + lines.length >= all.length,
      offset: offset,
      absolutePath: path,
      version: '',
      bytes: size,
    );
  }

  @override
  Future<DshWorkspaceBytes> readWindow(String path, {int offset = 0, required int length}) async {
    final file = await _at(path), size = await file.length(), data = BytesBuilder(copy: false);
    await file.openRead(offset, offset + length).forEach(data.add);
    return DshWorkspaceBytes(
      data: data.takeBytes(),
      eof: offset + length >= size,
      offset: offset,
      absolutePath: path,
      bytes: size,
    );
  }

  @override
  Stream<DshWorkspaceWatchFrame> watch(String path) => const Stream.empty();

  @override
  Future<DshWorkspaceListing> list(String path) async => throw const ArtifactError('unsupported');

  @override
  Future<List<FileReferenceCandidate>> search(String query) async => throw const ArtifactError('unsupported');
}

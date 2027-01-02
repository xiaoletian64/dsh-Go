import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import '../voice/voice_model_download.dart';

/// The user's explicit local-model download. Only these fixed public asset
/// URLs are requested; memory text and queries are never inputs to this class.
class CompanionMemoryModelDownload {
  CompanionMemoryModelDownload({required this.directory, required this.channel, required this.onProgress});

  final Directory directory;
  final MethodChannel channel;
  final void Function(double progress) onProgress;
  VoiceDownloadTask? _download;
  bool _cancelled = false;
  bool _committing = false;

  bool get canCancel => !_cancelled && !_committing;

  static const revision = '18e2da99700c49ed48c0a0e3683da39348fbbb36';
  static const _path = '/onnx-community/bge-small-zh-v1.5-ONNX/resolve/$revision';
  // SHA-256 of Git blob b8f4b05ae1e11a204d57040fc05fdde5c8c3b235 at this revision.
  static const _tokenizer = (
    name: 'tokenizer.json',
    bytes: 362603,
    sha: '3d09c84ebd10306706a79a8276b3ab736a40d8ec03251c7639f4e52c3a1a4f8e',
  );
  static const _assets = [
    (
      name: 'model_quantized.onnx',
      bytes: 168002,
      sha: '99a6e522710c00220c89f8c52e0cc5aa09d4cbb1c34c0e932eab3a9dfdc65df3',
    ),
    (
      name: 'model_quantized.onnx_data',
      bytes: 23774208,
      sha: '952623481ca8beea884e3d3c9ecaf8a3c7bf1d0c21de29e970cd31af9d37a90b',
    ),
  ];

  /// Both sources must serve the same pinned revision and file digests.
  static List<VoiceDownloadJob> jobs(Directory staging) => [
    for (final asset in [..._assets, _tokenizer])
      VoiceDownloadJob(
        urls: [
          for (final host in ['huggingface.co', 'hf-mirror.com'])
            Uri.https(host, '$_path/${asset == _tokenizer ? '' : 'onnx/'}${asset.name}'),
        ],
        path: '${staging.path}/${asset.name}',
        bytes: asset.bytes,
        sha256: asset.sha,
      ),
  ];

  bool cancel() {
    // Once promotion begins, complete or roll back the directory transaction.
    // A late Cancel must not report that an installed model was cancelled.
    if (_committing) return false;
    _cancelled = true;
    _download?.cancel();
    return true;
  }

  void _current() {
    if (_cancelled) throw const VoiceDownloadException(VoiceDownloadError.cancelled);
  }

  Future<void> run() async {
    _current();
    final staging = Directory('${directory.path}.download');
    await staging.create(recursive: true);
    // The downloader skips files of the expected length. An older attempt
    // may have staged tokenizer metadata without a pinned digest.
    final existing = File('${staging.path}/${_tokenizer.name}');
    if (await existing.exists() &&
        await existing.length() == _tokenizer.bytes &&
        (await sha256.bind(existing.openRead()).first).toString() != _tokenizer.sha) {
      await existing.delete();
    }
    _current();
    final files = jobs(staging);
    final total = files.fold<int>(0, (sum, file) => sum + file.bytes);
    final task = await VoiceDownloadTask.start(files);
    _download = task;
    if (_cancelled) task.cancel();
    final progress = task.progress.listen((bytes) => onProgress((bytes / total * 0.95).clamp(0.0, 0.95).toDouble()));
    try {
      await task.done;
    } finally {
      await progress.cancel();
      _download = null;
    }
    _current();
    await File('${staging.path}/SOURCE.json').writeAsString(
      jsonEncode({
        'revision': revision,
        'tokenizer_url': 'https://huggingface.co$_path/tokenizer.json',
        'tokenizer_sha256': _tokenizer.sha,
        'weights': [
          for (final asset in _assets) {'name': asset.name, 'bytes': asset.bytes, 'sha256': asset.sha},
        ],
      }),
      flush: true,
    );
    _current();
    try {
      await channel.invokeMethod<Object?>('validate', {'directory': staging.path});
    } on PlatformException catch (error) {
      // The existing downloader skips completed files of the expected length.
      // Remove only the exact bad staging asset identified by native hashing,
      // so a later explicit retry can recover without deleting a live model.
      final details = error.details;
      if (error.code == 'embedding_asset_corrupt' && details is Map) {
        final name = details['asset'];
        if (_assets.any((asset) => asset.name == name)) {
          final bad = File('${staging.path}/$name');
          if (await bad.exists()) await bad.delete();
        }
      }
      rethrow;
    }
    _current();
    await channel.invokeMethod<void>('unload');
    _current();
    // This synchronous commit point precedes every recovery/promotion await.
    // Before it cancellation is honored; after it the transaction settles.
    _committing = true;
    onProgress(0.98);
    final previous = Directory('${directory.path}.previous');
    if (await previous.exists()) {
      if (!await directory.exists()) {
        await previous.rename(directory.path);
      } else {
        await previous.delete(recursive: true);
      }
    }
    var movedOld = false;
    try {
      if (await directory.exists()) {
        await directory.rename(previous.path);
        movedOld = true;
      }
      await staging.rename(directory.path);
    } catch (_) {
      if (movedOld && !await directory.exists() && await previous.exists()) {
        await previous.rename(directory.path);
      }
      rethrow;
    }
    if (await previous.exists()) await previous.delete(recursive: true);
    onProgress(1);
  }
}

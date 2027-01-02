import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'dsbot_api.dart';
import 'errors.dart';
import 'json.dart';

/// DS Bot's staged uploads. Each returned reference belongs to this host and
/// is consumed by send. The chunked transport uses the same JSON on HTTP and RPC.
extension DsBotUploads on DsBotApi {
  static const chunkBytes = 256 * 1024;
  static const _timeout = Duration(seconds: 40);

  Future<String> stageFile({required String name, required String data}) async =>
      _reference(await call('stage-file', {'name': name, 'data': data}, _timeout));

  /// A single chunk is finalized by start itself. Larger uploads follow the
  /// host's acknowledged offsets and close the temporary upload on interruption.
  Future<String> stageChunks({
    required String name,
    required Uint8List bytes,
    required bool Function() current,
    String? mediaType,
  }) async {
    String data(int start, int end) => base64Encode(Uint8List.sublistView(bytes, start, end));
    final first = math.min(chunkBytes, bytes.length);
    final start = asMapOrEmpty(
      await call('stage-upload-start', {
        'kind': mediaType == null ? 'file' : 'image',
        'name': name,
        'mediaType': ?mediaType,
        'size': bytes.length,
        'final': first == bytes.length,
        'data': data(0, first),
      }, _timeout),
    );
    if (first == bytes.length) return _reference(start);
    final uploadId = asString(start['uploadId']);
    if (uploadId == null || uploadId.isEmpty) throw const DshProtocolException('missing DS Bot upload ID');
    try {
      final step = math.min(asInt(start['chunkBytes']) ?? chunkBytes, chunkBytes);
      if (step <= 0 || start['offset'] != first) throw const DshProtocolException('invalid DS Bot upload start');
      var offset = first;
      while (offset < bytes.length) {
        if (!current()) throw const DshClosedException('Bot upload target changed');
        final end = math.min(offset + step, bytes.length);
        final ack = asMapOrEmpty(
          await call('stage-upload-chunk', {
            'uploadId': uploadId,
            'offset': offset,
            'final': end == bytes.length,
            'data': data(offset, end),
          }, _timeout),
        );
        if (ack['offset'] != end) throw const DshProtocolException('unexpected DS Bot upload offset');
        if (end == bytes.length && ack['done'] == true) return _reference(ack);
        offset = end;
      }
      if (!current()) throw const DshClosedException('Bot upload target changed');
      return _reference(await call('stage-upload-finish', {'uploadId': uploadId}, _timeout));
    } catch (_) {
      await call('stage-upload-abort', {'uploadId': uploadId}).catchError((_) => null);
      rethrow;
    }
  }

  static String _reference(Object? result) {
    final id = asString(asMapOrEmpty(result)['id']);
    if (id == null || id.isEmpty) throw const DshProtocolException('missing DS Bot attachment reference');
    return id;
  }
}

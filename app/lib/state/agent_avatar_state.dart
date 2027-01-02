import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

final agentAvatarDirectoryProvider = Provider<Future<Directory>>(
  (ref) async => Directory('${(await getApplicationSupportDirectory()).path}/agent_avatars'),
);

// The same custom ACP id can appear under different seat names in several
// rooms. Share the thumbnail (including a miss) between all those marks.
final agentAvatarProvider = AsyncNotifierProvider.family<CustomAgentAvatar, Uint8List?, String>(
  CustomAgentAvatar.new,
  retry: (_, _) => null,
);

class CustomAgentAvatar extends AsyncNotifier<Uint8List?> {
  CustomAgentAvatar(this.id);
  final String id;
  late File _file;

  @override
  Future<Uint8List?> build() async {
    final directory = await ref.watch(agentAvatarDirectoryProvider);
    _file = File('${directory.path}/${sha256.convert(utf8.encode(id))}.png');
    try {
      return await _file.readAsBytes();
    } on FileSystemException {
      return null;
    }
  }

  Future<void> replace(Uint8List? source) async {
    final current = await future;
    if (current == null && source == null) return;
    final png = source == null ? null : await avatarThumbnail(source);
    if (png == null) {
      if (await _file.exists()) await _file.delete();
    } else {
      await _file.parent.create(recursive: true);
      final temp = File('${_file.path}.part');
      try {
        await temp.writeAsBytes(png, flush: true);
        await temp.rename(_file.path);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    }
    if (ref.mounted) state = AsyncData(png);
  }
}

/// Store only a square first frame, without the source path or photo metadata.
Future<Uint8List> avatarThumbnail(Uint8List source) async {
  const side = 192;
  final buffer = await ui.ImmutableBuffer.fromUint8List(source);
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? image;
  ui.Picture? picture;
  ui.Image? square;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final wide = descriptor.width > descriptor.height;
    codec = await descriptor.instantiateCodec(
      targetWidth: wide ? math.min(descriptor.width, side * 2) : null,
      targetHeight: wide ? null : math.min(descriptor.height, side * 2),
    );
    image = (await codec.getNextFrame()).image;
    final recorder = ui.PictureRecorder();
    paintImage(
      canvas: ui.Canvas(recorder),
      rect: ui.Rect.fromLTWH(0, 0, side.toDouble(), side.toDouble()),
      image: image,
      fit: BoxFit.cover,
    );
    picture = recorder.endRecording();
    square = await picture.toImage(side, side);
    final data = await square.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    square?.dispose();
    picture?.dispose();
    image?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer.dispose();
  }
}

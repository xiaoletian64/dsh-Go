import 'dart:typed_data';

import 'package:dsh_app/state/attachments.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';

class _Gallery extends ImagePickerAndroid {
  List<XFile> selection = [];
  late MultiImagePickerOptions request;

  @override
  Future<List<XFile>> getMultiImageWithOptions({
    MultiImagePickerOptions options = const MultiImagePickerOptions(),
  }) async {
    expect(useAndroidPhotoPicker, isTrue);
    request = options;
    return selection;
  }
}

void main() {
  test('Android gallery uses Photo Picker while preserving cancellation, selection limit and compression', () async {
    final original = ImagePickerPlatform.instance;
    addTearDown(() => ImagePickerPlatform.instance = original);
    final gallery = _Gallery();
    ImagePickerPlatform.instance = gallery;
    configureAndroidPhotoPicker();
    final picker = createAttachmentPicker(operatingSystem: 'android');
    expect(await picker.pickImages(limit: maxAttachments), isEmpty);
    expect(gallery.request.limit, maxAttachments);
    gallery.selection = [
      for (final i in [1, 2]) XFile.fromData(Uint8List.fromList([0xff, 0xd8, 0xff, i])),
    ];
    final picked = await picker.pickImages(limit: 2);
    expect(picked.map((image) => image.bytes.last), [1, 2]);
    expect(gallery.request.limit, 2);
    expect(gallery.request.imageOptions.maxWidth, 2560);
    expect(gallery.request.imageOptions.imageQuality, 88);
    expect(gallery.request.imageOptions.requestFullMetadata, isFalse);
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/attachment_files_ohos.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/tavern/tavern_archive.dart';
import 'package:dsh_app/ui/tavern/tavern_chat_files.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';

class _PickedPhotos extends ImagePickerPlatform {
  _PickedPhotos(this.photo);
  final XFile photo;

  @override
  Future<List<XFile>> getMultiImageWithOptions({
    MultiImagePickerOptions options = const MultiImagePickerOptions(),
  }) async => [photo];

  @override
  Future<XFile?> getImageFromSource({
    required ImageSource source,
    ImagePickerOptions options = const ImagePickerOptions(),
  }) async => photo;
}

Uint8List _jpeg(int orientation, {bool model = true}) {
  final exif = image.ExifData();
  exif.imageIfd.orientation = orientation;
  if (model) exif.imageIfd.model = 'sample model';
  return image.injectJpgExif(image.encodeJpg(image.Image(width: 2, height: 3)), exif)!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const picker = OhosAttachmentPicker();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  late List<Map<String, Object?>> selected;
  late List<MethodCall> calls;
  Object? pickError;
  Object? releaseError;
  Object? rawReply;

  Future<Map<String, Object?>> file(String name, List<int> bytes, {int? reportedSize}) async {
    final target = File('${root.path}/${selected.length}');
    await target.writeAsBytes(bytes);
    final value = <String, Object?>{
      'name': name,
      'path': target.path,
      'size': reportedSize ?? bytes.length,
      'problem': null,
    };
    selected.add(value);
    return value;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('dsh-ohos-attachment-consumer-');
    selected = [];
    calls = [];
    pickError = null;
    releaseError = null;
    rawReply = null;
    messenger.setMockMethodCallHandler(OhosAttachmentFiles.channel, (call) async {
      calls.add(call);
      if (call.method == 'pick' || call.method == 'pickArchive') {
        if (pickError != null) throw pickError!;
        return rawReply ?? selected;
      }
      expect(call.method, 'release');
      if (releaseError != null) throw releaseError!;
      // This boundary double owns only its private files. Real ArkTS copying,
      // partial I/O and lifecycle cleanup are covered by the native channel gate.
      for (final child in await root.list().toList()) {
        await child.delete();
      }
      return null;
    });
    messenger.setMockMethodCallHandler(const MethodChannel('miguelruivo.flutter.plugins.filepicker'), (_) async {
      fail('OH attachment consumers must not call the URI-returning file_picker fork');
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(OhosAttachmentFiles.channel, null);
    messenger.setMockMethodCallHandler(const MethodChannel('miguelruivo.flutter.plugins.filepicker'), null);
    await root.delete(recursive: true);
  });

  Future<void> released() async {
    expect(calls.where((call) => call.method == 'release').length, 1);
    expect((calls.first.arguments as Map)['owner'], (calls.last.arguments as Map)['owner']);
    expect(await root.list().toList(), isEmpty);
  }

  ProviderContainer tavernOnOhos() =>
      ProviderContainer.test(overrides: [operatingSystemProvider.overrideWithValue('ohos')]);

  test('a resized HarmonyOS picker JPEG loses only the invalid zero orientation', () async {
    final original = ImagePickerPlatform.instance;
    addTearDown(() => ImagePickerPlatform.instance = original);
    final bytes = _jpeg(0);
    expect(image.decodeJpgExif(bytes)!.imageIfd.orientation, 0);
    ImagePickerPlatform.instance = _PickedPhotos(XFile.fromData(bytes, path: 'cachescaled_photo.png'));
    final photo = (await picker.pickImages(limit: 2)).single;
    expect(photo.mediaType, 'image/jpeg');
    expect(photo.name, 'cachescaled_photo.jpg');
    final fields = image.decodeJpgExif(photo.bytes)!.imageIfd;
    expect(fields.orientation, isNull);
    expect(fields.model, 'sample model');
    expect(image.decodeJpg(photo.bytes)!.height, 3);
  });

  test('zero as the only EXIF field does not leave an unreadable APP1', () async {
    final original = ImagePickerPlatform.instance;
    addTearDown(() => ImagePickerPlatform.instance = original);
    final bytes = _jpeg(0, model: false);
    ImagePickerPlatform.instance = _PickedPhotos(XFile.fromData(bytes, path: '/cache/scaled_photo.heic'));
    final photo = (await picker.takePhoto())!;
    expect(photo.name, 'scaled_photo.jpg');
    expect(image.decodeJpgExif(photo.bytes)?.imageIfd.orientation, isNull);
    expect(image.decodeJpg(photo.bytes)!.width, 2);
  });

  test('a valid camera rotation and a gallery original keep their metadata and names', () async {
    final original = ImagePickerPlatform.instance;
    addTearDown(() => ImagePickerPlatform.instance = original);
    for (final (angle, name) in [(6, 'cachescaled_camera.jpeg'), (0, 'original.jpg'), (0, 'scaled_user.png')]) {
      final bytes = _jpeg(angle);
      ImagePickerPlatform.instance = _PickedPhotos(XFile.fromData(Uint8List.fromList(bytes), path: name));
      final photo = (await picker.takePhoto())!;
      expect(photo.bytes, bytes);
      expect(photo.name, name);
      expect(image.decodeJpgExif(photo.bytes)!.imageIfd.orientation, angle);
    }
  });

  test('a document named like a resized photo stays an ordinary file', () async {
    final bytes = utf8.encode('document');
    final original = _jpeg(0);
    await file('scaled_document.txt', bytes);
    await file('cachescaled_original.png', original);
    final files = (await picker.pickFiles()).attachments;
    expect(files.first.name, 'scaled_document.txt');
    expect(files.first.isImage, isFalse);
    expect(files.first.bytes, bytes);
    expect(files.last.name, 'cachescaled_original.png');
    expect(files.last.mediaType, 'image/jpeg');
    expect(files.last.bytes, original);
  });

  test('Tavern loads original PNG and JSON bytes as documents before releasing the OH batch', () async {
    final png = [137, 80, 78, 71, 13, 10, 26, 10, 0, 1, 2, 3];
    final json = utf8.encode('{"first_mes":"你好"}');
    await file('角色.png', png);
    await file('不同角色.json', json);
    final picked = await tavernOnOhos().read(tavernChatPickerProvider)();
    expect(picked.map((file) => file.fileName), ['角色.png', '不同角色.json']);
    expect(picked.first.bytes, png);
    expect(picked.last.bytes, json);
    // Card PNG payloads include metadata. Never transcode them as inline images.
    expect((calls.first.arguments as Map)['maxImageBytes'], 0);
    await released();
  });

  test('Tavern reports a rejected native file and releases sibling copies', () async {
    await file('ok.json', [32]);
    selected.add({'name': 'failed', 'size': 0, 'problem': 'unreadable'});
    await expectLater(tavernOnOhos().read(tavernChatPickerProvider)(), throwsFormatException);
    await released();
  });

  test('Tavern archive stays readable through an async import and is released even on error', () async {
    await file('备份.zip', [80, 75]);
    final pick = tavernOnOhos().read(tavernArchivePickerProvider);
    await expectLater(
      pick((path) async {
        await Future<void>.delayed(Duration.zero);
        expect(await File(path).readAsBytes(), [80, 75]);
        throw const FormatException('bad zip');
      }),
      throwsFormatException,
    );
    expect(calls.first.method, 'pick');
    expect((calls.first.arguments as Map)['limit'], 1);
    expect((calls.first.arguments as Map)['maxFileBytes'], maxFileBytes);
    await released();
  });

  test('Tavern hands a large backup to the importer by path and releases it on failure', () async {
    final entry = await file('备份.zip', [80, 75], reportedSize: maxMessageBytes + 1);
    final pick = tavernOnOhos().read(tavernBackupPickerProvider);
    await expectLater(
      pick((path) async {
        expect(path, entry['path']);
        expect(await File(path).readAsBytes(), [80, 75]);
        expect(calls.single.method, 'pickArchive');
        throw const FormatException('bad zip');
      }),
      throwsFormatException,
    );
    expect(calls.first.method, 'pickArchive');
    await released();
  });

  test('cancelled archive picker closes the batch without beginning a restore', () async {
    final pick = tavernOnOhos().read(tavernBackupPickerProvider);
    await pick((path) async => fail('No archive was selected'));
    expect(calls.first.method, 'pickArchive');
    await released();
  });

  test('default factory selects only OH; Android and ordinary platform retain Device picker', () {
    expect(createAttachmentPicker(operatingSystem: 'ohos'), isA<OhosAttachmentPicker>());
    for (final platform in ['android', 'ios', 'linux', 'web']) {
      expect(createAttachmentPicker(operatingSystem: platform).runtimeType, DeviceAttachmentPicker);
    }
  });

  test('chat reads private paths, preserves same display names and actual Unicode bytes, then releases', () async {
    await file('中文.txt', utf8.encode('第一份'));
    await file('中文.txt', utf8.encode('second'));
    final result = await picker.pickFiles();
    expect(result.problem, isNull);
    expect(result.attachments.map((value) => value.name), ['中文.txt', '中文.txt']);
    expect(utf8.decode(result.attachments.first.bytes), '第一份');
    expect(utf8.decode(result.attachments.last.bytes), 'second');
    final args = calls.first.arguments as Map;
    expect(args['maxFileBytes'], 200 * 1024 * 1024);
    expect(args['maxTotalBytes'], 400 * 1024 * 1024);
    expect(args['maxImageBytes'], 20 * 1024 * 1024);
    expect(args['limit'], maxAttachments);
    await released();
  });

  test('native per-item rejections keep the first problem and later valid files', () async {
    selected.add({'name': 'too-large', 'path': null, 'size': 0, 'problem': 'file_too_large'});
    await file('good', [1, 2, 3]);
    selected.add({'name': 'unreadable', 'path': null, 'size': 0, 'problem': 'unreadable'});
    final result = await picker.pickFiles();
    expect(result.problem, appL10n.stateAttachmentFileLimit('too-large'));
    expect(result.attachments.single.bytes, [1, 2, 3]);
    await released();
  });

  test('held tray bytes and smaller attachment room are forwarded and enforced again on the stream', () async {
    await file('over-total', [1, 2, 3, 4], reportedSize: 0);
    await file('fits', [1, 2, 3]);
    final result = await picker.pickFiles(limit: 2, heldBytes: maxMessageBytes - 3);
    expect((calls.first.arguments as Map)['maxTotalBytes'], 3);
    expect((calls.first.arguments as Map)['limit'], 2);
    expect(result.problem, appL10n.stateAttachmentTotalLimit);
    expect(result.attachments.single.name, 'fits');
    await released();
  });

  test('metadata rejects oversized file, real image prefix wins over suffix, later ordinary file remains', () async {
    await file('huge', [], reportedSize: maxFileBytes + 1);
    await file('image.txt', [137, 80, 78, 71, 13, 10, 26, 10], reportedSize: maxImageBytes + 1);
    await file('ordinary.png', [65, 66, 67]);
    final result = await picker.pickFiles();
    expect(result.problem, appL10n.stateAttachmentFileLimit('huge'));
    expect(result.attachments.single.name, 'ordinary.png');
    expect(result.attachments.single.isImage, isFalse);
    await released();
  });

  test('files not consumed after the smaller count limit are still released', () async {
    await file('first', [1]);
    await file('unused', [2]);
    final result = await picker.pickFiles(limit: 1);
    expect(result.attachments.single.name, 'first');
    expect(result.problem, appL10n.chatAttachmentLimit(maxAttachments));
    await released();
  });

  test('cancelled selection returns no files/text and releases the request owner', () async {
    expect((await picker.pickFiles()).attachments, isEmpty);
    await released();
    calls.clear();
    expect(await picker.pickTextFile(), isNull);
    await released();
  });

  test('text uses the existing 64 KiB budget, preserves Unicode and malformed UTF8 replacement', () async {
    await file('key', [...utf8.encode('中文\n'), 255]);
    expect(await picker.pickTextFile(), '中文\n�');
    expect((calls.first.arguments as Map)['maxFileBytes'], 64 * 1024);
    expect((calls.first.arguments as Map)['maxTotalBytes'], 64 * 1024);
    expect((calls.first.arguments as Map)['maxImageBytes'], 0);
    expect((calls.first.arguments as Map)['allowEmpty'], isTrue);
    await released();
  });

  test('text custom maxBytes is forwarded and stale cache metadata cannot bypass it', () async {
    await file('key', [65, 66, 67], reportedSize: 0);
    await expectLater(picker.pickTextFile(maxBytes: 2), throwsFormatException);
    expect((calls.first.arguments as Map)['maxFileBytes'], 2);
    expect((calls.first.arguments as Map)['maxTotalBytes'], 2);
    await released();
  });

  test('native text overflow maps to the existing FormatException and empty text remains valid', () async {
    selected.add({'name': 'key', 'path': null, 'size': 0, 'problem': 'file_too_large'});
    await expectLater(
      picker.pickTextFile(),
      throwsA(isA<FormatException>().having((error) => error.message, 'message', appL10n.statePrivateKeyTooLarge)),
    );
    await released();
    selected.clear();
    calls.clear();
    await file('empty', []);
    expect(await picker.pickTextFile(), '');
    await released();
  });

  test('read errors never return a partial key and the batch is released', () async {
    selected.add({'name': 'key', 'path': '${root.path}/missing', 'size': 0, 'problem': null});
    await expectLater(picker.pickTextFile(), throwsA(isA<FileSystemException>()));
    await released();
  });

  test('malformed protocol and picker failure both release, without falling back to fork URIs', () async {
    await file('unconsumed', [1]);
    rawReply = [42];
    await expectLater(picker.pickFiles(), throwsFormatException);
    await released();
    calls.clear();
    rawReply = null;
    pickError = PlatformException(code: 'ohos_attachment_busy');
    await expectLater(
      picker.pickFiles(),
      throwsA(isA<PlatformException>().having((error) => error.code, 'code', 'ohos_attachment_busy')),
    );
    await released();
  });
  test('release failure preserves successful attachment bytes and text', () async {
    releaseError = PlatformException(code: 'ohos_attachment_cleanup');
    await file('good.txt', utf8.encode('中文'));
    final files = await picker.pickFiles();
    expect(utf8.decode(files.attachments.single.bytes), '中文');
    expect(files.problem, isNull);
    expect(await picker.pickTextFile(), '中文');
    expect(await root.list().toList(), isNotEmpty);
    expect(calls.where((call) => call.method == 'release').length, 2);
  });

  test('release failure preserves read, protocol and original picker errors', () async {
    releaseError = PlatformException(code: 'ohos_attachment_cleanup');
    selected.add({'name': 'key', 'path': '${root.path}/missing', 'size': 0, 'problem': null});
    await expectLater(picker.pickTextFile(), throwsA(isA<FileSystemException>()));
    rawReply = [42];
    await expectLater(picker.pickFiles(), throwsFormatException);
    rawReply = null;
    pickError = PlatformException(code: 'ohos_attachment_io');
    await expectLater(
      picker.pickFiles(),
      throwsA(isA<PlatformException>().having((error) => error.code, 'code', 'ohos_attachment_io')),
    );
    expect(calls.where((call) => call.method == 'release').length, 3);
  });
}

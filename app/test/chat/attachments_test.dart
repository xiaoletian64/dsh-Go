import 'dart:typed_data';

import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/empty_state.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart' show AssistantChatItem;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';

Future<void> pumpScreen(WidgetTester tester, ChatHarness harness) async {
  usePhoneView(tester);
  mockClipboard(tester);
  await tester.pumpWidget(testApp(const ChatScreen(), overrides: harness.overrides));
  await pumpFrames(tester);
}

Future<void> attachFrom(WidgetTester tester, String menuLabel) async {
  await tester.tap(find.bySemanticsLabel('添加图片或文件'));
  await pumpFrames(tester);
  await tester.tap(find.text(menuLabel));
  await pumpFrames(tester);
}

Future<Finder> waitForPhoto(WidgetTester tester) async {
  final box = find.byKey(const ValueKey('draft-crop'));
  for (var i = 0; i < 30 && box.evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  expect(box, findsOneWidget);
  return box;
}

DraftAttachment textFile(String name, [String body = 'hello']) =>
    DraftAttachment.sniff(name, Uint8List.fromList(body.codeUnits));

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  setUpAll(() => chatClock = () => DateTime(2026, 10, 23, 9));

  group('sniffing and limits', () {
    test('inline images are recognised by their bytes, not the name', () {
      expect(inlineImageType(tinyPng), 'image/png');
      expect(inlineImageType(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0])), 'image/jpeg');
      expect(inlineImageType(Uint8List.fromList('GIF89a'.codeUnits)), 'image/gif');
      expect(inlineImageType(Uint8List.fromList('RIFF\x00\x00\x00\x00WEBPVP8 '.codeUnits)), 'image/webp');
      // HEIC and friends are not inline types: they go as files.
      expect(inlineImageType(Uint8List.fromList('\x00\x00\x00\x18ftypheic'.codeUnits)), isNull);
      expect(DraftAttachment.sniff('photo.png', Uint8List.fromList('not a png'.codeUnits)).isImage, isFalse);
      expect(DraftAttachment.sniff('scan', tinyPng).isImage, isTrue);
    });

    test('sizes read like a file manager', () {
      expect(formatBytes(12), '12 B');
      expect(formatBytes(860 * 1024), '860 KB');
      expect(formatBytes((1.2 * 1024 * 1024).round()), '1.2 MB');
      expect(formatBytes(42 * 1024 * 1024), '42 MB');
    });

    test('empty and oversized attachments are refused with a reason', () {
      expect(attachmentProblem(textFile('a.txt', '')), contains('空文件'));
      expect(
        attachmentProblem(DraftAttachment(name: 'big.zip', bytes: Uint8List(maxFileBytes + 1))),
        contains('200 MB'),
      );
      expect(attachmentProblem(textFile('ok.txt')), isNull);
    });
  });

  group('composer', () {
    testWidgets('＋ offers 相册 / 拍照 / 文件, and a picked file waits in the tray', (tester) async {
      final harness = ChatHarness(session: 's1')..picker.files = [textFile('notes.md')];
      await pumpScreen(tester, harness);

      await tester.tap(find.bySemanticsLabel('添加图片或文件'));
      await pumpFrames(tester);
      expect(find.text('相册'), findsOneWidget);
      expect(find.text('拍照'), findsOneWidget);
      expect(find.text('文件'), findsOneWidget);

      await tester.tap(find.text('文件'));
      await pumpFrames(tester);
      expect(harness.picker.calls, ['files']);
      expect(find.byType(ComposerTray), findsOneWidget);
      expect(find.text('notes.md'), findsOneWidget);
      expect(find.text('MD · 5 B'), findsOneWidget);
    });

    testWidgets('cropping changes only the selected draft after confirmation', (tester) async {
      final bytes = img.encodePng(img.Image(width: 80, height: 40, numChannels: 4));
      final a = DraftAttachment.sniff('scan.png', bytes);
      final b = DraftAttachment.sniff('scan.png', bytes);
      final harness = ChatHarness(session: 's1')..picker.images = [a, b];
      await pumpScreen(tester, harness);
      await attachFrom(tester, '相册');
      await tester.tap(find.bySemanticsLabel('图片').at(1));
      await pumpFrames(tester);
      final box = find.byKey(const ValueKey('draft-crop'));
      Future<void> edit() async {
        await tester.tap(find.text('裁剪'));
        await pumpFrames(tester);
        for (var i = 0; i < 30 && box.evaluate().isEmpty; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
        final rect = tester.getRect(box);
        await tester.dragFrom(rect.centerRight - const Offset(2, 0), Offset(-rect.width / 2, 0));
        await tester.pump();
      }

      await edit();
      await tester.tap(find.text('取消'));
      await pumpFrames(tester);
      expect(tester.widget<ComposerTray>(find.byType(ComposerTray, skipOffstage: false)).items, [a, b]);
      await edit();
      await tester.tap(find.text('完成'));
      for (var i = 0; i < 30 && box.evaluate().isNotEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await pumpFrames(tester);
      }
      await pumpFrames(tester);
      final tray = tester.widget<ComposerTray>(find.byType(ComposerTray));
      expect(tray.items.first, same(a));
      final edited = img.decodePng(tray.items.last.bytes)!;
      expect(edited.width, inInclusiveRange(39, 41));
      expect(edited.height, 40);
      expect(edited.getPixel(1, 1).a, 0);
      expect(img.decodePng(b.bytes)!.width, 80);
      expect(harness.controllers['s1']!.sent, isEmpty);
    });

    testWidgets('highlighting keeps the whole image and only marks the draft copy', (tester) async {
      final bytes = img.encodePng(img.Image(width: 120, height: 80, numChannels: 4));
      final original = DraftAttachment.sniff('page.png', bytes);
      final harness = ChatHarness(session: 's1')..picker.images = [original];
      await pumpScreen(tester, harness);
      await attachFrom(tester, '相册');
      await tester.tap(find.bySemanticsLabel('图片').first);
      await pumpFrames(tester);
      await tester.tap(find.text('裁剪'));
      await pumpFrames(tester);
      final box = find.byKey(const ValueKey('draft-crop'));
      for (var i = 0; i < 30 && box.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      final rect = tester.getRect(box);
      await tester.dragFrom(rect.centerRight - const Offset(2, 0), Offset(-rect.width / 2, 0));
      await tester.pump();
      await tester.tap(find.text('框选重点'));
      await tester.pump();
      await tester.tap(find.text('完成'));
      for (var i = 0; i < 30 && box.evaluate().isNotEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await pumpFrames(tester);
      }
      await pumpFrames(tester);
      final edited = img.decodePng(tester.widget<ComposerTray>(find.byType(ComposerTray)).items.single.bytes)!;
      expect((edited.width, edited.height), (120, 80));
      expect(
        [for (var x = 57; x <= 63; x++) edited.getPixel(x, 40)].any((p) => p.r > 180 && p.g < 100 && p.a > 0),
        isTrue,
      );
      expect(edited.getPixel(90, 40).a, 0);
      expect(img.decodePng(original.bytes)!.getPixel(60, 40).a, 0);
      expect(harness.controllers['s1']!.sent, isEmpty);
    });

    testWidgets('twenty images retain their order and the last removal updates the count', (tester) async {
      final picked = [for (var i = 1; i <= 20; i++) DraftAttachment.sniff('photo-$i.png', tinyPng)];
      final harness = ChatHarness(session: 's1')..picker.images = picked;
      await pumpScreen(tester, harness);
      await attachFrom(tester, '相册');
      expect(find.text('20/20'), findsOneWidget);
      final tray = tester.widget<ComposerTray>(find.byType(ComposerTray));
      expect(tray.items, orderedEquals(picked));
      tray.onRemove(picked.last);
      await tester.pump();
      expect(find.text('19/20'), findsOneWidget);
      harness.picker.images = [picked.last];
      await attachFrom(tester, '相册');
      expect(harness.picker.calls, ['images:20', 'images:1']);
      await tester.tap(find.byIcon(AppIcons.send));
      await pumpFrames(tester);
      expect(harness.controllers['s1']!.sentAttachments.single, orderedEquals(picked));
    });

    testWidgets('a long screenshot has a bounded thumbnail and keeps the original bytes', (tester) async {
      final bytes = img.encodePng(img.Image(width: 128, height: 4096));
      final draft = DraftAttachment.sniff('long.png', bytes);
      await tester.pumpWidget(testApp(Scaffold(body: SentAttachments.pending([draft]))));
      final finder = find.descendant(of: find.byType(SentAttachments), matching: find.byType(Image));
      final provider = tester.widget<Image>(finder).image as ResizeImage;
      final dpr = MediaQuery.devicePixelRatioOf(tester.element(finder));
      expect(provider.height, (208 * dpr).round());
      expect(provider.width, provider.height);
      expect(provider.policy, ResizeImagePolicy.fit);
      expect((provider.imageProvider as MemoryImage).bytes, same(bytes));
    });

    testWidgets('an attachment alone can be sent, and the tray empties', (tester) async {
      final harness = ChatHarness(session: 's1')..picker.images = [DraftAttachment.sniff('cat.png', tinyPng)];
      await pumpScreen(tester, harness);
      await attachFrom(tester, '相册');
      expect(harness.picker.calls, ['images:$maxAttachments']);

      await tester.tap(find.byIcon(AppIcons.send));
      await pumpFrames(tester);

      final controller = harness.controllers['s1']!;
      expect(controller.sent, ['']);
      expect(controller.sentAttachments.single.single.name, 'cat.png');
      expect(controller.sentAttachments.single.single.mediaType, 'image/png');
      expect(find.byType(ComposerTray), findsNothing);
    });

    testWidgets('removing from the tray drops just that one', (tester) async {
      final harness = ChatHarness(session: 's1')..picker.files = [textFile('a.txt'), textFile('b.txt')];
      await pumpScreen(tester, harness);
      await attachFrom(tester, '文件');

      await tester.tap(find.bySemanticsLabel('移除「a.txt」'));
      await pumpFrames(tester);
      expect(find.text('a.txt'), findsNothing);
      expect(find.text('b.txt'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '看看这个');
      await tester.tap(find.byIcon(AppIcons.send));
      await pumpFrames(tester);
      final controller = harness.controllers['s1']!;
      expect(controller.sent, ['看看这个']);
      expect([for (final a in controller.sentAttachments.single) a.name], ['b.txt']);
    });

    testWidgets('with attachments a "/" line is a message, not a command', (tester) async {
      final harness = ChatHarness(session: 's1')..picker.files = [textFile('log.txt')];
      await pumpScreen(tester, harness);
      await attachFrom(tester, '文件');

      await tester.enterText(find.byType(TextField), '/compact');
      await tester.pump();
      await tester.tap(find.byIcon(AppIcons.send));
      await pumpFrames(tester);
      final controller = harness.controllers['s1']!;
      expect(controller.commandLines, isEmpty);
      expect(controller.sent, ['/compact']);
    });

    testWidgets('oversized picks are refused with a note, the rest kept', (tester) async {
      final harness = ChatHarness(session: 's1')
        ..picker.files = [DraftAttachment(name: 'huge.bin', bytes: Uint8List(maxFileBytes + 1)), textFile('small.txt')];
      await pumpScreen(tester, harness);
      await attachFrom(tester, '文件');
      expect(find.text('small.txt'), findsOneWidget);
      expect(find.text('huge.bin'), findsNothing);
      expect(find.textContaining('超过 200 MB'), findsOneWidget);
    });

    testWidgets('a new photo waits for confirmation and keeps its bytes when untouched', (tester) async {
      final original = DraftAttachment.sniff('camera.png', tinyPng);
      final harness = ChatHarness(session: 's1')..picker.photo = original;
      await pumpScreen(tester, harness);
      await attachFrom(tester, '拍照');
      await waitForPhoto(tester);
      expect(find.byType(ComposerTray), findsNothing);
      await tester.tap(find.text('使用原图'));
      await pumpFrames(tester);
      expect(tester.widget<ComposerTray>(find.byType(ComposerTray)).items.single, same(original));
      expect(harness.controllers['s1']!.sent, isEmpty);
    });

    testWidgets('retaking replaces a capture and backing out does not attach it', (tester) async {
      final harness = ChatHarness(session: 's1')..picker.photo = DraftAttachment.sniff('a.png', tinyPng);
      await pumpScreen(tester, harness);
      await attachFrom(tester, '拍照');
      await waitForPhoto(tester);
      harness.picker.photo = DraftAttachment.sniff('b.png', tinyPng);
      await tester.tap(find.text('重拍'));
      await pumpFrames(tester);
      await waitForPhoto(tester);
      expect(harness.picker.calls, ['camera', 'camera']);
      await tester.tap(find.text('取消'));
      await pumpFrames(tester);
      expect(find.byType(ComposerTray), findsNothing);
      expect(harness.controllers['s1']!.sent, isEmpty);
    });

    testWidgets('a clockwise turn and a fixed crop export the displayed pixels', (tester) async {
      final page = img.Image(width: 160, height: 96);
      for (final pixel in page) {
        pixel.setRgb(pixel.y < 48 ? 255 : 0, 0, pixel.y < 48 ? 0 : 255);
      }
      final original = DraftAttachment.sniff('notes.png', img.encodePng(page));
      final harness = ChatHarness(session: 's1')..picker.photo = original;
      await pumpScreen(tester, harness);
      await attachFrom(tester, '拍照');
      final box = await waitForPhoto(tester);
      await tester.tap(find.byTooltip('顺时针旋转 90°'));
      await tester.pump();
      expect(tester.getSize(box).aspectRatio, closeTo(96 / 160, .001));
      await tester.tap(find.text('16:9'));
      await tester.pump();
      final area = tester.getRect(box);
      final right = Offset(area.right - 1, area.center.dy);
      await tester.dragFrom(right, Offset(-area.width / 3, 0));
      await tester.pump();
      await tester.tap(find.text('完成'));
      for (var i = 0; i < 30 && box.evaluate().isNotEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await pumpFrames(tester);
      }
      await pumpFrames(tester);
      final copy = tester.widget<ComposerTray>(find.byType(ComposerTray)).items.single;
      final edited = img.decodeImage(copy.bytes)!;
      expect(edited.width, lessThan(96));
      expect(edited.width, greaterThan(48));
      expect(edited.width * 9, edited.height * 16);
      expect(edited.getPixel(2, 2).b, greaterThan(200));
      expect(edited.getPixel(edited.width - 2, 2).r, greaterThan(200));
      expect(img.decodePng(original.bytes)!.width, 160);
      expect(harness.controllers['s1']!.sent, isEmpty);
    });

    testWidgets('a cancelled camera adds nothing', (tester) async {
      final harness = ChatHarness(session: 's1');
      await pumpScreen(tester, harness);
      await attachFrom(tester, '拍照');
      expect(harness.picker.calls, ['camera']);
      expect(find.byType(ComposerTray), findsNothing);
    });

    testWidgets('stream refreshes neither create nor restore a removed keyboard image', (tester) async {
      final harness = ChatHarness(session: 's1');
      await pumpScreen(tester, harness);
      final tray = find.byType(ComposerTray);
      Future<void> reply(String text, {bool streaming = true}) async {
        harness.controllers['s1']!.emit(
          ChatState(
            loading: false,
            running: streaming,
            items: [AssistantChatItem(id: 'a', seq: 4, text: text, reasoning: '', streaming: streaming)],
          ),
        );
        await pumpFrames(tester, 3);
      }

      await reply('first');
      expect(tray, findsNothing);
      await tester.showKeyboard(find.byType(TextField));
      final editable = tester.state<EditableTextState>(find.byType(EditableText));
      editable.insertContent(KeyboardInsertedContent(mimeType: 'image/png', uri: 'content://image', data: tinyPng));
      await pumpFrames(tester);
      expect(tester.widget<ComposerTray>(tray).items.single.bytes, tinyPng);
      await tester.tap(find.descendant(of: tray, matching: find.byIcon(AppIcons.close)));
      await pumpFrames(tester);
      expect(tray, findsNothing);
      await reply('first update');
      await reply('first update done', streaming: false);
      expect(tray, findsNothing);
      expect(harness.controllers['s1']!.sent, isEmpty);
    });

    testWidgets('cold start advertises image insertion before the engine connects', (tester) async {
      final harness = ChatHarness(connected: false);
      await pumpScreen(tester, harness);
      final field = find.byType(TextField);
      await tester.showKeyboard(field);
      expect(tester.testTextInput.setClientArgs?['contentCommitMimeTypes'], contains('image/png'));
      final editable = tester.state<EditableTextState>(find.byType(EditableText));
      editable.insertContent(KeyboardInsertedContent(mimeType: 'image/png', uri: 'content://clip', data: tinyPng));
      await tester.pump();
      final tray = tester.widget<ComposerTray>(find.byType(ComposerTray));
      expect(tray.items.single.bytes, tinyPng);
    });

    testWidgets('disconnected: the ＋ is disabled', (tester) async {
      final harness = ChatHarness(session: 's1', connected: false);
      await pumpScreen(tester, harness);
      await tester.tap(find.bySemanticsLabel('添加图片或文件'));
      await pumpFrames(tester);
      expect(find.text('相册'), findsNothing);
    });
  });

  group('bubble', () {
    testWidgets('an in-flight message shows its images and files above the text', (tester) async {
      final harness = ChatHarness(
        session: 's1',
        states: {
          's1': ChatState(
            loading: false,
            pending: [
              PendingPrompt(
                requestId: 'r1',
                text: '帮我看看',
                time: DateTime(2026, 10, 23, 9),
                attachments: [DraftAttachment.sniff('cat.png', tinyPng), textFile('report.pdf')],
              ),
            ],
          ),
        },
      );
      await pumpScreen(tester, harness);
      expect(find.byType(SentAttachments), findsOneWidget);
      expect(find.text('report.pdf'), findsOneWidget);
      expect(find.text('帮我看看'), findsOneWidget);
      // Images sit above the text, not inside the bubble.
      final image = tester.getCenter(find.bySemanticsLabel('图片').first);
      final text = tester.getCenter(find.text('帮我看看'));
      expect(image.dy, lessThan(text.dy));
    });
  });
}

import 'dart:ui' as ui;

import 'package:dsh_app/ui/chat/composer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

void main() {
  Future<(TextEditingController, FocusNode)> pump(
    WidgetTester tester, {
    String text = '',
    bool running = false,
    bool enterSends = false,
    bool connected = true,
    bool busy = false,
    bool sessionReady = true,
    VoidCallback? send,
    VoidCallback? stop,
  }) async {
    final input = TextEditingController(text: text);
    final focus = FocusNode();
    addTearDown(input.dispose);
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: Composer(
            controller: input,
            focusNode: focus,
            connected: connected,
            busy: busy,
            sessionReady: sessionReady,
            hardwareEnterSends: enterSends,
            running: running,
            onSend: send ?? () {},
            onStop: stop ?? () {},
          ),
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    expect(tester.widget<TextField>(find.byType(TextField)).contentInsertionConfiguration, isNull);
    return (input, focus);
  }

  testWidgets('IME image bytes offered as text leave a draft and its selection intact', (tester) async {
    final (input, _) = await pump(tester, text: '草稿');
    input.selection = const TextSelection.collapsed(offset: 1);
    final old = input.value;
    tester.testTextInput.enterText('草\ufffdPNG\r\n\x1a\n\x00\x00\x00\rIHDR稿');
    await tester.pump();
    expect(input.value, old);
    tester.testTextInput.enterText('草图\n正文');
    await tester.pump();
    expect(input.text, '草图\n正文');
  });

  for (final modifier in [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.metaLeft]) {
    testWidgets('${modifier.keyLabel} + Enter sends once without adding a newline', (tester) async {
      var sends = 0;
      final (input, _) = await pump(tester, text: '草稿', send: () => sends++);
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(modifier);
      expect(sends, 1);
      expect(input.text, '草稿');
    });
  }

  testWidgets('opt-in Enter sends once; Shift+Enter and software IME keep newlines', (tester) async {
    var sends = 0;
    final (input, _) = await pump(tester, text: '草稿', enterSends: true, send: () => sends++);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(sends, 1);
    expect(input.text, '草稿');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(sends, 1);
    expect(tester.widget<TextField>(find.byType(TextField)).textInputAction, TextInputAction.newline);
    await tester.testTextInput.receiveAction(TextInputAction.newline);
    expect(sends, 1);
  });

  testWidgets('Shift+arrows extends and shrinks a selection across wrapped lines', (tester) async {
    final (input, _) = await pump(tester, text: 'abcde\n${'draft ' * 30}\nlast');
    const anchor = 10;
    input.selection = const TextSelection.collapsed(offset: anchor);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    try {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      expect(input.selection.baseOffset, anchor);
      expect(input.selection.extentOffset, anchor + 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      expect(input.selection.isCollapsed, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      expect(input.selection.baseOffset, anchor);
      expect(input.selection.extentOffset, inExclusiveRange(anchor, input.text.indexOf('last')));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      expect(input.selection.extentOffset, anchor);
    } finally {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    }
  });

  Future<void> androidKey(
    WidgetTester tester,
    LogicalKeyboardKey key,
    int code, {
    int device = -1,
    int meta = 0,
  }) async {
    final enter = key == LogicalKeyboardKey.enter;
    for (final down in [true, false]) {
      tester.binding.platformDispatcher.onKeyData!(
        ui.KeyData(
          type: down ? ui.KeyEventType.down : ui.KeyEventType.up,
          logical: key.keyId,
          physical: enter ? PhysicalKeyboardKey.enter.usbHidUsage : LogicalKeyboardKey.androidPlane | code,
          character: null,
          timeStamp: Duration.zero,
          synthesized: false,
        ),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        SystemChannels.keyEvent.name,
        SystemChannels.keyEvent.codec.encodeMessage({
          'type': down ? 'keydown' : 'keyup',
          'keymap': 'android',
          'keyCode': code,
          'scanCode': enter ? 28 : 0,
          'deviceId': device,
          'metaState': down ? meta : 0,
        }),
        (_) {},
      );
    }
  }

  testWidgets('Android missing Ctrl up cannot turn arrows and backspace into word edits', (tester) async {
    final (input, _) = await pump(tester, text: 'abcdef');
    input.selection = const TextSelection.collapsed(offset: 4);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    try {
      // The framework still holds Ctrl, but the new physical keyboard
      // event says it is no longer pressed.
      await androidKey(tester, LogicalKeyboardKey.arrowLeft, 21, device: 9);
      expect(input.selection.extentOffset, 3);
      await androidKey(tester, LogicalKeyboardKey.arrowRight, 22, device: 9);
      expect(input.selection.extentOffset, 4);
      await androidKey(tester, LogicalKeyboardKey.backspace, 67, device: 9);
      expect(input.text, 'abcef');
      // A genuine Ctrl+Left should keep the platform's word navigation.
      await androidKey(tester, LogicalKeyboardKey.arrowLeft, 21, device: 9, meta: 0x3000);
      expect(input.selection.extentOffset, 0);
    } finally {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    }
  });

  for (final device in [-1, 9]) {
    testWidgets('Android missing Alt up does not delete a whole line (device $device)', (tester) async {
      final (input, _) = await pump(tester, text: '输入一行汉字');
      input.selection = TextSelection.collapsed(offset: input.text.length);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      try {
        await androidKey(tester, LogicalKeyboardKey.backspace, 67, device: device);
        expect(input.text, '输入一行汉');
        input.selection = const TextSelection.collapsed(offset: 2);
        await androidKey(tester, LogicalKeyboardKey.delete, 112, device: device);
        expect(input.text, '输入行汉');
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      }
    });
  }

  testWidgets('Android Alt+Backspace still deletes to the beginning of the line', (tester) async {
    final (input, _) = await pump(tester, text: '第一行\n第二行');
    input.selection = TextSelection.collapsed(offset: input.text.length);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    try {
      await androidKey(tester, LogicalKeyboardKey.backspace, 67, device: 9, meta: 0x12);
      expect(input.text, '第一行\n');
    } finally {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    }
  });

  testWidgets('Android physical Enter also reads Ctrl from the current event', (tester) async {
    var sends = 0;
    await pump(tester, text: '草稿', send: () => sends++);
    await androidKey(tester, LogicalKeyboardKey.enter, 66, device: 9, meta: 0x3000);
    expect(sends, 1);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    try {
      await androidKey(tester, LogicalKeyboardKey.enter, 66, device: 9);
      expect(sends, 1, reason: 'a stale Ctrl key cannot send the next draft');
    } finally {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    }
  });

  testWidgets('Android physical Shift+Enter without a separate Shift event still inserts a line', (tester) async {
    var sends = 0;
    await pump(tester, text: '草稿', enterSends: true, send: () => sends++);
    await androidKey(tester, LogicalKeyboardKey.enter, 66, device: 9, meta: 0x41);
    expect(sends, 0);
  });

  testWidgets('#2156 Android missing Shift up must not extend a new selection', (tester) async {
    final (input, _) = await pump(tester, text: 'abcde');
    input.selection = const TextSelection.collapsed(offset: 2);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    try {
      await androidKey(tester, LogicalKeyboardKey.arrowRight, 22, meta: 0x41);
      expect(input.selection, const TextSelection(baseOffset: 2, extentOffset: 3));
      await androidKey(tester, LogicalKeyboardKey.arrowRight, 22, meta: 0x41);
      expect(input.selection.textInside(input.text), 'cd');
      await androidKey(tester, LogicalKeyboardKey.arrowLeft, 21, meta: 0x41);
      expect(input.selection.textInside(input.text), 'c');
      input.selection = const TextSelection.collapsed(offset: 2);
      // The input method changed without a key-up. This DPAD event has no Shift.
      await androidKey(tester, LogicalKeyboardKey.arrowRight, 22);
      expect(input.selection, const TextSelection.collapsed(offset: 3));
      await androidKey(tester, LogicalKeyboardKey.arrowLeft, 21);
      expect(input.selection, const TextSelection.collapsed(offset: 2));
    } finally {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    }
  });

  testWidgets('#2156 physical Ctrl+Shift+Left still selects a word', (tester) async {
    final (input, _) = await pump(tester, text: 'first second');
    input.selection = TextSelection.collapsed(offset: input.text.length);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    try {
      await androidKey(tester, LogicalKeyboardKey.arrowLeft, 21, device: 9, meta: 0x3041);
      expect(input.selection.textInside(input.text), 'second');
    } finally {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    }
  });

  testWidgets('#2156 Android generic Shift moves by a whole grapheme', (tester) async {
    const cluster = '👩‍🔬';
    final (input, _) = await pump(tester, text: 'a${cluster}b');
    input.selection = const TextSelection.collapsed(offset: 1);
    await androidKey(tester, LogicalKeyboardKey.arrowRight, 22, meta: 1);
    expect(input.selection.textInside(input.text), cluster);
    await androidKey(tester, LogicalKeyboardKey.arrowLeft, 21, meta: 1);
    expect(input.selection.extentOffset, 1);
    expect(input.selection.isCollapsed, isTrue);
  });

  testWidgets('Android virtual arrows carry Shift in the arrow metadata only', (tester) async {
    final (input, _) = await pump(tester, text: 'abcde\n${'draft ' * 30}\nlast');
    const anchor = 10;
    input.selection = const TextSelection.collapsed(offset: anchor);
    await tester.pump();

    // The engine dispatches a DPAD key, but no physical Shift key for device -1.
    Future<void> arrow(LogicalKeyboardKey key, int code, {bool shift = true}) =>
        androidKey(tester, key, code, meta: shift ? 0x41 : 0);

    await arrow(LogicalKeyboardKey.arrowRight, 22);
    expect(input.selection, const TextSelection(baseOffset: anchor, extentOffset: anchor + 1));
    await arrow(LogicalKeyboardKey.arrowLeft, 21);
    expect(input.selection.isCollapsed, isTrue);
    await arrow(LogicalKeyboardKey.arrowDown, 20);
    expect(input.selection.baseOffset, anchor);
    expect(input.selection.extentOffset, inExclusiveRange(anchor, input.text.lastIndexOf('\n')));
    await arrow(LogicalKeyboardKey.arrowUp, 19);
    expect(input.selection.extentOffset, anchor);
    await arrow(LogicalKeyboardKey.arrowLeft, 21, shift: false);
    expect(input.selection, const TextSelection.collapsed(offset: anchor - 1));
  });

  testWidgets('Android keyboard Enter without a scan code is not an external key', (tester) async {
    var sends = 0;
    final (_, node) = await pump(tester, text: '草稿', enterSends: true, send: () => sends++);
    final focus = tester.widget<Focus>(
      find.byWidgetPredicate((w) => w is Focus && !w.canRequestFocus && w.skipTraversal && w.onKeyEvent != null).first,
    );
    // Flutter's test scan-code map cannot synthesize a key with no scan code.
    for (final keyCode in [0, 66, 160]) {
      final event = KeyDownEvent(
        logicalKey: keyCode == 160 ? LogicalKeyboardKey.numpadEnter : LogicalKeyboardKey.enter,
        physicalKey: PhysicalKeyboardKey(LogicalKeyboardKey.androidPlane + keyCode),
        timeStamp: Duration.zero,
      );
      expect(focus.onKeyEvent!(node, event), KeyEventResult.ignored);
      expect(sends, 0);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(sends, 1);
  });

  testWidgets('holding Enter does not send repeatedly or insert repeat newlines', (tester) async {
    var sends = 0;
    final (_, node) = await pump(tester, text: '草稿', enterSends: true, send: () => sends++);
    final focus = tester.widget<Focus>(
      find.byWidgetPredicate((w) => w is Focus && !w.canRequestFocus && w.skipTraversal && w.onKeyEvent != null).first,
    );
    expect(
      focus.onKeyEvent!(
        node,
        const KeyRepeatEvent(
          physicalKey: PhysicalKeyboardKey.enter,
          logicalKey: LogicalKeyboardKey.enter,
          timeStamp: Duration(milliseconds: 30),
        ),
      ),
      KeyEventResult.handled,
    );
    expect(sends, 0);
  });

  testWidgets('opt-in Enter leaves IME composition alone and supports numpad Enter', (tester) async {
    var sends = 0;
    final (input, _) = await pump(tester, text: '拼', enterSends: true, send: () => sends++);
    input.value = const TextEditingValue(text: '拼', composing: TextRange(start: 0, end: 1));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(sends, 0);
    input.clearComposing();
    await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
    expect(sends, 1);
  });

  for (final disabled in ['disconnected', 'busy', 'unready', 'empty']) {
    testWidgets('opt-in Enter cannot send when $disabled', (tester) async {
      var sends = 0;
      await pump(
        tester,
        text: disabled == 'empty' ? '' : '草稿',
        enterSends: true,
        connected: disabled != 'disconnected',
        busy: disabled == 'busy',
        sessionReady: disabled != 'unready',
        send: () => sends++,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(sends, 0);
    });
  }

  testWidgets('empty running composer swallows Ctrl+Enter; ordinary Enter does not send', (tester) async {
    var sends = 0;
    var stops = 0;
    await pump(tester, running: true, send: () => sends++, stop: () => stops++);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(sends, 0);
    expect(stops, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(sends, 0);
  });

  testWidgets('Escape requires two down events within 500ms and swallows the first', (tester) async {
    var stops = 0;
    final (_, node) = await pump(tester, running: true, stop: () => stops++);
    final focus = tester.widget<Focus>(
      find.byWidgetPredicate((w) => w is Focus && !w.canRequestFocus && w.skipTraversal && w.onKeyEvent != null).first,
    );
    KeyEventResult escape(int ms) => focus.onKeyEvent!(
      node,
      KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.escape,
        logicalKey: LogicalKeyboardKey.escape,
        timeStamp: Duration(milliseconds: ms),
      ),
    );
    expect(escape(0), KeyEventResult.handled);
    expect(stops, 0);
    expect(escape(600), KeyEventResult.handled);
    expect(stops, 0);
    expect(escape(900), KeyEventResult.handled);
    expect(stops, 1);
  });

  testWidgets('idle Escape and composing Enter are ignored', (tester) async {
    final (input, node) = await pump(tester);
    final focus = tester.widget<Focus>(
      find.byWidgetPredicate((w) => w is Focus && !w.canRequestFocus && w.skipTraversal && w.onKeyEvent != null).first,
    );
    expect(
      focus.onKeyEvent!(
        node,
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.escape,
          logicalKey: LogicalKeyboardKey.escape,
          timeStamp: Duration.zero,
        ),
      ),
      KeyEventResult.ignored,
    );
    input.value = const TextEditingValue(text: '拼', composing: TextRange(start: 0, end: 1));
    expect(
      focus.onKeyEvent!(
        node,
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.enter,
          logicalKey: LogicalKeyboardKey.enter,
          timeStamp: Duration.zero,
        ),
      ),
      KeyEventResult.ignored,
    );
  });
}

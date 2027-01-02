// 回复里的宽表格、代码块横滑时不带出两侧的栏,走真实首页和聊天列表。
//
// 手指按真机节奏分小步移动:一步跨过所有阈值会掩盖竞技场里谁先认下手势。

import 'dart:ui' show GestureSettings;

import 'package:dsh_app/state/adaptive_layout_state.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/ui/chat/render/code_block.dart';
import 'package:dsh_app/ui/shell/quick_panel.dart';
import 'package:dsh_app/ui/shell/sessions_drawer.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import '../chat/support/sample_chat.dart';
import 'adaptive/support.dart';

String _table(int columns) =>
    '| ${List.generate(columns, (i) => 'column $i').join(' | ')} |\n'
    '|${' --- |' * columns}\n'
    '${List.generate(8, (r) => '| ${List.generate(columns, (i) => 'value $r $i').join(' | ')} |').join('\n')}';

final _wide = _table(14);
final _fits = _table(2);
final _code = '```dart\n${'final longLine = "${'x' * 300}";\n' * 8}```';

class _Chat {
  _Chat(this.tester, this.list, this._content);

  final WidgetTester tester;
  final ScrollPosition list;
  final ScrollableState _content;

  ScrollPosition get content => _content.position;

  /// The middle of the content where it is now: the list moves it.
  Offset get at => tester.getCenter(find.byWidget(_content.widget));
}

Finder get _drawer => find.byType(SessionsDrawer);
Finder get _panel => find.byType(QuickPanel);

/// [block] with prose above it, at the bottom of the conversation.
Future<_Chat> _pump(WidgetTester tester, String block, {double? slop = 8}) async {
  useWindow(tester, const Size(390, 844));
  if (slop != null) {
    tester.view.gestureSettings = GestureSettings(physicalTouchSlop: slop * tester.view.devicePixelRatio);
  }
  mockClipboard(tester);
  final reply = [...List.filled(40, 'A paragraph of reply text.'), block, ...List.filled(4, 'Closing words.')];
  await tester.pumpWidget(
    homeApp(
      prefs: const LayoutPrefs(loaded: true),
      chat: (_) => ChatState(loading: false, items: [user(1, 'q'), assistant(2, reply.join('\n\n'))]),
    ),
  );
  await pumpFrames(tester, 8);
  final inside = block == _code ? find.byType(CodeBlock) : find.textContaining('column 0', findRichText: true).first;
  final scrollable = tester
      .stateList<ScrollableState>(
        block == _code
            ? find.descendant(of: inside, matching: find.byType(Scrollable))
            : find.ancestor(of: inside, matching: find.byType(Scrollable)),
      )
      .firstWhere((s) => s.axisDirection == AxisDirection.right);
  final list = tester
      .stateList<ScrollableState>(find.ancestor(of: inside, matching: find.byType(Scrollable)))
      .firstWhere((s) => s.position.axis == Axis.vertical);
  return _Chat(tester, list.position, scrollable);
}

/// Lets the list coast: a flick down over [chat]'s content, two frames in.
Future<void> _coast(WidgetTester tester, _Chat chat) async {
  await tester.flingFrom(chat.at, const Offset(0, 60), 900);
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pump(const Duration(milliseconds: 50));
  expect(chat.list.isScrollingNotifier.value, isTrue);
}

/// One finger from [from] through [moves]; whether a side showed on the way.
Future<bool> _drag(WidgetTester tester, Offset from, List<Offset> moves) async {
  final finger = await tester.startGesture(from);
  var side = false;
  for (final by in moves) {
    await finger.moveBy(by);
    await tester.pump(const Duration(milliseconds: 16));
    side |= _drawer.evaluate().isNotEmpty || _panel.evaluate().isNotEmpty;
  }
  await finger.up();
  await pumpFrames(tester, 8);
  return side;
}

List<Offset> _steps(double dx, {double dy = 0, int count = 20}) => List.filled(count, Offset(dx, dy));

void main() {
  setUpAll(loadTestFonts);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    freezeClocks();
  });
  tearDown(thawClocks);

  group('列表还在滚', () {
    // Android 的阈值和 Flutter 默认的。
    for (final slop in <double?>[8, null]) {
      for (final (name, block) in [('表格', _wide), ('代码块', _code)]) {
        testWidgets('按停后横滑,$name跟手,侧栏不动(阈值 ${slop ?? '默认'})', (tester) async {
          final chat = await _pump(tester, block, slop: slop);
          await _coast(tester, chat);
          expect(await _drag(tester, chat.at, _steps(-6)), isFalse);
          expect(chat.content.pixels, greaterThan(90));

          await _coast(tester, chat);
          expect(await _drag(tester, chat.at, _steps(6, count: 40)), isFalse, reason: '往回滑到头也停住');
          expect(chat.content.pixels, 0);
        });
      }
    }

    testWidgets('斜着滑也归表格', (tester) async {
      final chat = await _pump(tester, _wide);
      await _coast(tester, chat);
      expect(await _drag(tester, chat.at, _steps(-6, dy: 3)), isFalse);
      expect(chat.content.pixels, greaterThan(90));
    });

    testWidgets('竖着滑仍归列表', (tester) async {
      final chat = await _pump(tester, _wide);
      await _coast(tester, chat);
      final before = chat.list.pixels;
      expect(await _drag(tester, chat.at, _steps(1, dy: 8)), isFalse);
      expect(chat.list.pixels, lessThan(before - 90));
      expect(chat.content.pixels, 0);
    });

    testWidgets('没溢出的表格上横滑,照旧开侧栏', (tester) async {
      final chat = await _pump(tester, _fits);
      await _coast(tester, chat);
      expect(await _drag(tester, chat.at, _steps(6, count: 40)), isTrue);
      expect(_drawer, findsOneWidget);
    });
  });

  testWidgets('滑到头继续滑、快速甩,都停在表格里', (tester) async {
    final chat = await _pump(tester, _wide);
    expect(await _drag(tester, chat.at, _steps(6)), isFalse);
    expect(await _drag(tester, chat.at, [..._steps(-6, count: 10), ..._steps(6, count: 40)]), isFalse);
    expect(await _drag(tester, chat.at, _steps(60, count: 4)), isFalse);
    chat.content.jumpTo(chat.content.maxScrollExtent);
    await tester.pump();
    expect(await _drag(tester, chat.at, _steps(-6)), isFalse);
    expect(await _drag(tester, chat.at, _steps(-60, count: 4)), isFalse);
    expect(chat.content.pixels, chat.content.maxScrollExtent);
  });

  testWidgets('松手后从表格外起手,能开侧栏', (tester) async {
    final chat = await _pump(tester, _wide);
    expect(await _drag(tester, chat.at, _steps(6)), isFalse);
    final outside = tester.getCenter(find.textContaining('Closing words', findRichText: true).last);
    expect(await _drag(tester, outside, _steps(6, count: 40)), isTrue);
    expect(_drawer, findsOneWidget);
  });

  testWidgets('从屏幕边缘起手,两侧都能开', (tester) async {
    final chat = await _pump(tester, _wide);
    await _drag(tester, Offset(6, chat.at.dy), _steps(6, count: 40));
    expect(_drawer, findsOneWidget);
    await tester.binding.handlePopRoute();
    await pumpFrames(tester, 8);
    await _drag(tester, Offset(384, chat.at.dy), _steps(-6, count: 40));
    expect(_panel, findsOneWidget);
  });

  testWidgets('没溢出的表格上,左右横滑照旧开两侧', (tester) async {
    final chat = await _pump(tester, _fits);
    expect(chat.content.maxScrollExtent, 0);
    await _drag(tester, chat.at, _steps(6, count: 40));
    expect(_drawer, findsOneWidget);
    await tester.binding.handlePopRoute();
    await pumpFrames(tester, 8);
    await _drag(tester, chat.at, _steps(-6, count: 40));
    expect(_panel, findsOneWidget);
  });

  testWidgets('触控板横滑和 Shift+滚轮滚表格,滚轮滚列表', (tester) async {
    final chat = await _pump(tester, _wide);
    final trackpad = await tester.createGesture(kind: PointerDeviceKind.trackpad);
    await trackpad.panZoomStart(chat.at);
    for (var i = 1; i <= 20; i++) {
      await trackpad.panZoomUpdate(chat.at, pan: Offset(-6.0 * i, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await trackpad.panZoomEnd();
    await pumpFrames(tester, 8);
    expect(chat.content.pixels, greaterThan(90));
    expect(_panel, findsNothing);

    final wheel = TestPointer(9, PointerDeviceKind.mouse)..hover(chat.at);
    final panned = chat.content.pixels;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendEventToBinding(wheel.scroll(const Offset(0, 80)));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(chat.content.pixels, closeTo(panned + 80, 0.1));

    final list = chat.list.pixels;
    await tester.sendEventToBinding(wheel.scroll(const Offset(0, -80)));
    await tester.pump();
    expect(chat.list.pixels, closeTo(list - 80, 0.1));
    expect(chat.content.pixels, closeTo(panned + 80, 0.1));
    await pumpFrames(tester, 8);
  });
}

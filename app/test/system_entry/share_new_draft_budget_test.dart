// Shares land in the new-chat draft on every platform. A full attachment
// tray in the selected chat must not discard a file destined for another.
// The native side is faked: arrivals held until Dart says `ready`, then pushed as calls.

import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/attachments.dart';

import 'package:dsh_app/links/app_links.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/voice_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/shell/system_entry_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/composer_fakes.dart';
import '../chat/support/harness.dart';

/// A native plugin: holds pushes until `ready`, answers `setRecent`.
class _Native {
  _Native(this.tester, String channel, this.method) : channel = MethodChannel(channel) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(this.channel, (call) async {
      switch (call.method) {
        case 'ready':
          _ready = true;
          final held = List.of(_held);
          _held.clear();
          Future<void>.microtask(() async {
            for (final args in held) {
              await _send(args);
            }
          });
          return true;
        case 'setRecent':
          recents.add(call.arguments);
          return true;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(this.channel, null));
  }

  final WidgetTester tester;
  final MethodChannel channel;
  final String method;
  final _held = <Map<String, Object?>>[];
  final recents = <Object?>[];
  bool _ready = false;

  Future<void> push(Map<String, Object?> args) async {
    if (!_ready) {
      _held.add(args);
      return;
    }
    await _send(args);
  }

  Future<String?> dropTarget() async {
    const codec = StandardMethodCodec();
    String? key;
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(const MethodCall('dropTarget')),
      (reply) {
        if (reply != null) key = codec.decodeEnvelope(reply) as String?;
      },
    );
    return key;
  }

  Future<void> _send(Map<String, Object?> args) => tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    channel.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
    (_) {},
  );
}

/// The home shell's stack, without the rest of the shell.
class _Shell extends StatelessWidget {
  const _Shell({this.chatVisible});
  final bool Function()? chatVisible;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      const LinkHost(),
      SystemEntryHost(chatVisible: chatVisible),
      const ChatScreen(),
    ],
  );
}

late _Native _shares;
late FakeVoiceBridge _voice;

Future<ProviderContainer> _pump(
  WidgetTester tester,
  ChatHarness harness, {
  String? operatingSystem,
  bool Function()? chatVisible,
}) async {
  usePhoneView(tester);
  mockClipboard(tester);
  await tester.pumpWidget(
    testApp(
      _Shell(chatVisible: chatVisible),
      overrides: [
        ...harness.overrides,
        if (operatingSystem != null) operatingSystemProvider.overrideWithValue(operatingSystem),
        voiceBridgeProvider.overrideWithValue(_voice),
      ],
    ),
  );
  await pumpFrames(tester);
  return ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
}

/// Real file reads finish only outside the fake clock: alternate both.
Future<void> _settle(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 100 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 50));
  }
  await pumpFrames(tester, 4);
  expect(done(), isTrue);
}

List<String> _tray(WidgetTester tester) {
  final tray = find.byType(ComposerTray);
  if (tray.evaluate().isEmpty) return const [];
  return [for (final a in tester.widget<ComposerTray>(tray).items) a.name];
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  testWidgets('the drawer and a covering route hide the selected Android drop target', (tester) async {
    SharedPreferences.setMockInitialValues({});
    _shares = _Native(tester, 'dsh/share', 'share');
    _Native(tester, 'dsh/shortcuts', 'entry');
    _voice = FakeVoiceBridge();
    var visible = false;
    final harness = ChatHarness(session: 's1', states: {'s1': const ChatState(loading: false)});
    final container = await _pump(tester, harness, operatingSystem: 'android', chatVisible: () => visible);
    expect(container.read(currentSessionProvider), 's1');
    expect(await _shares.dropTarget(), isNull);
    visible = true;
    expect(await _shares.dropTarget(), 's1');
    Navigator.of(tester.element(find.byType(ChatScreen)))
        .push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('cover'))));
    await pumpFrames(tester);
    expect(await _shares.dropTarget(), isNull);
    await _unmount(tester);
  });

  for (final switched in [false, true]) {
    testWidgets('Android file drop captures the visible chat before copying (switched: $switched)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final dir = Directory.systemTemp.createTempSync('android-drop');
      try {
        _shares = _Native(tester, 'dsh/share', 'share');
        _Native(tester, 'dsh/shortcuts', 'entry');
        _voice = FakeVoiceBridge();
        final harness = ChatHarness(
          session: 's1',
          states: {'s1': const ChatState(loading: false), 's2': const ChatState(loading: false)},
        );
        final container = await _pump(tester, harness, operatingSystem: 'android');
        await tester.enterText(find.byType(TextField), 'keep this');
        await pumpFrames(tester);
        final target = await _shares.dropTarget();
        expect(target, 's1');
        if (switched) {
          container.read(currentSessionProvider.notifier).select('s2');
          await pumpFrames(tester);
        }
        final file = File('${dir.path}/drop.pdf')..writeAsBytesSync(utf8.encode('%PDF-1.7\nsmall'));
        await _shares.push({
          'dropTarget': target,
          'files': [
            {'path': file.path, 'name': 'drop.pdf', 'mime': 'application/pdf'},
          ],
        });
        await _settle(tester, () => !file.existsSync());
        expect(container.read(currentSessionProvider), switched ? isNull : 's1');
        expect(_tray(tester), ['drop.pdf']);
        final drafts = container.read(draftStoreProvider).drafts;
        expect(drafts['s1']!.text, 'keep this');
        expect(drafts['s1']!.attachments, switched ? isEmpty : hasLength(1));
        expect(drafts['s2'], isNull);
        expect(harness.controllers['s1']!.sent, isEmpty);
        if (switched) expect(await _shares.dropTarget(), isNull);
      } finally {
        await _unmount(tester);
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });
  }

  for (final platform in ['ios', 'android', 'ohos']) {
    for (final fullTarget in [false, true]) {
      testWidgets('$platform share budget follows target contract; fullTarget=$fullTarget', (tester) async {
        SharedPreferences.setMockInitialValues({});
        debugDefaultTargetPlatformOverride = platform == 'ios' ? TargetPlatform.iOS : TargetPlatform.android;
        final dir = Directory.systemTemp.createTempSync('ios-share-budget');
        try {
          _shares = _Native(tester, 'dsh/share', 'share');
          _Native(tester, 'dsh/shortcuts', 'entry');
          _voice = FakeVoiceBridge();
          final container = await _pump(
            tester,
            ChatHarness(session: fullTarget ? 's1' : null, states: {'s1': const ChatState(loading: false)}),
            operatingSystem: platform,
          );
          final held = Uint8List(maxFileBytes);
          container.read(draftStoreProvider.notifier).save(fullTarget ? 'new' : 's1', 'saved draft', [
            DraftAttachment(name: 'first.bin', bytes: held),
            DraftAttachment(name: 'second.bin', bytes: held),
          ]);
          container.read(currentSessionProvider.notifier).select('s1');
          await pumpFrames(tester);
          if (fullTarget) {
            container.read(currentSessionProvider.notifier).select(null);
            await pumpFrames(tester);
          }
          expect(_tray(tester), ['first.bin', 'second.bin']);
          if (!fullTarget) expect(container.read(draftStoreProvider).drafts['new'], isNull);
          final file = File('${dir.path}/small.pdf')..writeAsBytesSync(utf8.encode('%PDF-1.7\nsmall'));
          await _shares.push({
            'files': [
              {'path': file.path, 'name': 'small.pdf', 'mime': 'application/pdf'},
            ],
          });
          await _settle(tester, () => !file.existsSync());
          expect(container.read(currentSessionProvider), isNull);
          expect(_tray(tester), fullTarget ? ['first.bin', 'second.bin'] : ['small.pdf']);
          expect(container.read(draftStoreProvider).drafts[fullTarget ? 'new' : 's1']!.attachments.length, 2);
        } finally {
          await _unmount(tester);
          if (dir.existsSync()) dir.deleteSync(recursive: true);
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }
  }
}

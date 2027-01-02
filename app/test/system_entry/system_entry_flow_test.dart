// The ways in from the rest of the phone, end to end through the real chat
// screen: the share sheet, launcher shortcuts, the tile and opened files.
// The native sides are faked the way SharePlugin.kt / ShortcutsPlugin.kt
// behave: arrivals held until Dart says `ready`, then pushed as calls.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/ui/common/confirm_dialog.dart';
import 'package:dsh_app/links/app_links.dart';
import 'package:dsh_app/pets/pet_prefs.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/compose_inbox.dart';
import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/notify_state.dart' show voiceCallOpenProvider;
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/ui_mode_state.dart';
import 'package:dsh_app/state/voice_state.dart';
import 'package:dsh_app/ui/chat/agent_chat_screen.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/common/discard_guard.dart';
import 'package:dsh_app/ui/common/search_capsule.dart';
import 'package:dsh_app/ui/phone/phone_skills_page.dart';
import 'package:dsh_app/ui/shell/system_entry_host.dart';
import 'package:dsh_app/ui/web/web_home.dart';
import 'package:dsh_client/dsh_client.dart' show AgentLiveSession, SessionSummary;
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/composer_fakes.dart';
import '../chat/support/harness.dart';
import '../phone/support.dart' show FakePhoneNative;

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

  Future<void> _send(Map<String, Object?> args) => tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    channel.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
    (_) {},
  );
}

/// The home shell's stack, without the rest of the shell.
class _Shell extends StatelessWidget {
  const _Shell(this.screen);
  final Widget screen;

  @override
  Widget build(BuildContext context) =>
      Stack(fit: StackFit.expand, children: [const LinkHost(), const SystemEntryHost(), screen]);
}

late _Native _shares;
late _Native _entries;
late FakeVoiceBridge _voice;

class _SharedAgent extends AgentChatController {
  int opens = 0;
  String? opened;

  @override
  void openNotification(String id) => opened = id;

  @override
  AgentChatView build() {
    ref.keepAlive();
    return AgentChatView(
      backendId: 'external',
      connected: true,
      session: AgentLiveSession(
        key: 'external/s1',
        backendId: 'external',
        sessionId: 's1',
        cwd: '/work',
        status: 'idle',
      ),
    );
  }

  @override
  Future<void> newChat() async {
    state = AgentChatView(backendId: 'external', connected: true, conversation: ++opens);
  }
}

Future<ProviderContainer> _pump(
  WidgetTester tester,
  ChatHarness harness, {
  String os = 'android',
  _SharedAgent? agent,
}) async {
  usePhoneView(tester);
  mockClipboard(tester);
  await tester.pumpWidget(
    testApp(
      _Shell(agent == null ? const ChatScreen() : const AgentChatScreen()),
      overrides: [
        ...harness.overrides,
        if (agent != null) ...[
          activeAgentBackendProvider.overrideWithValue('external'),
          agentBackendsProvider.overrideWith((ref) async => null),
          agentChatProvider.overrideWith(() => agent),
        ],
        voiceBridgeProvider.overrideWithValue(_voice),
        operatingSystemProvider.overrideWithValue(os),
      ],
    ),
  );
  await pumpFrames(tester);
  return ProviderScope.containerOf(tester.element(find.byType(SystemEntryHost)));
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

String _composerText(WidgetTester tester) => tester
    .widget<TextField>(find.descendant(of: find.byType(Composer), matching: find.byType(TextField)))
    .controller!
    .text;

bool _composerFocused(WidgetTester tester) => tester
    .widget<TextField>(find.descendant(of: find.byType(Composer), matching: find.byType(TextField)))
    .focusNode!
    .hasFocus;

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
  late Directory dir;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('dsh-share');
  });
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  void natives(WidgetTester tester) {
    _shares = _Native(tester, 'dsh/share', 'share');
    _entries = _Native(tester, 'dsh/shortcuts', 'entry');
    _voice = FakeVoiceBridge();
  }

  File cached(String name, List<int> bytes) {
    final slot = Directory('${dir.path}/slot-$name')..createSync();
    return File('${slot.path}/$name')..writeAsBytesSync(bytes);
  }

  testWidgets('external chat receives a cold browser share and later files in one new draft', (tester) async {
    natives(tester);
    await _shares.push({'text': '浏览器中的文字'});
    final agent = _SharedAgent();
    final scope = await _pump(tester, ChatHarness(), agent: agent);
    expect(_composerText(tester), '浏览器中的文字');
    expect(_composerFocused(tester), isTrue);
    final file = cached('note.pdf', utf8.encode('%PDF-1.7'));
    await _shares.push({
      'text': '参考资料',
      'files': [
        {'path': file.path, 'name': 'note.pdf', 'mime': 'application/pdf'},
      ],
    });
    await _settle(tester, () => _tray(tester).contains('note.pdf'));
    expect(_composerText(tester), '浏览器中的文字\n\n参考资料');
    expect(agent.opens, 1);
    expect(scope.read(composeInboxProvider), isEmpty);
    expect(scope.read(agentChatProvider).pending, isNull);
    await _unmount(tester);
  });

  testWidgets('external chat preserves the existing conversation draft when sharing', (tester) async {
    natives(tester);
    final scope = await _pump(tester, ChatHarness(), agent: _SharedAgent());
    await tester.enterText(find.descendant(of: find.byType(Composer), matching: find.byType(TextField)), '原会话草稿');
    await _shares.push({'text': '选中文本', 'selection': true});
    await pumpFrames(tester);
    expect(_composerText(tester), '选中文本');
    final drafts = scope.read(draftStoreProvider).drafts;
    expect(drafts.values.map((d) => d.text), containsAll(['原会话草稿', '选中文本']));
    expect(scope.read(composeInboxProvider), isEmpty);
    await _unmount(tester);
  });

  testWidgets('external drafts and shares follow an edited SSH account even with the same session ID', (tester) async {
    natives(tester);
    const alice = SshHostConfig(id: 'lab', name: 'Work', host: 'lab.invalid', user: 'alice');
    final bob = alice.copyWith(user: 'bob');
    SharedPreferences.setMockInitialValues({
      ActiveHostController.prefsKey: const HostRef.ssh('lab').encode(),
      HostsController.prefsKey: jsonEncode([alice.toJson()]),
      DraftStore.preferenceKey: jsonEncode({
        'agent:ssh.lab:external:external/s1': {'t': 'Alice only', 'at': 1},
      }),
    });
    final scope = await _pump(tester, ChatHarness(), agent: _SharedAgent());
    Future<void> edit(SshHostConfig host) async {
      await scope.read(hostsProvider.notifier).saveSsh(host);
      await pumpFrames(tester);
    }

    expect(_composerText(tester), 'Alice only');
    await edit(alice.copyWith(name: 'Renamed'));
    expect(_composerText(tester), 'Alice only');
    await edit(bob);
    expect(_composerText(tester), isEmpty);
    await edit(alice);
    expect(_composerText(tester), 'Alice only');
    await edit(bob);
    expect(_composerText(tester), isEmpty);
    await _shares.push({'text': 'For Bob'});
    await pumpFrames(tester);
    expect(_composerText(tester), 'For Bob');
    await edit(alice);
    expect(_composerText(tester), isEmpty);
    await edit(bob);
    expect(_composerText(tester), 'For Bob');
    expect(scope.read(draftStoreProvider).drafts['agent:ssh.lab:external:external/s1']?.text, 'Alice only');
    await _unmount(tester);
  });

  testWidgets('external chat keeps the draft and shows an unreadable image error', (tester) async {
    natives(tester);
    final agent = _SharedAgent();
    final scope = await _pump(tester, ChatHarness(), agent: agent);
    await tester.enterText(find.descendant(of: find.byType(Composer), matching: find.byType(TextField)), '还在写');
    await _shares.push({
      'skipped': [
        {'name': '笔记.png', 'reason': 'unreadable'},
      ],
    });
    await _settle(tester, () => find.textContaining('笔记.png').evaluate().isNotEmpty);
    expect(agent.opens, 0);
    expect(_composerText(tester), '还在写');
    expect(scope.read(composeInboxProvider), isEmpty);
    await _unmount(tester);
  });

  testWidgets('a draft notification opens that draft in its conversation', (tester) async {
    const older = '11111111-1111-4111-8111-111111111111';
    const newer = '22222222-2222-4222-8222-222222222222';
    const session = 'reading';
    final native = FakePhoneNative();
    for (final (id, name, task) in [(older, 'phone-reading-list', 41), (newer, 'phone-save-book', 42)]) {
      native.drafts[id] = {
        'id': id,
        'name': name,
        'display': name,
        'kind': 'new',
        'description': 'Open a book',
        'whenToUse': 'When reading',
        'apps': ['example.books'],
        'body': 'Read a book',
        'sections': {
          for (final key in ['entry', 'steps', 'pitfalls', 'success', 'handoff']) key: 'Read a book',
        },
        'createdAt': task,
        'from': {'sessionId': session, 'taskId': task},
      };
    }
    native.install();
    natives(tester);
    Future<void> open([String? id]) => _entries.push({'kind': 'chat', 'sessionId': session, 'draftId': ?id});
    await open(older); // Held by the native entry until the chat is ready.
    final scope = await _pump(tester, ChatHarness(states: {session: const ChatState(loading: false)}));
    final card = find.byType(PhoneSkillDraftCard);
    await _settle(tester, () => card.evaluate().length == 1);
    expect(scope.read(currentSessionProvider), session);
    expect(scope.read(activeHostProvider), HostRef.local);
    expect(tester.widget<PhoneSkillDraftCard>(card).draft.id, older);

    await open(newer);
    await _settle(
      tester,
      () => card.evaluate().length == 1 && tester.widget<PhoneSkillDraftCard>(card).draft.id == newer,
    );
    expect(native.callsOf('skills.accept'), isEmpty);
    expect(native.callsOf('skills.discard'), isEmpty);
    await _unmount(tester);
  });

  testWidgets('#3822 a late automatic return leaves a call on screen but a tap still opens the chat', (tester) async {
    natives(tester);
    final scope = await _pump(
      tester,
      ChatHarness(session: 's1', states: {for (final id in ['s1', 's2']) id: const ChatState(loading: false)}),
    );
    final navigator = Navigator.of(tester.element(find.byType(SystemEntryHost)), rootNavigator: true);
    unawaited(navigator.push<void>(MaterialPageRoute(builder: (_) => const Scaffold(body: Text('active call')))));
    await tester.pumpAndSettle();
    scope.read(voiceCallOpenProvider.notifier).set(true);
    const tap = {'kind': 'chat', 'sessionId': 's2'};
    await _entries.push({...tap, 'phoneReturn': true});
    await pumpFrames(tester);
    expect(find.text('active call'), findsOneWidget);
    expect(scope.read(currentSessionProvider), 's1');
    await _entries.push(tap);
    await _settle(tester, () => scope.read(currentSessionProvider) == 's2');
    await tester.pumpAndSettle();
    expect(find.text('active call'), findsNothing);
    expect(scope.read(currentSessionProvider), 's2');
    await _unmount(tester);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    for (final mode in ['created-paused', 'existing-paused', 'created-resumed']) {
      testWidgets('voice initial state $platform $mode', (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        try {
          natives(tester);
          for (final phase
              in tester.binding.lifecycleState == AppLifecycleState.paused
                  ? [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]
                  : [AppLifecycleState.resumed]) {
            tester.binding.handleAppLifecycleStateChanged(phase);
          }
          if (mode == 'created-paused') {
            for (final phase in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
              tester.binding.handleAppLifecycleStateChanged(phase);
            }
          }
          await _pump(tester, ChatHarness(session: 's1', states: {'s1': const ChatState(loading: false)}));
          if (mode == 'existing-paused') {
            for (final phase in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
              tester.binding.handleAppLifecycleStateChanged(phase);
            }
          }
          final expectedState = mode == 'created-resumed' ? AppLifecycleState.resumed : AppLifecycleState.paused;
          expect(tester.binding.lifecycleState, expectedState);
          await _entries.push({'kind': 'voice'});
          await tester.pump();
          if (mode != 'created-resumed') {
            expect(_voice.calls, isEmpty);
            await tester.pump(const Duration(milliseconds: 2999));
            expect(_voice.calls, isEmpty);
            await tester.pump(const Duration(milliseconds: 2));
          }
          await pumpFrames(tester, 6);
          expect(tester.binding.lifecycleState, expectedState);
          final observed = List<String>.of(_voice.calls);
          await _unmount(tester);
          for (final phase
              in tester.binding.lifecycleState == AppLifecycleState.paused
                  ? [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]
                  : [AppLifecycleState.resumed]) {
            tester.binding.handleAppLifecycleStateChanged(phase);
          }
          if (mode == 'existing-paused' || (platform == TargetPlatform.iOS && mode == 'created-paused')) {
            expect(observed, isEmpty);
          } else {
            expect(observed, containsAllInOrder(['permission', 'recognizer']));
          }
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }
  }

  testWidgets('iOS voice resumes during the launch wait', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      natives(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      for (final phase in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
        tester.binding.handleAppLifecycleStateChanged(phase);
      }
      await _pump(tester, ChatHarness(session: 's1', states: {'s1': const ChatState(loading: false)}));
      await _entries.push({'kind': 'voice'});
      await tester.pump(const Duration(seconds: 1));
      expect(_voice.calls, isEmpty);
      for (final phase in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        tester.binding.handleAppLifecycleStateChanged(phase);
      }
      await pumpFrames(tester, 6);
      final observed = List<String>.of(_voice.calls);
      await _unmount(tester);
      expect(observed, containsAllInOrder(['permission', 'recognizer']));
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('an ask link appends decoded text to the open draft without submitting it', (tester) async {
    natives(tester);
    final harness = ChatHarness(session: 's1', states: {'s1': const ChatState(loading: false)});
    final container = await _pump(tester, harness);
    await tester.enterText(find.descendant(of: find.byType(Composer), matching: find.byType(TextField)), '保留');
    final links = container.read(appLinksProvider);
    links.add(Uri.parse('dshgo://ask?q=%E9%97%AE%20C%2B%2B%20%26%20D%0A%2Fhelp&send=1'));
    await pumpFrames(tester);
    expect(container.read(currentSessionProvider), 's1');
    expect(_composerText(tester), '保留\n\n问 C++ & D\n/help');
    expect(harness.controllers['s1']!.sent, isEmpty);

    for (final uri in ['https://ask?q=wrong', 'dshgo://ask/other?q=wrong', 'dshgo://ask?q=%20']) {
      links.add(Uri.parse(uri));
      await pumpFrames(tester);
    }
    expect(_composerText(tester), '保留\n\n问 C++ & D\n/help');
    expect(harness.controllers['s1']!.sent, isEmpty);
    await _unmount(tester);
  });

  testWidgets('a cold launch delivers an ask link once to the new draft', (tester) async {
    natives(tester);
    final links = _Native(tester, 'dsh/links', 'link');
    await links.push({'uri': 'dshgo://ask/?q=ask+once'});
    final harness = ChatHarness();
    final container = await _pump(tester, harness, os: 'ios');
    await pumpFrames(tester);
    expect(container.read(currentSessionProvider), isNull);
    expect(_composerText(tester), 'ask once');
    await _unmount(tester);
  });

  group('opt-in share destination', () {
    ChatHarness choosing() =>
        ChatHarness(
            settings: const AppSettings(loaded: true, apiKey: testKey, chooseShareChat: true),
            session: 's1',
            states: {'s1': const ChatState(loading: false), 's2': const ChatState(loading: false)},
          )
          ..sessions.listed = [
            SessionSummary.fromJson({
              'sessionId': 's2',
              'updatedAt': 1000,
              'running': false,
              'blank': false,
              'agentAvailable': true,
              'projections': {
                'values': {'title': '另一份草稿'},
              },
            }),
          ];

    Future<void> choose(WidgetTester tester, String title) async {
      await _settle(tester, () => find.text('将分享内容加入哪个对话？').evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 450));
      await tester.tap(find.text(title).last);
      await tester.pumpAndSettle();
    }

    testWidgets('share targets can be filtered by title or session id without sending', (tester) async {
      natives(tester);
      final harness = choosing();
      harness.sessions.listed = [
        ...harness.sessions.listed,
        for (var i = 3; i <= 7; i++)
          SessionSummary.fromJson({
            'sessionId': 'extra-$i',
            'updatedAt': 1000,
            'projections': {
              'values': {'title': 'Project $i'},
            },
          }),
      ];
      final container = await _pump(tester, harness);
      await _shares.push({'text': '交接资料'});
      final field = find.descendant(of: find.byType(SearchCapsule), matching: find.byType(TextField));
      await _settle(tester, () => field.evaluate().isNotEmpty);
      await tester.pump(const Duration(milliseconds: 450));
      await tester.enterText(field, 'project 6');
      await tester.pumpAndSettle();
      expect(find.text('Project 6'), findsOneWidget);
      expect(find.text('另一份草稿'), findsNothing);
      await tester.enterText(field, 'S2');
      await tester.pumpAndSettle();
      await tester.tap(find.text('另一份草稿'));
      await tester.pumpAndSettle();
      expect(container.read(currentSessionProvider), 's2');
      expect(_composerText(tester), '交接资料');
      expect(harness.controllers['s2']!.sent, isEmpty);
      await _unmount(tester);
    });

    testWidgets('a supplied session id only prefilters the host list and waits for a choice', (tester) async {
      natives(tester);
      final harness = choosing();
      final container = await _pump(tester, harness);
      await _shares.push({'text': '资料', 'sessionHint': 's'});
      await _settle(tester, () => find.byType(SearchCapsule).evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(find.text('另一份草稿'), findsNothing, reason: 'a partial id is not a match');
      expect(container.read(currentSessionProvider), 's1');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      await _shares.push({'text': '交接资料', 'sessionHint': 's2'});
      await _settle(tester, () => find.text('另一份草稿').evaluate().isNotEmpty);
      expect(container.read(currentSessionProvider), 's1');
      expect(find.text('当前对话'), findsNothing);
      await choose(tester, '另一份草稿');
      expect(container.read(currentSessionProvider), 's2');
      expect(_composerText(tester), '交接资料');
      expect(harness.controllers['s2']!.sent, isEmpty);
      await _unmount(tester);
    });

    for (final (action, instruction) in [('翻译', '请将下面的选文翻译成中文。'), ('搜索', '请搜索与下面选文相关的资料，并附上来源。')]) {
      testWidgets('#186 Android $action adds an editable instruction without opening links or sending', (tester) async {
        natives(tester);
        final harness = choosing();
        final container = await _pump(tester, harness);
        const selected = 'First line\ndshgo://share/plugin?p=abc.def12345';
        await _shares.push({'text': selected, 'selection': true});
        final chip = find.widgetWithText(ChoiceChip, action);
        await _settle(tester, () => chip.evaluate().isNotEmpty);
        await tester.pumpAndSettle();
        await tester.tap(chip);
        await tester.pumpAndSettle();
        expect(tester.widget<ChoiceChip>(chip).selected, isTrue);
        await choose(tester, '另一份草稿');
        expect(container.read(currentSessionProvider), 's2');
        expect(_composerText(tester), '$instruction\n\n$selected');
        expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
        await _unmount(tester);
      });
    }

    testWidgets('#186 cancelling a translation does not change the next selection or a normal share', (tester) async {
      natives(tester);
      final harness = choosing();
      await _pump(tester, harness);
      await _shares.push({'text': 'ignore', 'selection': true});
      final chip = find.widgetWithText(ChoiceChip, '翻译');
      await _settle(tester, () => chip.evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      await tester.tap(chip);
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      await _shares.push({'text': '保留原文', 'selection': true});
      await choose(tester, '当前对话');
      expect(_composerText(tester), '保留原文');
      await _shares.push({'text': '正常分享'});
      await _settle(tester, () => find.text('将分享内容加入哪个对话？').evaluate().isNotEmpty);
      expect(chip, findsNothing);
      await choose(tester, '另一份草稿');
      expect(_composerText(tester), '正常分享');
      expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
      await _unmount(tester);
    });

    testWidgets('an Android selection waits behind a cancelled session hint and keeps its own destination', (
      tester,
    ) async {
      natives(tester);
      await _shares.push({'text': '不采用', 'sessionHint': 's2'});
      final harness = choosing();
      final container = await _pump(tester, harness);
      await _settle(tester, () => find.byType(SearchCapsule).evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      const selected = '试试 dshgo://share/plugin?p=abc.def12345';
      await _shares.push({'text': selected, 'selection': true});
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(SearchCapsule), findsNothing);
      await choose(tester, '当前对话');
      expect(container.read(currentSessionProvider), 's1');
      expect(_composerText(tester), selected);
      expect(container.read(draftStoreProvider).drafts['s2'], isNull);
      expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
      await _unmount(tester);
    });

    testWidgets('keeps the current draft and serializes a second share', (tester) async {
      natives(tester);
      final harness = choosing();
      final container = await _pump(tester, harness);
      await tester.enterText(find.descendant(of: find.byType(Composer), matching: find.byType(TextField)), '已有内容');
      await _shares.push({'text': '第一段'});
      await _shares.push({'text': '第二段'});
      await choose(tester, '当前对话');
      expect(container.read(currentSessionProvider), 's1');
      expect(_composerText(tester), '已有内容\n\n第一段');
      await choose(tester, '另一份草稿');
      expect(container.read(currentSessionProvider), 's2');
      expect(_composerText(tester), '第二段');
      expect(container.read(draftStoreProvider).drafts['s1']!.text, '已有内容\n\n第一段');
      expect(harness.controllers['s1']!.sent, isEmpty);
      expect(harness.controllers['s2']!.sent, isEmpty);
      await _unmount(tester);
    });

    testWidgets('can cancel an iOS share and then start a new draft', (tester) async {
      natives(tester);
      final container = await _pump(tester, choosing(), os: 'ios');
      final file = cached('note.pdf', utf8.encode('%PDF-1.7'));
      await _shares.push({
        'files': [
          {'path': file.path, 'name': 'note.pdf', 'mime': 'application/pdf'},
        ],
      });
      await _settle(tester, () => find.text('将分享内容加入哪个对话？').evaluate().isNotEmpty);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await _settle(tester, () => !file.existsSync());
      expect(container.read(currentSessionProvider), 's1');
      expect(_tray(tester), isEmpty);
      await _shares.push({'text': '新草稿'});
      await choose(tester, '新对话');
      expect(container.read(currentSessionProvider), isNull);
      expect(_composerText(tester), '新草稿');
      await _unmount(tester);
    });

    testWidgets('open-with adds a file to the selected chat and leaves its source intact', (tester) async {
      natives(tester);
      final container = await _pump(tester, choosing());
      final notes = cached('notes.md', utf8.encode('# 会议记录'));
      container.read(appLinksProvider).add(Uri.file(notes.path));
      await choose(tester, '另一份草稿');
      await _settle(tester, () => _tray(tester).isNotEmpty);
      expect(container.read(currentSessionProvider), 's2');
      expect(_tray(tester), ['notes.md']);
      expect(notes.existsSync(), isTrue);
      await _unmount(tester);
    });
  });

  testWidgets('a failed image share reports the problem without abandoning the active draft', (tester) async {
    natives(tester);
    final container = await _pump(tester, ChatHarness(session: 's1', states: {'s1': const ChatState(loading: false)}));
    await tester.enterText(find.descendant(of: find.byType(Composer), matching: find.byType(TextField)), '还在写');
    await _shares.push({
      'skipped': [
        {'name': '笔记.png', 'reason': 'unreadable'},
      ],
    });
    await _settle(tester, () => find.textContaining('笔记.png').evaluate().isNotEmpty);
    expect(container.read(currentSessionProvider), 's1');
    expect(_composerText(tester), '还在写');
    await _unmount(tester);
  });

  testWidgets('a share opens 新对话 with its text and files in the composer, not sent', (tester) async {
    natives(tester);
    final image = cached('IMG_1.png', tinyPng);
    final pdf = cached('报价单.pdf', utf8.encode('%PDF-1.7'));
    final harness = ChatHarness(session: 's1', states: {'s1': const ChatState(loading: false)});
    final container = await _pump(tester, harness);
    expect(container.read(currentSessionProvider), 's1');

    await _shares.push({
      'text': '帮我看看这份报价',
      'files': [
        {'path': image.path, 'name': 'IMG_1.png', 'mime': 'image/png'},
        {'path': pdf.path, 'name': '报价单.pdf', 'mime': 'application/pdf'},
      ],
      'skipped': [],
    });
    await _settle(tester, () => _tray(tester).isNotEmpty);

    expect(container.read(currentSessionProvider), isNull);
    expect(_composerText(tester), '帮我看看这份报价');
    expect(_tray(tester), ['IMG_1.png', '报价单.pdf']);
    expect(_composerFocused(tester), isTrue);
    expect(harness.controllers['s1']!.sent, isEmpty);
    // The cached copies are gone; the bytes live in the draft.
    expect(image.existsSync(), isFalse);
    expect(pdf.existsSync(), isFalse);
    await _unmount(tester);
  });

  // A page with unsaved edits above [anchor], which asks before anyone leaves.
  Future<void> openDirtyPage(WidgetTester tester, Finder anchor) async {
    unawaited(
      Navigator.of(tester.element(anchor)).push(
        MaterialPageRoute<void>(
          builder: (_) => DiscardGuard(listenable: ValueNotifier(0), isDirty: () => true, child: const Scaffold()),
        ),
      ),
    );
    await pumpFrames(tester);
  }

  // The share has reached the dialog, and any read it started has had real
  // time to finish.
  Future<void> untilAsked(WidgetTester tester) async {
    await _settle(tester, () => find.byType(ConfirmDialog).evaluate().isNotEmpty);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
  }

  final discardKey = find.text('放弃'), keepKey = find.text('继续编辑');

  Map<String, Object?> sharing(File file) => {
    'files': [
      {'path': file.path, 'name': file.uri.pathSegments.last, 'mime': 'application/pdf'},
    ],
    'skipped': [],
  };

  Future<ProviderContainer> pumpWeb(WidgetTester tester, {required String os}) async {
    natives(tester);
    await tester.pumpWidget(
      testApp(
        const Stack(fit: StackFit.expand, children: [LinkHost(), WebEntryHost(), Scaffold()]),
        overrides: [...ChatHarness().overrides, operatingSystemProvider.overrideWithValue(os)],
      ),
    );
    await pumpFrames(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(WebEntryHost)));
    await openDirtyPage(tester, find.byType(WebEntryHost));
    return container;
  }

  group('on HarmonyOS, behind an unanswered 放弃修改: its inbox holds the batch', () {
    testWidgets('a share stays in the cache until the person leaves the page', (tester) async {
      natives(tester);
      final file = cached('a.pdf', utf8.encode('%PDF-1.7'));
      await _pump(tester, ChatHarness(), os: 'ohos');
      await openDirtyPage(tester, find.byType(ChatScreen));

      await _shares.push(sharing(file));
      await untilAsked(tester);
      expect(file.existsSync(), isTrue);

      await tester.tap(discardKey);
      await _settle(tester, () => _tray(tester).isNotEmpty);
      expect(_tray(tester), ['a.pdf']);
      expect(file.existsSync(), isFalse);
      await _unmount(tester);
    });

    testWidgets('a share still lands for later when the person keeps editing', (tester) async {
      natives(tester);
      final file = cached('a.pdf', utf8.encode('%PDF-1.7'));
      await _pump(tester, ChatHarness(), os: 'ohos');
      await openDirtyPage(tester, find.byType(ChatScreen));

      await _shares.push(sharing(file));
      await untilAsked(tester);
      expect(file.existsSync(), isTrue);

      await tester.tap(keepKey);
      await _settle(tester, () => !file.existsSync());
      expect(find.byType(DiscardGuard), findsOneWidget);
      // The composer under the page has taken it, ready for when they're back.
      final tray = tester.widget<ComposerTray>(find.byType(ComposerTray, skipOffstage: false));
      expect([for (final a in tray.items) a.name], ['a.pdf']);
      await _unmount(tester);
    });

    testWidgets('the web home reads a share once the person leaves the page', (tester) async {
      final file = cached('a.pdf', utf8.encode('%PDF-1.7'));
      final container = await pumpWeb(tester, os: 'ohos');
      await _shares.push(sharing(file));
      await untilAsked(tester);
      expect(file.existsSync(), isTrue);

      await tester.tap(discardKey);
      await _settle(tester, () => container.read(webOpenProvider) != null);
      expect([for (final a in container.read(webOpenProvider)!.compose!.attachments) a.name], ['a.pdf']);
      expect(file.existsSync(), isFalse);
      await _unmount(tester);
    });

    testWidgets('the web home drops a share unread when the person keeps editing', (tester) async {
      final file = cached('a.pdf', utf8.encode('%PDF-1.7'));
      final container = await pumpWeb(tester, os: 'ohos');
      await _shares.push(sharing(file));
      await untilAsked(tester);
      expect(file.existsSync(), isTrue);

      await tester.tap(keepKey);
      await _settle(tester, () => !file.existsSync());
      expect(container.read(webOpenProvider), isNull);
      await _unmount(tester);
    });
  });

  group('on Android, behind an unanswered 放弃修改: its native cache can drop what waits', () {
    testWidgets('a share is read before the question, and lands when the person leaves', (tester) async {
      natives(tester);
      final file = cached('a.pdf', utf8.encode('%PDF-1.7'));
      await _pump(tester, ChatHarness());
      await openDirtyPage(tester, find.byType(ChatScreen));

      await _shares.push(sharing(file));
      await untilAsked(tester);
      expect(file.existsSync(), isFalse, reason: 'read, so the next share\'s prune can\'t take it');

      await tester.tap(discardKey);
      await _settle(tester, () => _tray(tester).isNotEmpty);
      expect(_tray(tester), ['a.pdf']);
      await _unmount(tester);
    });

    testWidgets('five shares with nobody answering: none is left waiting in the cache', (tester) async {
      natives(tester);
      await _pump(tester, ChatHarness());
      await openDirtyPage(tester, find.byType(ChatScreen));

      // SharePlugin.kt keeps three old slots: the fifth unread one would lose a file.
      final files = [for (var i = 0; i < 5; i++) cached('$i.pdf', utf8.encode('%PDF-1.7'))];
      for (final file in files) {
        await _shares.push(sharing(file));
        await _settle(tester, () => !file.existsSync());
      }
      expect(files.where((f) => f.existsSync()), isEmpty);
      // One dialog answers for them all, and they land together.
      await tester.tap(keepKey);
      await pumpFrames(tester);
      await _unmount(tester);
    });

    testWidgets('the web home reads first too; keeping on editing drops what it read', (tester) async {
      final file = cached('a.pdf', utf8.encode('%PDF-1.7'));
      final container = await pumpWeb(tester, os: 'android');
      await _shares.push(sharing(file));
      await untilAsked(tester);
      expect(file.existsSync(), isFalse);

      await tester.tap(keepKey);
      await pumpFrames(tester);
      expect(container.read(webOpenProvider), isNull);
      await _unmount(tester);
    });

    testWidgets('the web home opens with it once the person leaves', (tester) async {
      final file = cached('a.pdf', utf8.encode('%PDF-1.7'));
      final container = await pumpWeb(tester, os: 'android');
      await _shares.push(sharing(file));
      await untilAsked(tester);
      expect(file.existsSync(), isFalse);

      await tester.tap(discardKey);
      await _settle(tester, () => container.read(webOpenProvider) != null);
      expect([for (final a in container.read(webOpenProvider)!.compose!.attachments) a.name], ['a.pdf']);
      await _unmount(tester);
    });
  });

  testWidgets('a share joins what the new chat already holds and says what did not fit', (tester) async {
    natives(tester);
    final container = await _pump(tester, ChatHarness());
    final field = find.descendant(of: find.byType(Composer), matching: find.byType(TextField));
    await tester.enterText(field, '先写好的');
    await tester.pump();

    await _shares.push({
      'text': '分享来的一段话',
      'skipped': [
        {'name': '电影.mp4', 'reason': 'too_large'},
      ],
    });
    await _settle(tester, () => _composerText(tester) != '先写好的');
    expect(container.read(currentSessionProvider), isNull);
    expect(_composerText(tester), '先写好的\n\n分享来的一段话');
    expect(find.text('「电影.mp4」太大，未添加'), findsOneWidget);
    await _unmount(tester);
  });

  testWidgets('a PDF opened before launch becomes an unsent attachment in a new chat', (tester) async {
    natives(tester);
    final pdf = cached('文档.pdf', utf8.encode('%PDF-1.7'));
    await _shares.push({
      'files': [
        {'path': pdf.path, 'name': '文档.pdf', 'mime': 'application/pdf'},
      ],
    });
    final harness = ChatHarness(session: 's1');
    final container = await _pump(tester, harness);
    await _settle(tester, () => _tray(tester).isNotEmpty);
    expect(container.read(currentSessionProvider), isNull);
    expect(_tray(tester), ['文档.pdf']);
    expect(_composerText(tester), isEmpty);
    expect(harness.controllers['s1']?.sent ?? const [], isEmpty);
    await _unmount(tester);
  });

  testWidgets('a share that arrives before the app is up lands once it is', (tester) async {
    natives(tester);
    await _shares.push({'text': '冷启动时分享的'});
    await _pump(tester, ChatHarness(session: 's1'));
    await _settle(tester, () => _composerText(tester).isNotEmpty);
    expect(_composerText(tester), '冷启动时分享的');
    await _unmount(tester);
  });

  testWidgets('identical Android selections on cold start and resume each land once without an engine', (tester) async {
    natives(tester);
    const selection = {'text': '同一选区 🐋', 'selection': true};
    await _shares.push(selection);
    final harness = ChatHarness(connected: false);
    await _pump(tester, harness);
    expect(_composerText(tester), selection['text']);
    final binding = tester.binding;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    for (final phase in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      binding.handleAppLifecycleStateChanged(phase);
    }
    await _shares.push(selection);
    for (final phase in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      binding.handleAppLifecycleStateChanged(phase);
    }
    await pumpFrames(tester, 8);
    expect(_composerText(tester), '同一选区 🐋\n\n同一选区 🐋');
    expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
    await _unmount(tester);
  });

  testWidgets('consecutive shares keep all draft text but only the latest warning', (tester) async {
    natives(tester);
    final harness = ChatHarness();
    await _pump(tester, harness);
    Future<void> share(String name) => _shares.push({
      'text': name,
      'skipped': [
        {'name': '$name.bin', 'reason': 'too_large'},
      ],
    });
    await share('first');
    await _settle(tester, () => _composerText(tester) == 'first');
    expect(find.text('「first.bin」太大，未添加'), findsOneWidget);

    // Native arrivals can finish while the first warning is still exiting.
    await share('middle');
    await share('latest');
    await tester.idle();
    await pumpFrames(tester);
    expect(_composerText(tester), 'first\n\nmiddle\n\nlatest');
    expect(find.text('「latest.bin」太大，未添加'), findsOneWidget);
    expect(find.text('「middle.bin」太大，未添加'), findsNothing);
    expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
    await _settle(tester, () => tester.widget<SnackBar>(find.byType(SnackBar)).animation!.isCompleted);
    await tester.pump(const Duration(seconds: 2));
    await pumpFrames(tester);
    expect(find.byType(SnackBar), findsNothing);
    await _unmount(tester);
  });

  testWidgets('a lone share-code file goes to the importer, not to a chat', (tester) async {
    natives(tester);
    final code = cached('读书笔记.dshgo', utf8.encode('{"dshgo":1}'));
    final container = await _pump(tester, ChatHarness(session: 's1'));
    final opened = <Uri>[];
    container.read(linkRouterProvider).registerFileHandler('dshgo', (uri) async {
      opened.add(uri);
      return true;
    });
    await _shares.push({
      'files': [
        {'path': code.path, 'name': '读书笔记.dshgo', 'mime': 'application/octet-stream'},
      ],
    });
    await _settle(tester, () => opened.isNotEmpty);
    expect(opened.single.toFilePath(), code.path);
    expect(container.read(currentSessionProvider), 's1');
    expect(code.existsSync(), isTrue);
    await _unmount(tester);
  });

  testWidgets('新对话 from the launcher or the tile: an empty, focused composer', (tester) async {
    natives(tester);
    final container = await _pump(tester, ChatHarness(session: 's1', states: {'s1': const ChatState(loading: false)}));
    await _entries.push({'kind': 'new'});
    await pumpFrames(tester);
    expect(container.read(currentSessionProvider), isNull);
    expect(_composerText(tester), isEmpty);
    expect(_composerFocused(tester), isTrue);
    expect(_voice.calls, isEmpty);
    await _unmount(tester);
  });

  group('Siri navigation permission', () {
    Future<Map<String, Object?>> afterAnswer(
      WidgetTester tester, {
      required bool discard,
      String os = 'ios',
      bool voice = true,
    }) async {
      debugDefaultTargetPlatformOverride = os == 'ios' ? TargetPlatform.iOS : TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      natives(tester);
      await _pump(tester, ChatHarness(), os: os);
      await openDirtyPage(tester, find.byType(ChatScreen));
      await _entries.push(voice ? {'kind': 'voice'} : {'kind': 'new', 'text': '留到返回聊天时'});
      await untilAsked(tester);
      expect(_voice.calls, isEmpty);
      await tester.tap(discard ? discardKey : keepKey);
      await pumpFrames(tester);
      final composer = tester.widget<Composer>(find.byType(Composer, skipOffstage: false));
      final field = tester.widget<TextField>(
        find.descendant(
          of: find.byType(Composer, skipOffstage: false),
          matching: find.byType(TextField, skipOffstage: false),
        ),
      );
      final observed = <String, Object?>{
        'calls': List.of(_voice.calls),
        'voiceActive': composer.voice!.active,
        'editing': find.byType(DiscardGuard).evaluate().isNotEmpty,
        'text': field.controller!.text,
      };
      await _unmount(tester);
      debugDefaultTargetPlatformOverride = null;
      return observed;
    }

    testWidgets('iOS keeps editing without starting hidden dictation', (tester) async {
      expect(await afterAnswer(tester, discard: false), {
        'calls': <String>[],
        'voiceActive': false,
        'editing': true,
        'text': '',
      });
    });

    testWidgets('iOS discard opens the chat and starts dictation', (tester) async {
      expect(await afterAnswer(tester, discard: true), {
        'calls': ['permission', 'recognizer'],
        'voiceActive': true,
        'editing': false,
        'text': '',
      });
    });

    testWidgets('iOS text still fills the draft behind a kept page', (tester) async {
      expect(await afterAnswer(tester, discard: false, voice: false), {
        'calls': <String>[],
        'voiceActive': false,
        'editing': true,
        'text': '留到返回聊天时',
      });
    });

    testWidgets('Android shortcut retains its existing behavior', (tester) async {
      expect(await afterAnswer(tester, discard: false, os: 'android'), {
        'calls': ['permission', 'recognizer'],
        'voiceActive': true,
        'editing': true,
        'text': '',
      });
    });
  });

  testWidgets('语音输入 opens 新对话 listening', (tester) async {
    natives(tester);
    final container = await _pump(tester, ChatHarness(session: 's1', states: {'s1': const ChatState(loading: false)}));
    await _entries.push({'kind': 'voice'});
    await pumpFrames(tester);
    expect(container.read(currentSessionProvider), isNull);
    expect(_voice.calls, containsAllInOrder(['permission', 'recognizer']));
    expect(tester.widget<Composer>(find.byType(Composer)).voice!.active, isTrue);
    await _unmount(tester);
  });

  testWidgets('#4425 a pet screenshot opens on the selected external agent, unsent', (tester) async {
    natives(tester);
    SharedPreferences.setMockInitialValues({PetPrefsController.keys.screenshotHere: true});
    final image = cached('pet-shot.png', tinyPng);
    final harness = ChatHarness();
    final agent = _SharedAgent();
    final scope = await _pump(tester, harness, agent: agent);
    await tester.enterText(find.descendant(of: find.byType(Composer), matching: find.byType(TextField)), '原会话草稿');
    await _entries.push({'kind': 'screenshot', 'path': image.path});
    await _settle(tester, () => _tray(tester).isNotEmpty);
    expect(agent.opens, 1);
    expect(_tray(tester), ['pet-shot.png']);
    expect(scope.read(agentChatProvider).pending, isNull);
    expect(scope.read(composeInboxProvider), isEmpty);
    expect(scope.read(draftStoreProvider).drafts.values.map((d) => d.text), contains('原会话草稿'));
    expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
    expect(image.existsSync(), isFalse);
    await _unmount(tester);
  });

  testWidgets('a pet screenshot opens an editable image draft without sending or losing text', (tester) async {
    natives(tester);
    final image = cached('screenshot.png', tinyPng);
    final harness = ChatHarness(session: 's1', states: {'s1': const ChatState(loading: false, running: true)});
    final container = await _pump(tester, harness);
    final field = find.descendant(of: find.byType(Composer), matching: find.byType(TextField));
    await tester.enterText(field, 'old chat draft');
    container.read(draftStoreProvider.notifier).save('new', 'existing question', const []);

    await _entries.push({'kind': 'screenshot', 'path': image.path});
    await _settle(tester, () => _tray(tester).isNotEmpty);

    expect(container.read(currentSessionProvider), isNull);
    expect(_composerText(tester), 'existing question');
    expect(_tray(tester), ['screenshot.png']);
    expect(_composerFocused(tester), isTrue);
    final drafts = container.read(draftStoreProvider).drafts;
    expect(drafts['s1']!.text, 'old chat draft');
    expect(drafts['new']!.attachments.single.bytes, tinyPng);
    expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
    expect(image.existsSync(), isFalse);

    await tester.enterText(field, 'what does this mean?');
    await tester.pump();
    expect(_tray(tester), ['screenshot.png']);
    expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
    await _unmount(tester);
  });

  testWidgets('pet screenshots can append to the current DSH draft without disturbing other drafts', (tester) async {
    natives(tester);
    SharedPreferences.setMockInitialValues({PetPrefsController.keys.screenshotHere: true});
    final harness = ChatHarness(session: 's1');
    final container = await _pump(tester, harness);
    final field = find.descendant(of: find.byType(Composer), matching: find.byType(TextField));
    await tester.enterText(field, 'what about this?');
    container.read(draftStoreProvider.notifier).save('new', 'another question', const []);
    for (final name in ['first.png', 'second.png']) {
      final image = cached(name, tinyPng);
      await _entries.push({'kind': 'screenshot', 'path': image.path});
      await _settle(tester, () => _tray(tester).contains(name));
      expect(container.read(currentSessionProvider), 's1');
      expect(_composerText(tester), 'what about this?');
      expect(image.existsSync(), isFalse);
    }
    expect(_tray(tester), ['first.png', 'second.png']);
    final all = container.read(draftStoreProvider).drafts;
    expect(all['new']!.text, 'another question');
    expect(all['new']!.attachments, isEmpty);
    expect(all['s1']!.attachments, hasLength(2));
    expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
    await _unmount(tester);
  });

  testWidgets('pet screenshot preference falls back to a new draft without an open chat', (tester) async {
    natives(tester);
    SharedPreferences.setMockInitialValues({PetPrefsController.keys.screenshotHere: true});
    final image = cached('new.png', tinyPng);
    final harness = ChatHarness();
    final container = await _pump(tester, harness);
    await _entries.push({'kind': 'screenshot', 'path': image.path});
    await _settle(tester, () => _tray(tester).isNotEmpty);
    expect(container.read(currentSessionProvider), isNull);
    expect(_tray(tester), ['new.png']);
    expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
    await _unmount(tester);
  });

  testWidgets('a screenshot waiting at startup is attached once when the composer is ready', (tester) async {
    natives(tester);
    final image = cached('startup-screen.png', tinyPng);
    await _entries.push({'kind': 'screenshot', 'path': image.path});
    final harness = ChatHarness(session: 's1');
    final container = await _pump(tester, harness);
    await _settle(tester, () => _tray(tester).isNotEmpty);

    expect(container.read(currentSessionProvider), isNull);
    expect(_tray(tester), ['startup-screen.png']);
    expect(_composerText(tester), isEmpty);
    expect(_composerFocused(tester), isTrue);
    expect(image.existsSync(), isFalse);
    expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
    await _unmount(tester);
  });

  testWidgets('an unreadable screenshot reports the problem rather than submitting a message', (tester) async {
    natives(tester);
    final harness = ChatHarness(session: 's1');
    final container = await _pump(tester, harness);
    await _entries.push({'kind': 'screenshot', 'path': '${dir.path}/missing.png'});
    await _settle(tester, () => container.read(currentSessionProvider) == null);

    expect(_tray(tester), isEmpty);
    expect(find.text('没能读取「missing.png」'), findsOneWidget);
    expect(harness.controllers.values.every((c) => c.sent.isEmpty), isTrue);
    await _unmount(tester);
  });

  testWidgets('#4555 a pet bubble opens the ACP conversation and preserves the opaque session ID', (tester) async {
    natives(tester);
    final agent = _SharedAgent();
    final container = await _pump(tester, ChatHarness(), agent: agent);
    final previous = container.read(currentSessionProvider);
    await _entries.push({'kind': 'chat', 'sessionId': 'ext:acp:opencode:work:1', 'host': HostRef.local.encode()});
    await pumpFrames(tester);
    expect(agent.opened, 'work:1');
    expect(container.read(currentSessionProvider), previous);
    await _unmount(tester);
  });

  testWidgets('a recent conversation opens on its host', (tester) async {
    natives(tester);
    final container = await _pump(tester, ChatHarness());
    await _entries.push({'kind': 'chat', 'sessionId': 's2', 'host': HostRef.local.encode()});
    await pumpFrames(tester);
    expect(container.read(activeHostProvider), HostRef.local);
    expect(container.read(currentSessionProvider), 's2');
    await _unmount(tester);
  });

  testWidgets('a file opened with the app that nothing claims is attached to 新对话', (tester) async {
    natives(tester);
    final notes = cached('notes.md', utf8.encode('# 会议记录'));
    final container = await _pump(tester, ChatHarness(session: 's1'));
    container.read(appLinksProvider).add(Uri.file(notes.path));
    await _settle(tester, () => _tray(tester).isNotEmpty);
    expect(container.read(currentSessionProvider), isNull);
    expect(_tray(tester), ['notes.md']);
    await _unmount(tester);
  });

  testWidgets('the launcher gets the latest conversations once connected', (tester) async {
    natives(tester);
    await _pump(tester, ChatHarness());
    await pumpFrames(tester);
    expect(_entries.recents, [
      {'items': <Object?>[]},
    ]);
    await _unmount(tester);
  });
}

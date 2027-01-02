import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/chat/agent/agent_images.dart';
import 'package:dsh_app/ui/chat/agent_chat_list.dart';
import 'package:dsh_app/ui/chat/media/media_viewer.dart';
import 'package:dsh_app/ui/chat/widgets/artifact_card.dart';
import 'package:dsh_app/ui/chat/widgets/message_menu.dart';
import 'package:dsh_app/ui/chat/widgets/tool_images.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';

class _Client extends Fake implements DshClient {}

class _Agent extends AgentChatController {
  _Agent({this.asleep = false});
  final bool asleep;
  Future<List<int>?>? pending;
  bool missing = true;
  final reads = <String>[];

  AgentChatView view(String id, {String? instance, bool connected = true}) => AgentChatView(
    backendId: 'demo',
    connected: connected,
    session: AgentLiveSession(
      key: 'demo/$id',
      backendId: 'demo',
      sessionId: id,
      cwd: '/work',
      status: 'idle',
      instanceId: instance,
    ),
  );

  @override
  AgentChatView build() => asleep
      ? AgentChatView(backendId: 'demo', saved: (sessionId: 'one', cwd: '/work', title: 'Demo'))
      : view('one', instance: 'same');

  void select(String id) => state = view(id);

  void attach(String instance, {bool connected = true}) =>
      state = view('one', instance: instance, connected: connected);

  @override
  Future<void> wake() async {
    state = AgentChatView(backendId: 'demo', saved: state.saved, opening: true, waking: true);
  }

  @override
  Future<List<int>?> image(String id) async {
    reads.add('${state.session!.key}/$id');
    if (pending case final wait?) return wait;
    return missing && id == 'missing' ? null : tinyPng;
  }
}

const _images = [
  AgentImage(id: 'missing', width: 1, height: 40),
  AgentImage(id: 'second', width: 1, height: 40),
  AgentImage(id: 'third', width: 1, height: 40),
];

Future<_Agent> _pump(WidgetTester tester, {List<AgentImage> images = _images}) async {
  final controller = _Agent();
  await tester.pumpWidget(
    testApp(
      Scaffold(body: AgentImageStrip(images: images)),
      overrides: [
        agentChatProvider.overrideWith(() => controller),
        agentBackendsConnectionProvider.overrideWithValue(null),
      ],
    ),
  );
  await pumpFrames(tester);
  return controller;
}

void main() {
  for (final calls in [1, 3]) {
    testWidgets('Codex image bytes replace the workspace fallback among $calls tool calls', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final transcript = AgentTranscript()
        ..reset([
          for (int i = 0; i < calls; i++) ...[
            {
              'type': 'tool.call',
              'seq': i * 2 + 1,
              'callId': 'tool$i',
              'name': i == 0 ? 'view_image' : 'shell',
              'argsJson': r'{"path":"C:\\outside\\photo.webp"}',
            },
            {
              'type': 'tool.result',
              'seq': i * 2 + 2,
              'callId': 'tool$i',
              if (i == 0)
                'images': [
                  {'id': 'host-image', 'width': 1150, 'height': 863},
                ],
            },
          ],
        ]);
      final agent = _Agent();
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: AgentChatList(items: transcript.items, turns: const [], transcript: transcript, running: false),
          ),
          overrides: [
            ...ChatHarness().overrides,
            agentChatProvider.overrideWith(() => agent),
            agentBackendsConnectionProvider.overrideWithValue(null),
          ],
        ),
      );
      await pumpFrames(tester);
      expect(find.byType(ToolImages), findsNothing);
      expect(find.byType(AgentImageStrip), findsOneWidget);
      expect(agent.reads, ['demo/one/host-image']);
      final picture = find.descendant(of: find.byType(AgentImageStrip), matching: find.byType(Image));
      await tester.tap(picture);
      await pumpFrames(tester, 24);
      final viewer = tester.widget<MediaViewerPage>(find.byType(MediaViewerPage));
      expect(await viewer.pictures!.single.bytes!(), tinyPng);
    });
  }

  testWidgets('tap opens that picture when a previous agent image failed', (tester) async {
    await _pump(tester);
    expect(find.byType(Image), findsNWidgets(2));
    await tester.tap(find.byType(Image).first);
    await pumpFrames(tester, 24);
    final page = tester.widget<MediaViewerPage>(find.byType(MediaViewerPage));
    expect(page.pictures![page.initial].name, 'second.png');
    expect(page.pictures!.map((p) => p.name), ['second.png', 'third.png']);
    expect(await page.pictures![page.initial].bytes!(), tinyPng);
  });

  testWidgets('tap a failed thumbnail to retry it without showing a different picture', (tester) async {
    final agent = await _pump(tester);
    agent.missing = false;
    await tester.tap(find.byIcon(AppIcons.imageBroken));
    await pumpFrames(tester);
    expect(find.byType(MediaViewerPage), findsNothing);
    expect(find.byType(Image), findsNWidgets(3));
    expect(agent.reads.where((r) => r.endsWith('/missing')), hasLength(2));
  });

  testWidgets('old image bytes are released on session change even if identifiers repeat', (tester) async {
    final agent = await _pump(tester);
    final scope = ProviderScope.containerOf(tester.element(find.byType(AgentImageStrip)));
    final first = agentImageProvider(('demo/one', 'second'));
    expect(scope.read(first).value, isNotNull);
    agent.select('two');
    await pumpFrames(tester);
    expect(scope.exists(first), isFalse);
    expect(agent.reads, contains('demo/two/second'));
  });

  testWidgets('a restarted Agent with the same chat and image IDs reads from its new process', (tester) async {
    final agent = await _pump(tester, images: [_images[1]]);
    final scope = ProviderScope.containerOf(tester.element(find.byType(AgentImageStrip)));
    final provider = agentImageProvider(('demo/one', 'second'));
    final old = scope.read(provider).requireValue;
    final delayed = Completer<List<int>?>();
    agent.pending = delayed.future;
    agent.attach('starting');
    await pumpFrames(tester);
    expect(find.byType(Image), findsNothing);
    agent.pending = null;
    agent.attach('replacement');
    await pumpFrames(tester);
    final replacement = scope.read(provider).requireValue;
    expect(replacement, isNotNull);
    expect(replacement, isNot(same(old)));
    expect(agent.reads, hasLength(3));
    delayed.complete(null);
    await pumpFrames(tester);
    expect(scope.read(provider).requireValue, same(replacement));
  });

  testWidgets('a failed image reloads when its existing Agent connection recovers', (tester) async {
    final agent = await _pump(tester, images: [_images.first]);
    expect(find.byIcon(AppIcons.imageBroken), findsOneWidget);
    agent.attach('same', connected: false);
    await pumpFrames(tester);
    expect(find.text(appL10n.chatReconnecting), findsOneWidget);
    expect(agent.reads, hasLength(1));
    agent.missing = false;
    agent.attach('same');
    await pumpFrames(tester);
    expect(agent.reads, hasLength(2));
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('reopening a sleeping transcript asks before starting its Agent to fetch pictures', (tester) async {
    final agent = _Agent(asleep: true);
    await tester.pumpWidget(
      testApp(
        Scaffold(body: AgentImageStrip(images: [_images[1]])),
        overrides: [
          agentChatProvider.overrideWith(() => agent),
          agentBackendsConnectionProvider.overrideWithValue(HostConnection(client: _Client(), isLocal: false)),
        ],
      ),
    );
    await pumpFrames(tester);
    expect(agent.reads, isEmpty);
    expect(find.byType(Image), findsNothing);
    expect(find.byIcon(AppIcons.imageBroken), findsNothing);
    await tester.tap(find.text(appL10n.agentWakeForImages));
    await pumpFrames(tester);
    expect(find.text(appL10n.agentOpeningSession), findsOneWidget);
    expect(find.text(appL10n.agentWakeForImages), findsNothing);
    expect(agent.reads, isEmpty);
    agent.attach('awake');
    await pumpFrames(tester);
    expect(agent.reads, ['demo/one/second']);
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('opening a loaded picture leaves offscreen agent images lazy', (tester) async {
    final agent = await _pump(tester, images: [for (var i = 0; i < 30; i++) AgentImage(id: 'photo$i')]);
    final visible = agent.reads.toList();
    expect(visible.length, lessThan(30));
    await tester.tap(find.byType(Image).first);
    await pumpFrames(tester, 24);
    expect(find.byType(MediaViewerPage), findsOneWidget);
    expect(agent.reads, visible);
  });

  testWidgets('offscreen agent images survive a scroll but not a session switch', (tester) async {
    final agent = await _pump(tester, images: [for (var i = 0; i < 30; i++) AgentImage(id: 'photo$i')]);
    final scope = ProviderScope.containerOf(tester.element(find.byType(AgentImageStrip)));
    final first = agentImageProvider(('demo/one', 'photo0'));
    await tester.drag(find.byType(ListView), const Offset(-1260, 0));
    await pumpFrames(tester, 24);
    expect(scope.exists(first), isTrue);
    agent.select('two');
    await pumpFrames(tester);
    expect(scope.exists(first), isFalse);
  });

  testWidgets('reused session and picture IDs do not show bytes from a previous host', (tester) async {
    final agent = _Agent();
    HostConnection connection() => HostConnection(client: _Client(), isLocal: true);
    var host = connection();
    await tester.pumpWidget(
      testApp(
        Scaffold(body: AgentImageStrip(images: [_images[1]])),
        overrides: [
          agentChatProvider.overrideWith(() => agent),
          agentBackendsConnectionProvider.overrideWith((ref) => host),
        ],
      ),
    );
    await pumpFrames(tester);
    final scope = ProviderScope.containerOf(tester.element(find.byType(AgentImageStrip)));
    final image = agentImageProvider(('demo/one', 'second'));
    final original = scope.read(image).requireValue;
    final delayed = Completer<List<int>?>();
    agent.pending = delayed.future;
    host = connection();
    scope.invalidate(agentBackendsConnectionProvider);
    await pumpFrames(tester);
    expect(find.byType(Image), findsNothing);
    agent.pending = null;
    host = connection();
    scope.invalidate(agentBackendsConnectionProvider);
    await pumpFrames(tester);
    final replacement = scope.read(image).requireValue;
    expect(replacement, isNotNull);
    expect(replacement, isNot(same(original)));
    delayed.complete(null);
    await pumpFrames(tester);
    expect(scope.read(image).requireValue, same(replacement));
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('a hidden reasoning-only agent reply still opens the selected picture', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final transcript = AgentTranscript()
      ..reset([
        {
          'type': 'assistant.message',
          'attemptId': 'attempt-1',
          'seq': 1,
          'blocks': [
            {'type': 'reasoning', 'text': 'thinking'},
          ],
          'images': [
            for (final image in _images) {'id': image.id, 'width': image.width, 'height': image.height},
          ],
        },
      ]);
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: AgentChatList(items: transcript.items, turns: const [], transcript: transcript, running: false),
        ),
        overrides: [
          ...ChatHarness().overrides,
          agentChatProvider.overrideWith(_Agent.new),
          agentBackendsConnectionProvider.overrideWithValue(null),
        ],
      ),
    );
    await pumpFrames(tester);
    final scope = ProviderScope.containerOf(tester.element(find.byType(AgentChatList)), listen: false);
    await scope.read(settingsProvider.notifier).setHideInlineThinking(true);
    await pumpFrames(tester);
    final pictures = find.descendant(of: find.byType(AgentImageStrip), matching: find.byType(Image));
    expect(pictures, findsNWidgets(2));
    await tester.tap(pictures.first);
    await pumpFrames(tester, 24);
    final page = tester.widget<MediaViewerPage>(find.byType(MediaViewerPage));
    expect(page.pictures![page.initial].name, 'second.png');
  });

  testWidgets('agent, file and menu thumbnails bound both decoded dimensions and preserve aspect', (tester) async {
    final original = MemoryImage(tinyPng);
    const artifact = Artifact(path: '/work/result.png', origin: ArtifactOrigin.delivered, turn: 1);
    final controller = _Agent();
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: Column(
            children: [
              AgentImageStrip(images: [_images[1]]),
              const ArtifactThumb(sessionId: 'one', artifact: artifact),
              MenuImagePreview(image: original),
            ],
          ),
        ),
        overrides: [
          agentChatProvider.overrideWith(() => controller),
          agentBackendsConnectionProvider.overrideWithValue(null),
          artifactThumbnailProvider(('one', artifact.path)).overrideWith((ref) async => original),
        ],
      ),
    );
    await pumpFrames(tester);
    final images = tester.widgetList<Image>(find.byType(Image)).toList();
    expect(images, hasLength(3));
    final dpr = tester.view.devicePixelRatio;
    for (final image in images) {
      expect(image.image, isA<ResizeImage>());
      final thumb = image.image as ResizeImage;
      expect(thumb.policy, ResizeImagePolicy.fit);
      expect(thumb.width, isNotNull);
      expect(thumb.height, (208 * dpr).round());
      expect((thumb.imageProvider as MemoryImage).bytes, tinyPng);
    }
  });
}

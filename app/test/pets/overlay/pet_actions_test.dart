import 'dart:async';

import 'package:dsh_app/links/launcher_entries.dart';
import 'package:dsh_app/notify/chat_alerts.dart';
import 'package:dsh_app/pets/pet_overlay_actions.dart';
import 'package:dsh_app/pets/pet_prefs.dart';
import 'package:dsh_app/pets/pet_signals.dart';
import 'package:dsh_app/pets/pet_state.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../notify/support.dart' show session;

class _Mux extends DshMux {
  _Mux(super.carrier);
  MuxGeneration? current = const MuxGeneration(1, 'pet-client', '/tmp');
  @override
  MuxGeneration? get generation => current;
  @override
  Stream<DshConnectionState> get states => const Stream.empty();
}

class _Client extends DshClient {
  _Client() : super(DshConnection(Uri.parse('http://127.0.0.1:9')));
  late final testMux = _Mux(carrier);
  @override
  DshMux get mux => testMux;
  final prompts = <(String, String, String?)>[];
  bool fail = false;
  bool running = false;
  @override
  Stream<DshEvent> watch(String id, {WatchOptions options = const WatchOptions()}) async* {
    yield SessionSnapshotEvent.fromJson(id, {
      'header': {'id': id},
      'cursor': -1,
      'records': <Object?>[],
      'projections': {'asOfSeq': -1, 'values': <String, Object?>{}},
      'running': running,
    });
    await Completer<void>().future;
  }

  @override
  Future<String> prompt(
    String sessionId,
    String text, {
    List<PromptImage> images = const [],
    List<String> fileReceiptIds = const [],
    String? requestId,
    PromptMode mode = PromptMode.queue,
    String? timeZone,
  }) async {
    prompts.add((sessionId, text, requestId));
    if (fail) throw const DshRemoteException('network', 'offline');
    return requestId ?? 'r';
  }
}

class _Local extends LocalConnectionController {
  @override
  Future<HostConnection?> build() async => null;
}

class _Sessions extends SessionsController {
  int creates = 0;
  final list = [session('existing', title: 'Work')];
  Completer<String>? creation;
  @override
  Future<List<SessionSummary>> build() async => list;
  @override
  Future<String> create({
    bool autoApprove = true,
    String? agentPreset,
    void Function(String?, String)? onPresetFallback,
  }) async {
    creates++;
    return creation?.future ?? 'new-chat';
  }
}

class _Agent extends AgentChatController {
  static const backend = 'acp:opencode';
  final sent = <(String?, String)>[];
  void Function()? afterAttach;
  bool failCreate = false;
  DraftAttachment? attached;

  @override
  AgentChatView build() => AgentChatView(
    backendId: backend,
    session: const AgentLiveSession(
      key: 'acp:opencode/agent-1',
      sessionId: 'agent-1',
      backendId: backend,
      cwd: '/work',
      title: 'Current agent',
      status: 'idle',
    ),
  );

  @override
  Future<void> newChat() async => state = AgentChatView(backendId: backend, conversation: state.conversation + 1);

  @override
  Future<bool> askFromPet(
    String text,
    bool Function(AgentChatView) canSend, {
    DraftAttachment? screenshot,
  }) async {
    afterAttach?.call();
    if (!canSend(state) || failCreate) return false;
    attached = screenshot;
    sent.add((state.sessionId, text));
    return true;
  }
}

class _Host extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
  @override
  void select(HostRef host) {
    state = host;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Client client;
  late ProviderContainer container;
  late _Sessions sessions;
  late PetOverlayActions actions;
  late _Agent agent;
  String? backend;

  void select(String? value) {
    backend = value;
    container.invalidate(activeAgentBackendProvider);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    client = _Client();
    sessions = _Sessions();
    backend = null;
    agent = _Agent();
    container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(_Host.new),
        activeAgentBackendProvider.overrideWith((_) => backend),
        agentChatProvider.overrideWith(() => agent),
        localConnectionProvider.overrideWith(_Local.new),
        activeConnectionProvider.overrideWith((ref) {
          final host = ref.watch(activeHostProvider);
          return AsyncData(HostConnection(client: client, isLocal: host.isLocal, kind: host.kind, hostId: host.id));
        }),
        sessionsProvider.overrideWith(() => sessions),
        petStateProvider.overrideWith((ref) => PetState(target: PetTarget(ref.watch(activeHostProvider), 'existing'))),
      ],
    );
    await container.read(sessionsProvider.future);
    actions = container.read(petOverlayActionsProvider);
  });

  tearDown(() async {
    container.dispose();
    await client.close();
  });

  Future<Map> offer() async => await actions.handle(const MethodCall('askTarget')) as Map;
  Future<Map> followUp(String id, HostRef host) async =>
      await actions.handle(MethodCall('askTarget', {'sessionId': id, 'host': host.encode()})) as Map;
  Future<Map> send(
    Map target, {
    bool fresh = false,
    String? host,
    int? offerId,
    String sessionId = 'existing',
    Uint8List? screenshot,
  }) async =>
      await actions.handle(
        MethodCall('ask', {
          'offer': offerId ?? target['offer'],
          'host': host ?? HostRef.local.encode(),
          'sessionId': fresh ? null : sessionId,
          'fresh': fresh,
          'text': 'hello from pet',
          'screenshot': ?screenshot,
        }),
      ) as Map;

  test('#4425 external quick ask names the engine and supports current and explicit new chat', () async {
    select(_Agent.backend);
    final target = await offer();
    expect(target['current']['line'], contains(_Agent.backend));
    expect(target['current']['line'], contains('Current agent'));
    expect(target['fresh']['line'], contains(_Agent.backend));
    expect((await send(target, sessionId: 'agent-1'))['sent'], true);
    expect((await send(await offer(), fresh: true))['sent'], true);
    expect(agent.sent, [('agent-1', 'hello from pet'), (null, 'hello from pet')]);
    expect(client.prompts, isEmpty);
    expect(sessions.creates, 0);
  });

  test('#4425 a screenshot is offered to the selected agent but never implicitly sent', () async {
    const capture = MethodCall('askTarget', {'screenshot': true});
    expect(await actions.handle(capture), isNull);
    select(_Agent.backend);
    final target = await actions.handle(capture) as Map;
    expect(target['screenshot'], true);
    expect(target['preferFresh'], true);
    expect(target['fresh']['line'], contains(_Agent.backend));
    expect((await send(target, fresh: true))['problem'], isNotEmpty);
    expect(agent.sent, isEmpty);
    expect(client.prompts, isEmpty);
  });

  test('#4425 only a confirmed screenshot offer accepts an image, on its original target', () async {
    select(_Agent.backend);
    await container.read(petPrefsProvider.notifier).setScreenshotHere(true);
    const capture = MethodCall('askTarget', {'screenshot': true});
    final png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 0xd, 0xa, 0x1a, 0xa]);
    expect((await send(await offer(), fresh: true, screenshot: png))['problem'], isNotEmpty);
    final target = await actions.handle(capture) as Map;
    expect(target['preferFresh'], false);
    expect((await send(target, sessionId: 'agent-1', screenshot: Uint8List(4)))['problem'], isNotEmpty);
    expect(agent.sent, isEmpty);
    expect((await send(target, sessionId: 'agent-1', screenshot: png))['sent'], true);
    expect(agent.sent.single, ('agent-1', 'hello from pet'));
    expect(agent.attached?.mediaType, 'image/png');
    expect(agent.attached?.bytes, png);
    final stale = await actions.handle(capture) as Map;
    select(null);
    expect((await send(stale, fresh: true, screenshot: png))['problem'], isNotEmpty);
    expect(client.prompts, isEmpty);
    expect(agent.sent, hasLength(1));
  });

  test('#4425 a reply to an external bubble stays in the same backend and conversation', () async {
    select(_Agent.backend);
    const id = 'ext:acp:opencode:agent-1';
    final target = await followUp(id, HostRef.local);
    expect(target['current']['line'], contains(_Agent.backend));
    expect(target['fresh'], isNull);
    expect((await send(target, sessionId: 'agent-1'))['sent'], true);
    expect(agent.sent.single, ('agent-1', 'hello from pet'));
    select(null);
    expect((await followUp(id, HostRef.local))['problem'], isNotEmpty);
    expect(client.prompts, isEmpty);
  });

  test('#4425 retrying a failed new agent ask stays in the blank chat it opened', () async {
    select(_Agent.backend);
    final target = await offer();
    agent.failCreate = true;
    expect((await send(target, fresh: true))['problem'], isNotEmpty);
    expect(agent.sent, isEmpty);
    agent.failCreate = false;
    expect((await send(target, sessionId: 'agent-1'))['problem'], isNotEmpty);
    expect((await send(target, fresh: true))['sent'], true);
    expect(container.read(agentChatProvider).conversation, 1);
    expect(agent.sent, [(null, 'hello from pet')]);
  });

  test('#4425 another blank chat cannot claim a failed pet draft', () async {
    select(_Agent.backend);
    final target = await offer();
    agent.failCreate = true;
    expect((await send(target, fresh: true))['problem'], isNotEmpty);
    agent.failCreate = false;
    await agent.newChat();
    expect((await send(target, fresh: true))['problem'], isNotEmpty);
    expect(agent.sent, isEmpty);
  });

  test('#4425 a changed engine or switched conversation never redirects a pet question', () async {
    select(_Agent.backend);
    final first = await offer();
    select(null);
    expect((await send(first, fresh: true))['problem'], isNotEmpty);
    select(_Agent.backend);
    final current = await offer();
    await agent.newChat();
    expect((await send(current, sessionId: 'agent-1'))['problem'], isNotEmpty);
    agent.afterAttach = () => select('other');
    expect((await send(await offer(), fresh: true))['problem'], isNotEmpty);
    expect(agent.sent, isEmpty);
    expect(client.prompts, isEmpty);
    expect(sessions.creates, 0);
  });

  test('reply on a result only offers its own chat, even when the pet now tracks another', () async {
    sessions.list.add(session('finished', title: 'Last task'));
    final target = await followUp('finished', HostRef.local);
    expect(target['fresh'], isNull);
    expect(target['current']['sessionId'], 'finished');
    expect(target['current']['line'], contains('Last task · '));
    expect((await send(target, fresh: true))['problem'], isNotEmpty);
    expect((await send(target))['problem'], isNotEmpty);
    expect((await send(target, sessionId: 'finished'))['sent'], true);
    expect(client.prompts.single.$1, 'finished');
    expect(sessions.creates, 0);
  });

  test('reply never falls back to a new or current chat after removal or a host switch', () async {
    final old = await followUp('existing', HostRef.local);
    final removed = await followUp('gone', HostRef.local);
    expect(removed['problem'], isNotEmpty);
    expect(removed['fresh'], isNull);
    expect((await send(old))['problem'], isNotEmpty);
    container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    final switched = await followUp('existing', HostRef.local);
    expect(switched['problem'], isNotEmpty);
    expect(switched['current'], isNull);
    expect(switched['fresh'], isNull);
    expect(client.prompts, isEmpty);
    expect(sessions.creates, 0);
  });

  test('idle target sends through real ChatController with a request receipt', () async {
    final target = await offer();
    expect((target['current'] as Map)['sessionId'], 'existing');
    expect((await send(target))['sent'], true);
    expect(client.prompts.single.$1, 'existing');
    expect(client.prompts.single.$2, 'hello from pet');
    expect(client.prompts.single.$3, isNotEmpty);
    expect(container.read(petAskedProvider), contains(const PetTarget(HostRef.local, 'existing')));
    expect(sessions.creates, 0);
  });

  test('direct host accepts the current chat returned by the pet', () async {
    const host = HostRef.direct('web-a');
    container.read(activeHostProvider.notifier).select(host);
    final target = await offer();
    final current = target['current'] as Map;
    expect(current['host'], host.encode());
    expect((await send(target, host: const HostRef.direct('web-b').encode()))['problem'], isNotEmpty);
    expect((await send(target, host: current['host'], sessionId: current['sessionId']))['sent'], true);
    expect(client.prompts.single.$1, 'existing');
    expect(container.read(petAskedProvider), contains(const PetTarget(host, 'existing')));
  });

  test('direct host bubble offers only its original conversation', () async {
    const host = HostRef.direct('web-a');
    container.read(activeHostProvider.notifier).select(host);
    sessions.list.add(session('finished', title: 'Last task'));
    final target = await followUp('finished', host);
    expect(target['problem'], isNull);
    expect(target['fresh'], isNull);
    expect(target['current']['sessionId'], 'finished');
    expect((await send(target, host: target['current']['host'], sessionId: 'finished'))['sent'], true);
    expect(client.prompts.single.$1, 'finished');
    expect(sessions.creates, 0);
  });

  test('fresh send creates once and uses the new session', () async {
    final target = await offer();
    expect((await send(target, fresh: true))['sent'], true);
    expect(sessions.creates, 1);
    expect(client.prompts.single.$1, 'new-chat');
  });

  test('failed new send preserves the same created session for retry', () async {
    final target = await offer();
    client.fail = true;
    expect((await send(target, fresh: true))['problem'], isNotEmpty);
    client.fail = false;
    expect((await send(target, fresh: true))['sent'], true);
    expect(sessions.creates, 1);
    expect(client.prompts.map((p) => p.$1), ['new-chat', 'new-chat']);
  });

  test('changed host, generation, malformed host and old offer cannot send', () async {
    var target = await offer();
    expect((await send(target, host: '{}'))['problem'], isNotEmpty);
    expect((await send(target, offerId: -1))['problem'], isNotEmpty);
    client.testMux.current = const MuxGeneration(2, 'another', '/tmp');
    expect((await send(target))['problem'], isNotEmpty);
    target = await offer();
    container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    expect((await send(target))['problem'], isNotEmpty);
    expect(client.prompts, isEmpty);
  });

  test('host switch during create never sends into another host', () async {
    sessions.creation = Completer<String>();
    final target = await offer();
    final pending = send(target, fresh: true);
    await Future<void>.delayed(Duration.zero);
    container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    sessions.creation!.complete('created');
    expect((await pending)['problem'], isNotEmpty);
    expect(client.prompts, isEmpty);
  });

  test('concurrent sends do not create or send twice', () async {
    sessions.creation = Completer<String>();
    final target = await offer();
    final first = send(target, fresh: true);
    expect((await send(target, fresh: true))['problem'], isNotEmpty);
    sessions.creation!.complete('created');
    expect((await first)['sent'], true);
    expect(sessions.creates, 1);
    expect(client.prompts, hasLength(1));
  });

  test('missing engine is explicit and never creates a chat', () async {
    client.testMux.current = null;
    final target = await offer();
    expect(target['problem'], isNotEmpty);
    expect((await send(target, fresh: true))['problem'], isNotEmpty);
    expect(sessions.creates, 0);
  });

  test('malformed action host never silently becomes local', () {
    for (final input in [null, '', '{}', '{"kind":"other","id":"x"}', '{"kind":"local","id":"x"}']) {
      expect(petActionHost(input), isNull);
    }
  });

  test('foreground fallback retains typed text without sending it', () {
    final entry = LauncherEntry.parse({'kind': 'new', 'text': 'keep this draft'}) as NewChatEntry;
    expect(entry.text, 'keep this draft');
    expect(entry.voice, false);
  });

  test('only quick ask completion gets a reply preview; merged bubbles drop it', () async {
    final bus = PetEventBus();
    final heard = [];
    final sub = bus.events.listen(heard.add);
    final alert = ChatAlert(
      host: HostRef.local,
      sessionId: 's',
      kind: AlertKind.done,
      key: turnKey,
      title: 'Work',
      text: 'done',
      reply: 'first reply lines',
    );
    bus.alert(alert, DateTime(2026), asked: true);
    bus.alert(alert, DateTime(2026), asked: false);
    expect(heard.first.preview, 'first reply lines');
    expect(heard.last.preview, isNull);
    final bubble = PetBubble(
      id: 'b',
      kind: PetBubbleKind.done,
      target: const PetTarget(HostRef.local, 's'),
      until: DateTime(2026),
      preview: heard.first.preview,
    );
    expect(bubble.toMap()['detail'], 'first reply lines');
    expect(bubble.copyWith(count: 2).toMap().containsKey('detail'), false);
    await sub.cancel();
    bus.dispose();
  });
}

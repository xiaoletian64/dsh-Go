// Issue #4053 regression tests:
// - settleAgentEvents compacts Claude assistant.delta on canonical assistant.message without assistant.attempt.end
// - AgentChatController keeps running + cancel target across mid-turn trimmed attach, feed reset, stale idle + live deltas,
//   and cached disposed -> wake/turn.start, while reliably settling back to idle on turn.end or explicit idle
// - AgentChatScreen + Composer show 「运行中」 and the Stop button whenever a turn streams, and tapping Stop cancels with target.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/desktop/window.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_settings_state.dart';
import 'package:dsh_app/state/agent_transcript_cache.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/composer_quote.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/engine_settings_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/chat/agent/agent_model_sheet.dart';
import 'package:dsh_app/ui/chat/agent/agent_usage_sheet.dart';
import 'package:dsh_app/ui/chat/model_sheet.dart' show effortLabel;
import 'package:dsh_app/ui/chat/widgets/notice_row.dart' show ErrorBanner;
import 'package:dsh_app/ui/chat/agent_chat_list.dart';
import 'package:dsh_app/ui/chat/agent_chat_screen.dart';
import 'package:dsh_app/ui/chat/dsh_ui/dsh_ui.dart';
import 'package:dsh_app/ui/common/segmented_pill.dart';
import 'package:dsh_app/ui/session/agent_conversation_panel.dart';
import 'package:dsh_app/ui/shell/drawer/agent_session_list.dart' show agentSessionsProvider;
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_client/src/hive/node.dart';
import 'package:flutter/material.dart' show Scaffold, TextField;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';

class _FeedSocket extends StreamView<dynamic> implements WebSocket {
  _FeedSocket(_FakeFeedHost server) : this._(server, StreamController<dynamic>());
  _FeedSocket._(this.server, this.incoming) : super(incoming.stream);

  final _FakeFeedHost server;
  final StreamController<dynamic> incoming;
  HiveLink? link;

  void send(Object? message) {
    if (!incoming.isClosed) incoming.add(jsonEncode(message));
  }

  @override
  void add(dynamic data) {
    final decoded = jsonDecode(data as String);
    if (decoded is List<Object?>) {
      link?.receive(decoded);
      return;
    }
    final req = decoded as Map<String, Object?>;
    server.requests.add(req);
    final op = req['op'];
    void ok(Object? result) => send({'id': req['id'], 'ok': true, 'result': result});
    switch (op) {
      case 'link' when server.supportsLinks:
        ok({'v': 1, 'node': server.node.id});
        link = server.node.link(req['node']! as String, send);
      case 'link':
        send({
          'id': req['id'],
          'ok': false,
          'error': {'code': 'unknown-op', 'message': 'no links'},
        });
      case 'attach':
        final handler = server.onAttach;
        if (handler != null) {
          handler(req, this);
        } else {
          ok(server.attachView(feed: req['feed'] == true));
        }
      case 'model-menu':
        if (server.onMenu case final handler?) return handler(req, this);
        send({
          'id': req['id'],
          'ok': false,
          'error': {'code': 'unknown-op', 'message': 'older host'},
        });
      case 'preview':
        void reply() => ok({'events': server.preview});
        final pending = server.onPreview;
        if (pending == null) {
          reply();
        } else {
          pending(reply);
        }
      case 'open':
        if (server.onOpen case final handler?) return handler(req, this);
        ok(server.attachView(feed: req['feed'] == true));
      case 'auth' || 'model' || 'mode' || 'question' || 'session-fork' || 'capabilities' || 'session-earlier':
        if (server.onControl case final handler?) return handler(req, this);
        ok({'kind': 'switched'});
      case 'cancel':
        server.cancelTargets.add(req['target']);
        if (server.onCancel case final handler?) {
          handler(req, this);
          return;
        }
        ok({'outcome': 'confirmed', 'target': req['target'], 'stillQueued': <Object?>[]});
      case 'submit':
        if (server.onSubmit case final handler?) return handler(req, this);
        ok({'accepted': true});
      default:
        ok(<String, Object?>{});
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    link?.down();
    if (!incoming.isClosed) unawaited(incoming.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeFeedHost {
  _FakeFeedHost({
    this.backend = 'claude',
    this.sessionId = 's1',
    this.supportsLinks = true,
    this.instanceId = 'inst-1',
  });

  final String backend;
  final String sessionId;
  final bool supportsLinks;
  final String instanceId;
  final node = HiveNode('host-node');
  final requests = <Map<String, Object?>>[];
  final cancelTargets = <Object?>[];
  final preview = <Map<String, Object?>>[];
  void Function(void Function() reply)? onPreview;
  void Function(Map<String, Object?> request, _FeedSocket socket)? onMenu;
  final legacyEvents = <Map<String, Object?>>[];
  void Function(Map<String, Object?> req, _FeedSocket socket)? onAttach;
  void Function(Map<String, Object?> req, _FeedSocket socket)? onOpen;
  void Function(Map<String, Object?> req, _FeedSocket socket)? onControl;
  void Function(Map<String, Object?> req, _FeedSocket socket)? onSubmit;
  void Function(Map<String, Object?> req, _FeedSocket socket)? onCancel;
  Map<String, Object?>? activeTurn;
  String status = 'idle';
  _FeedSocket? lastSocket;

  String get key => '$backend/$sessionId';

  Map<String, Object?> attachView({required bool feed}) => {
    'key': key,
    'backendId': backend,
    'sessionId': sessionId,
    'cwd': '/work',
    'status': status,
    'instanceId': instanceId,
    'activeTurn': activeTurn,
    'capabilities': {'permissions': true, 'queues': true},
    if (feed) 'feed': '${node.id}/s/$key' else 'events': List.of(legacyEvents),
  };

  void appendEvent(Map<String, Object?> event, [Map<String, Object?>? notes]) {
    legacyEvents.add(event);
    node.feed('s/$key').append(event, notes);
  }

  void appendHostState({Map<String, Object?>? turn}) {
    activeTurn = turn;
    node
        .feed('s/$key')
        .append(
          {'type': 'host.state', 'instanceId': instanceId, 'activeTurn': turn, 'cost': null},
          {'k': 'host.state', 'x': 'host.state'},
        );
  }

  DshClient client() => DshClient(_FakeConn(this));
}

class _FakeConn extends DshConnection {
  _FakeConn(this.server) : super(Uri.parse('http://127.0.0.1:9'));
  final _FakeFeedHost server;

  @override
  Future<DshHttpResponse> get(
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
    bool followRedirects = true,
    int? maxResponseBytes,
  }) async {
    if (!path.endsWith('/sessions')) throw StateError('unexpected GET $path');
    server.requests.add({'op': 'sessions', ...?query});
    return DshHttpResponse(
      200,
      'application/json',
      utf8.encode(
        jsonEncode({
          'sessions': [
            {'id': 'copy', 'title': 'Copied', 'cwd': '/work'},
          ],
        }),
      ),
    );
  }

  @override
  Future<WebSocket> connectWebSocket(String path, {Duration? timeout}) async => server.lastSocket = _FeedSocket(server);
}

class _FixedHost extends ActiveHostController {
  _FixedHost(this._host);
  final HostRef _host;
  @override
  HostRef build() => _host;
  void pointAt(HostRef host) => state = host;
}

class _FixedChoice extends AgentBackendChoiceController {
  _FixedChoice(this._backend);
  final String _backend;
  @override
  String? build() => _backend;
}

class _NoEngineSettings extends EngineSettingsController {
  @override
  Future<EngineSettings?> build() async => null;
}

AgentTranscriptCache _memoryCache() => AgentTranscriptCache(root: () => Future.error('memory-only'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('settleAgentEvents drops Claude assistant.delta after canonical assistant.message', () {
    final settled = settleAgentEvents([
      {'type': 'turn.start', 'turn': 1, 'time': 1},
      {'type': 'assistant.attempt.start', 'attemptId': 'a1', 'turn': 1, 'step': 1},
      {
        'type': 'assistant.delta',
        'attemptId': 'a1',
        'delta': {'kind': 'reasoning', 'text': 'step 1'},
      },
      {
        'type': 'assistant.message',
        'attemptId': 'a1',
        'seq': 1,
        'canonical': true,
        'blocks': [
          {'type': 'reasoning', 'text': 'step 1'},
        ],
      },
      // Non-canonical subagent message must not drop an active main attempt's deltas.
      {'type': 'assistant.attempt.start', 'attemptId': 'a2', 'turn': 1, 'step': 2},
      {
        'type': 'assistant.delta',
        'attemptId': 'a2',
        'delta': {'kind': 'reasoning', 'text': 'live'},
      },
      {
        'type': 'assistant.message',
        'attemptId': 'a2',
        'parentCallId': 'sub-1',
        'canonical': false,
        'blocks': <Object?>[],
      },
    ]);

    expect(settled.where((e) => e['type'] == 'assistant.delta').map((e) => e['attemptId']).toList(), ['a2']);
  });

  test('a completed child attempt only compacts deltas from its own lane', () {
    final delta = {'type': 'assistant.delta', 'attemptId': 'same'};
    final kept = settleAgentEvents([
      delta,
      {...delta, 'parentCallId': 'left'},
      {...delta, 'parentCallId': 'right'},
      {'type': 'assistant.attempt.end', 'attemptId': 'same', 'parentCallId': 'left'},
    ]);
    expect(kept.where((e) => e['type'] == 'assistant.delta').map((e) => e['parentCallId']), [null, 'right']);
  });

  test('mid-turn trimmed attach and feed reset stay running, cancel with target, and settle on turn.end', () async {
    const hostRef = HostRef.ssh('pc-trim');
    SharedPreferences.setMockInitialValues({});

    final host = _FakeFeedHost(sessionId: 's-trim', instanceId: 'inst-trim')..status = 'running';
    // Feed was trimmed past turn.start: only settled between-step events and host.state remain.
    host.appendEvent({
      'type': 'assistant.message',
      'seq': 10,
      'attemptId': 'a1',
      'canonical': true,
      'blocks': [
        {'type': 'text', 'text': 'checking files'},
      ],
    });
    host.appendEvent({'type': 'tool.result', 'seq': 11, 'callId': 'c1', 'text': 'ok', 'isError': false});
    host.appendHostState(turn: {'turn': 1, 'turnToken': 42});

    final client = host.client();
    addTearDown(client.close);
    final cache = _memoryCache();
    addTearDown(cache.flush);
    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(hostRef)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('claude')),
        agentTranscriptCacheProvider.overrideWithValue(cache),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-trim'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    await container
        .read(agentChatProvider.notifier)
        .resume(const AgentSessionSummary(id: 's-trim', cwd: '/work', title: 'Trimmed'));
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(container.read(agentChatProvider).running, isTrue);

    // Simulate a live feed reset (trim past floor) mid-turn: still running and cancel target intact.
    host.node.feed('s/${host.key}').restart('epoch-2', 50);
    host.appendEvent({'type': 'tool.result', 'seq': 51, 'callId': 'c2', 'text': 'edited', 'isError': false});
    host.appendHostState(turn: {'turn': 1, 'turnToken': 42});
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(container.read(agentChatProvider).running, isTrue);

    await container.read(agentChatProvider.notifier).stop();
    expect(host.cancelTargets, [
      {'instanceId': 'inst-trim', 'turnToken': 42},
    ]);

    // Turn ends cleanly -> converges back to idle and clears stopping.
    host.status = 'idle';
    host.appendEvent({
      'type': 'turn.end',
      'turn': 1,
      'time': 99,
      'reason': {'kind': 'interrupted'},
    });
    host.appendHostState(turn: null);
    await Future<void>.delayed(const Duration(milliseconds: 40));

    final settled = container.read(agentChatProvider);
    expect((settled.running, settled.stopping), (false, false));
  });

  test('out-of-order idle followed by live reasoning delta immediately flips running back to true', () async {
    const hostRef = HostRef.ssh('pc-ooo');
    SharedPreferences.setMockInitialValues({});

    final host = _FakeFeedHost(sessionId: 's-ooo', supportsLinks: false, instanceId: 'inst-ooo')
      ..status = 'running'
      ..activeTurn = {'turn': 1, 'turnToken': 7}
      ..legacyEvents.addAll([
        {'type': 'turn.start', 'turn': 1, 'origin': 'user', 'time': 1},
        {'type': 'session.status', 'status': 'idle'},
      ]);

    final client = host.client();
    addTearDown(client.close);
    final cache = _memoryCache();
    addTearDown(cache.flush);
    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(hostRef)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('claude')),
        agentTranscriptCacheProvider.overrideWithValue(cache),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-ooo'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    await container
        .read(agentChatProvider.notifier)
        .resume(const AgentSessionSummary(id: 's-ooo', cwd: '/work', title: 'Out of order'));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    // Explicit trailing session.status: idle stays idle (no false running on e.g. systemError).
    expect(container.read(agentChatProvider).running, isFalse);

    // Live reasoning delta arrives -> immediately transitions to running (no coalesce delay).
    host.lastSocket!.send({
      'op': 'events',
      'key': host.key,
      'instanceId': 'inst-ooo',
      'activeTurn': {'turn': 1, 'turnToken': 7},
      'cost': null,
      'events': [
        {
          'type': 'assistant.delta',
          'attemptId': 'a-live',
          'index': 0,
          'time': 5,
          'delta': {'kind': 'reasoning', 'text': 'thinking'},
        },
      ],
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(container.read(agentChatProvider).running, isTrue);

    await container.read(agentChatProvider.notifier).stop();
    expect(host.cancelTargets, [
      {'instanceId': 'inst-ooo', 'turnToken': 7},
    ]);
  });

  for (final running in [false, true]) {
    test('an inbox selection attaches to the known target without starting it (live: $running)', () async {
      SharedPreferences.setMockInitialValues({});
      final host = _FakeFeedHost(backend: 'codex', sessionId: 't-42', supportsLinks: false)
        ..onAttach = (req, socket) {
          socket.send({
            'id': req['id'],
            'ok': false,
            'error': {'code': 'not-live', 'message': 'closed'},
          });
        };
      final client = host.client();
      addTearDown(client.close);
      final id = 'inbox-$running';
      final container = ProviderContainer(overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(HostRef.ssh(id))),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice(host.backend)),
        agentTranscriptCacheProvider.overrideWithValue(_memoryCache()),
        activeConnectionProvider.overrideWithValue(AsyncData(
          HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: id),
        )),
      ]);
      addTearDown(container.dispose);
      final controller = container.read(agentChatProvider.notifier);
      const summary = AgentSessionSummary(id: 't-42', title: 'Task', cwd: '/work');
      if (running) {
        host.preview.add({'type': 'session.title', 'title': 'Earlier'});
        await controller.resume(summary);
        expect(container.read(agentChatProvider).asleep, isTrue);
        host.onAttach = null;
        host.legacyEvents.add({'type': 'session.ready', 'sessionId': host.sessionId, 'cwd': '/work'});
      }
      await controller.resume(summary, attachOnly: true);
      expect(host.requests.map((r) => r['op']), isNot(contains('open')));
      expect(container.read(agentChatProvider).session?.sessionId, running ? host.sessionId : null);
    });
  }

  test('cached disposed transcript rests idle while asleep and enters running on wake turn.start', () async {
    const hostRef = HostRef.ssh('pc-disp');
    SharedPreferences.setMockInitialValues({
      'agent_session.ssh.pc-disp.claude': jsonEncode({'sessionId': 's-disp', 'cwd': '/work', 'title': 'Disposed'}),
    });

    final cache = _memoryCache();
    addTearDown(cache.flush);
    cache.write('ssh.pc-disp', 'claude/s-disp', [
      {'type': 'session.ready', 'sessionId': 's-disp', 'cwd': '/work'},
      {'type': 'session.status', 'status': 'disposed'},
    ]);

    final host = _FakeFeedHost(sessionId: 's-disp', supportsLinks: false, instanceId: 'inst-disp')
      ..preview.add({'type': 'session.title', 'title': 'While away'})
      ..onAttach = (req, s) {
        s.send({
          'id': req['id'],
          'ok': false,
          'error': {'code': 'not-live', 'message': 'closed'},
        });
      }
      ..legacyEvents.addAll([
        {'type': 'session.ready', 'sessionId': 's-disp', 'cwd': '/work'},
      ]);

    final client = host.client();
    addTearDown(client.close);
    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(hostRef)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('claude')),
        agentTranscriptCacheProvider.overrideWithValue(cache),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-disp'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final asleepView = container.read(agentChatProvider);
    expect((asleepView.asleep, asleepView.transcript.status, asleepView.running), (true, 'idle', false));

    expect(asleepView.transcript.title, 'While away');
    expect(host.requests.where((r) => r['op'] == 'preview'), hasLength(1));
    host.preview.clear();
    const summary = AgentSessionSummary(id: 's-disp', title: 'Disposed', cwd: '/work');
    final controller = container.read(agentChatProvider.notifier);
    await controller.resume(summary);
    expect(container.read(agentChatProvider).transcript.title, 'While away');

    // Another device continued this sleeping conversation after we cached it.
    host.preview.add({'type': 'session.title', 'title': 'Newer on Host'});
    await controller.resume(summary);
    await pumpEventQueue();
    expect(container.read(agentChatProvider).transcript.title, 'Newer on Host');
    expect(cache.peek('ssh.pc-disp', host.key)!.last['title'], 'Newer on Host');
    expect(container.read(agentChatProvider).asleep, isTrue);
    expect(host.requests.where((r) => r['op'] == 'open'), isEmpty);

    // A repeated selection can overlap the first background preview. The
    // older result arriving first must not prevent the newer one taking over.
    final earlier = Completer<void Function()>();
    final later = Completer<void Function()>();
    host.onPreview = earlier.complete;
    final firstRefresh = controller.resume(summary);
    final finishFirst = await earlier.future;
    host.onPreview = later.complete;
    final secondRefresh = controller.resume(summary);
    final finishSecond = await later.future;
    host.preview.add({'type': 'session.title', 'title': 'Earlier preview'});
    finishFirst();
    await firstRefresh;
    host.preview.add({'type': 'session.title', 'title': 'Latest preview'});
    finishSecond();
    await secondRefresh;
    expect(container.read(agentChatProvider).transcript.title, 'Latest preview');
    expect(cache.peek('ssh.pc-disp', host.key)!.last['title'], 'Latest preview');
    expect(host.requests.where((r) => r['op'] == 'open'), isEmpty);

    final pending = Completer<void Function()>();
    host.onPreview = pending.complete;
    final refresh = controller.resume(summary);
    final finish = await pending.future;
    expect(await controller.send('continue'), isTrue);
    host.preview.add({'type': 'session.title', 'title': 'Too late'});
    finish();
    await refresh;
    expect(container.read(agentChatProvider).transcript.title, isNot('Too late'));
    host.lastSocket!.send({
      'op': 'events',
      'key': host.key,
      'instanceId': 'inst-disp',
      'activeTurn': {'turn': 1, 'turnToken': 3},
      'cost': null,
      'events': [
        {'type': 'turn.start', 'turn': 1, 'origin': 'user', 'time': 10},
      ],
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(container.read(agentChatProvider).running, isTrue);
  });

  Future<void> withSleepingChat(
    WidgetTester tester,
    String hostId,
    Future<void> Function(_FakeFeedHost host, ProviderContainer container) exercise, {
    bool detail = false,
    void Function(_FakeFeedHost)? linked,
    String backend = 'claude',
    AgentActiveChannelSummary? activeChannel,
  }) async {
    usePhoneView(tester);
    final hostRef = HostRef.ssh(hostId);
    SharedPreferences.setMockInitialValues({
      'agent_session.ssh.$hostId.$backend': jsonEncode({'sessionId': 's-recover', 'cwd': '/work', 'title': 'Recover'}),
    });
    final host = _FakeFeedHost(backend: backend, sessionId: 's-recover', supportsLinks: linked != null)
      ..onAttach = (req, s) {
        s.send({
          'id': req['id'],
          'ok': false,
          'error': {'code': 'not-live', 'message': 'closed'},
        });
      }
      ..legacyEvents.add({'type': 'session.title', 'title': 'Recovered log'});
    linked?.call(host);
    final client = host.client();
    final cache = _memoryCache();

    await tester.pumpWidget(
      testApp(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(hostRef)),
          agentBackendChoiceProvider.overrideWith(() => _FixedChoice(backend)),
          agentTranscriptCacheProvider.overrideWithValue(cache),
          localConnectionProvider.overrideWith(NoLocalEngine.new),
          sessionsProvider.overrideWith(() => FakeSessions()),
          engineSettingsProvider.overrideWith(_NoEngineSettings.new),
          agentBackendsProvider.overrideWith(
            (ref) async => activeChannel == null
                ? null
                : AgentBackendsSnapshot(
                    backends: [
                      AgentBackendInfo(
                        id: backend,
                        label: 'Antigravity',
                        acp: true,
                        installed: true,
                        activeChannel: activeChannel,
                      ),
                    ],
                    live: const [],
                  ),
          ),
          settingsProvider.overrideWith(() => TestSettings()),
          activeConnectionProvider.overrideWithValue(
            AsyncData<HostConnection?>(
              HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: hostId),
            ),
          ),
        ],
        detail ? const Scaffold(body: AgentConversationPanel()) : const AgentChatScreen(),
      ),
    );
    await pumpFrames(tester);
    await tester.pump(const Duration(milliseconds: 100));
    await pumpFrames(tester);

    final screen = find.byType(detail ? AgentConversationPanel : AgentChatScreen);
    final container = ProviderScope.containerOf(tester.element(screen), listen: false);
    await exercise(host, container);
    // Unmount and drain timers inside FakeAsync so teardown never waits across zones.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
    await cache.flush();
    await client.close();
  }

  testWidgets('#4619 tapping retry twice opens a failed agent session only once', (tester) async {
    await withSleepingChat(tester, 'pc-agy-retry', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': false,
        'error': {'code': 'login-required', 'message': 'please log in'},
      });
      await controller.wake();
      await pumpFrames(tester);
      expect(container.read(agentChatProvider).retryable, isTrue);
      host.requests.clear();
      host.onOpen = null;
      await Future.wait([controller.retry(), controller.retry()]);
      await pumpFrames(tester);
      expect(host.requests.where((r) => r['op'] == 'open'), hasLength(1));
      expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
      expect(container.read(agentChatProvider).session?.key, host.key);
    }, backend: 'acp:agy');
  });

  for (final switched in [false, true]) {
    testWidgets('#4619 in-session sign-in only reports a failure to its own chat (switched=$switched)', (tester) async {
      await withSleepingChat(tester, 'pc-agy-login-$switched', (host, container) async {
        final controller = container.read(agentChatProvider.notifier);
        host.onOpen = (req, socket) => socket.send({
          'id': req['id'],
          'ok': true,
          'result': {
            ...host.attachView(feed: false),
            'capabilities': {
              'auth': {'login': true},
            },
          },
        });
        await controller.wake();
        late VoidCallback finish;
        host.onControl = (req, socket) {
          if (req['op'] != 'auth') {
            socket.send({'id': req['id'], 'ok': true, 'result': {}});
            return;
          }
          finish = () => socket.send({
            'id': req['id'],
            'ok': false,
            'error': {'code': 'login-required', 'message': 'not logged in'},
          });
        };
        expect(await controller.send('/login'), isTrue);
        expect(await controller.send('/login'), isTrue);
        await pumpFrames(tester);
        if (switched) await controller.newChat();
        finish();
        await pumpFrames(tester);
        final view = container.read(agentChatProvider);
        expect(view.error, switched ? isNull : appL10n.agentOpenSignIn('acp:agy'));
        expect(host.requests.where((r) => r['op'] == 'auth'), hasLength(1));
        if (!switched) {
          host.onControl = null;
          expect(await controller.send('/login'), isTrue);
          await pumpFrames(tester);
          expect(host.requests.where((r) => r['op'] == 'auth'), hasLength(2));
          expect(container.read(agentChatProvider).error, isNull);
        }
        expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
      }, backend: 'acp:agy');
    });
  }

  for (final outcome in ['changed', 'left', 'older host']) {
    testWidgets('#4623 agy quota follows in-session sign-in ($outcome)', (tester) async {
      await withSleepingChat(tester, 'pc-agy-quota-$outcome', (host, container) async {
        final controller = container.read(agentChatProvider.notifier);
        const auth = {'login': true};
        host.onOpen = (req, socket) => socket.send({
          'id': req['id'],
          'ok': true,
          'result': {
            ...host.attachView(feed: false),
            'capabilities': {'auth': auth, 'rateLimits': false},
          },
        });
        await controller.wake();
        await controller.contextUsage();
        final queries = host.requests.where((r) => r['op'] == 'refresh-limits');
        expect(queries, isEmpty);

        var oauth = true;
        late VoidCallback finish;
        host.onControl = (req, socket) {
          if (req['op'] != 'capabilities') return socket.send({'id': req['id'], 'ok': true, 'result': {}});
          finish = () => socket.send({
            'id': req['id'],
            'ok': outcome != 'older host',
            if (outcome == 'older host') 'error': {'code': 'unknown-op', 'message': 'older host'},
            'result': {'auth': auth, 'rateLimits': oauth},
          });
        };
        Future<void> login() async {
          expect(await controller.send('/login'), isTrue);
          await pumpFrames(tester);
          if (outcome == 'left') await controller.newChat();
          finish();
          await pumpFrames(tester);
          expect(container.read(agentChatProvider).error, isNull);
          expect(container.read(agentChatProvider).capabilities.rateLimits, oauth && outcome == 'changed');
        }

        await login();
        expect(queries, isEmpty);
        await controller.contextUsage();
        if (outcome == 'changed') {
          expect(queries.single['key'], host.key);
          oauth = false;
          await login();
          await controller.contextUsage();
          expect(queries, hasLength(1));
        } else {
          expect(queries, isEmpty);
        }
      }, backend: 'acp:agy');
    });
  }

  for (final (recorded, asleep) in [(false, false), (true, false), (true, true)]) {
    testWidgets('#4619 lost reply reconciles history without resending (recorded=$recorded, asleep=$asleep)', (
      tester,
    ) async {
      await withSleepingChat(tester, 'pc-agy-lost-reply-$recorded-$asleep', (host, container) async {
        final controller = container.read(agentChatProvider.notifier);
        await controller.wake();
        late Map<String, Object?> input;
        host.onSubmit = (req, socket) {
          input = {'type': 'user.message', 'id': (req['input'] as Map)['clientMessageId'], 'text': 'first'};
          if (recorded) host.appendEvent(input);
          if (asleep) host.preview.add(input);
          unawaited(socket.close());
        };
        expect(await controller.send('first'), isTrue);
        await pumpFrames(tester);
        expect(container.read(agentChatProvider).connected, isFalse);
        if (!asleep) host.onAttach = null;
        await tester.pump(const Duration(seconds: 2));
        await pumpFrames(tester);
        final view = container.read(agentChatProvider);
        expect(view.connected, isTrue);
        expect(view.asleep, asleep);
        expect(view.pending, isNull);
        expect(view.error, recorded ? isNull : appL10n.agentSubmitUnsure);
        if (!recorded) {
          host.lastSocket!.send({
            'op': 'events',
            'key': host.key,
            'events': [
              {'type': 'user.message', 'id': 'different-id', 'text': 'first'},
            ],
          });
          await pumpFrames(tester);
          expect(find.text(appL10n.agentSubmitUnsure), findsOneWidget);
          host.lastSocket!.send({
            'op': 'events',
            'key': host.key,
            'events': [input],
          });
          await pumpFrames(tester);
          expect(container.read(agentChatProvider).error, isNull);
          expect(find.text(appL10n.agentSubmitUnsure), findsNothing);
        }
        expect(host.requests.where((r) => r['op'] == 'submit'), hasLength(1));
      }, backend: 'acp:agy');
    });
  }

  testWidgets('#4619 a not-live refusal resubmits once with the same client message ID', (tester) async {
    await withSleepingChat(tester, 'pc-agy-expired', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      host.onSubmit = (req, socket) {
        host.onSubmit = null;
        socket.send({
          'id': req['id'],
          'ok': false,
          'error': {'code': 'not-live', 'message': 'expired'},
        });
      };
      expect(await controller.send('first'), isTrue);
      final submits = host.requests.where((r) => r['op'] == 'submit');
      expect(submits, hasLength(2));
      expect(submits.map((r) => (r['input'] as Map)['clientMessageId']).toSet(), {
        container.read(agentChatProvider).pending!.requestId,
      });
    }, backend: 'acp:agy');
  });

  void paged(_FakeFeedHost host) {
    host.appendEvent({'type': 'session.ready', 'mode': 'plan', 'effort': 'high'});
    host.appendEvent({'type': 'task.start', 'taskId': 'task', 'description': 'build'});
    host.appendEvent({'type': 'task.output', 'taskId': 'task', 'text': 'part 1'});
    for (var i = 1; i <= 60; i++) {
      host.appendEvent({'type': 'turn.start', 'turn': i, 'time': i});
      host.appendEvent({'type': 'user.message', 'id': 'u$i', 'text': 'Message $i', 'seq': i * 2, 'time': i});
      host.appendEvent({
        'type': 'assistant.message',
        'turn': i,
        'seq': i * 2 + 1,
        'attemptId': 'a$i',
        'time': i,
        'blocks': [
          {'type': 'text', 'text': 'Answer $i'},
        ],
      });
      host.appendEvent({
        'type': 'turn.end',
        'turn': i,
        'time': i,
        'cost': {'amount': i, 'currency': 'USD'},
      });
    }
    host.onAttach = (req, socket) {
      socket.send({
        'id': req['id'],
        'ok': true,
        'result': {
          ...host.attachView(feed: true),
          'cost': {'amount': 65, 'currency': 'USD', 'source': 'reported'},
          'history': {
            'epoch': host.node.feed('s/${host.key}').epoch,
            'before': 124,
            'seed': host.legacyEvents.take(3).toList(),
          },
        },
      });
    };
  }

  void Function() holdPage(_FakeFeedHost host) {
    late void Function() release;
    host.onControl = (req, socket) {
      release = () => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {'events': host.legacyEvents.take(123).toList()},
      });
    };
    return () => release();
  }

  testWidgets('#4535 reading back fills the top once and keeps the same message under the reader', (tester) async {
    await withSleepingChat(
      tester,
      'pc-history-scroll',
      (host, container) async {
        final release = holdPage(host);
        AgentChatView view() => container.read(agentChatProvider);
        expect(view().turns, hasLength(30));
        expect(view().hasEarlier, isTrue);
        expect(view().loadingEarlier, isFalse);
        final list = find.descendant(of: find.byType(AgentChatList), matching: find.byType(CustomScrollView));
        final position = tester.widget<CustomScrollView>(list).controller!.position;
        expect(position.extentAfter, closeTo(0, 1));
        position.jumpTo(position.minScrollExtent + 180);
        await pumpFrames(tester, 5);
        expect(view().loadingEarlier, isTrue);
        await container.read(agentChatProvider.notifier).loadEarlier();
        expect(host.requests.singleWhere((r) => r['op'] == 'attach')['historyTurns'], 30);
        expect(host.requests.singleWhere((r) => r['op'] == 'session-earlier')['before'], 124);
        final row = find.byKey(const ValueKey('pu34'));
        final before = tester.getTopLeft(row).dy;
        release();
        await pumpFrames(tester, 16);
        expect(view().turns, hasLength(60));
        expect(view().items.whereType<UserChatItem>().first.text, 'Message 1');
        expect(view().items.whereType<UserChatItem>().last.text, 'Message 60');
        expect(view().hasEarlier, isFalse);
        expect(view().loadingEarlier, isFalse);
        expect(tester.getTopLeft(row).dy, closeTo(before, 1));
        expect(position.extentBefore, greaterThan(800));
      },
      backend: 'acp:agy',
      linked: paged,
    );
  });

  testWidgets('#4535 late page preserves pending, active tasks, latest cost and the current stop target', (
    tester,
  ) async {
    await withSleepingChat(
      tester,
      'pc-history-live',
      (host, container) async {
        final release = holdPage(host);
        final controller = container.read(agentChatProvider.notifier);
        AgentChatView view() => container.read(agentChatProvider);
        final page = controller.loadEarlier();
        await pumpFrames(tester);
        expect(await controller.send('new input'), isTrue);
        host.appendEvent({'type': 'task.output', 'taskId': 'task', 'text': ' + part 2'});
        host.appendEvent({'type': 'turn.start', 'turn': 61, 'time': 61});
        host.appendEvent({
          'type': 'question.request',
          'request': {'requestId': 'now', 'questions': []},
        });
        host.appendHostState(turn: {'turn': 61, 'turnToken': 112});
        await pumpFrames(tester);
        expect(view().running, isTrue);
        release();
        await page;
        expect(view().pending?.text, 'new input');
        expect(view().transcript.tasks.single.output, 'part 1 + part 2');
        expect(view().transcript.cost?.amount, 65);
        expect(view().questions.single.eventId, 'now');
        expect(view().turns, hasLength(61));
        expect(view().running, isTrue);
        await controller.stop();
        expect(host.cancelTargets.single, {'instanceId': host.instanceId, 'turnToken': 112});
        expect(host.requests.where((r) => r['op'] == 'submit'), hasLength(1));
      },
      backend: 'acp:agy',
      linked: paged,
    );
  });

  testWidgets('#4535 an expired page reattaches without replaying a pending input', (tester) async {
    await withSleepingChat(
      tester,
      'pc-history-expired',
      (host, container) async {
        final controller = container.read(agentChatProvider.notifier);
        expect(await controller.send('waiting'), isTrue);
        host.onControl = (req, socket) => socket.send({
          'id': req['id'],
          'ok': false,
          'error': {'code': 'history-expired'},
        });
        host.onAttach = (req, socket) => socket.send({
          'id': req['id'],
          'ok': true,
          'result': {
            ...host.attachView(feed: true),
            'history': {'epoch': host.node.feed('s/${host.key}').epoch, 'before': 204},
          },
        });
        await controller.loadEarlier();
        await pumpFrames(tester);
        final view = container.read(agentChatProvider);
        expect(view.turns, hasLength(10));
        expect(view.items.whereType<UserChatItem>().first.text, 'Message 51');
        expect(view.pending?.text, 'waiting');
        expect(view.loadingEarlier, isFalse);
        expect(view.hasEarlier, isTrue);
        expect(host.requests.where((r) => r['op'] == 'attach'), hasLength(2));
        expect(host.requests.where((r) => r['op'] == 'submit'), hasLength(1));
        expect(host.requests.where((r) => r['op'] == 'open'), isEmpty);
      },
      backend: 'acp:agy',
      linked: paged,
    );
  });

  testWidgets('#4535 reset and navigation reject a late page', (tester) async {
    for (final navigate in [false, true]) {
      await withSleepingChat(
        tester,
        'pc-history-discard-$navigate',
        (host, container) async {
          final release = holdPage(host);
          final controller = container.read(agentChatProvider.notifier);
          final page = controller.loadEarlier();
          await pumpFrames(tester);
          if (navigate) {
            await controller.newChat();
          } else {
            host.appendEvent({'type': 'session.reset'});
            host.appendEvent({'type': 'user.message', 'id': 'new', 'seq': 1, 'text': 'after reset'});
          }
          await pumpFrames(tester);
          release();
          await page;
          final view = container.read(agentChatProvider);
          expect(view.hasEarlier || view.loadingEarlier, isFalse);
          expect(view.items.whereType<UserChatItem>().map((e) => e.text), navigate ? [] : ['after reset']);
        },
        backend: 'acp:agy',
        linked: paged,
      );
    }
  });

  const selectable = {
    'models': {
      'current': 'large',
      'options': [
        {'id': 'large', 'label': 'Large'},
        {'id': 'small', 'label': 'Small'},
      ],
    },
    'effort': {
      'levels': [
        {'id': 'focus', 'label': 'Focused'},
      ],
    },
  };

  Future<void> switchToNext(_FakeFeedHost host, AgentChatController controller) async {
    host.onAttach = (req, socket) => socket.send({
      'id': req['id'],
      'ok': true,
      'result': {
        ...host.attachView(feed: false),
        'key': 'claude/next',
        'sessionId': 'next',
        'capabilities': selectable,
      },
    });
    await controller.resume(const AgentSessionSummary(id: 'next', title: 'Next', cwd: '/next'));
  }

  testWidgets('#3802 a title entered in the previous session must not rename the next one', (tester) async {
    await withSleepingChat(tester, 'rename-next', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {
          ...host.attachView(feed: false),
          'capabilities': {'rename': true},
        },
      });
      await controller.wake();
      await pumpFrames(tester);
      await tester.tap(find.byIcon(AppIcons.rename));
      await pumpFrames(tester);
      await tester.enterText(find.byType(TextField), 'Current title');
      await tester.tap(find.text(appL10n.commonSave));
      await pumpFrames(tester);
      final rename = host.requests.singleWhere((r) => r['op'] == 'rename');
      expect((rename['key'], rename['title']), ('claude/s-recover', 'Current title'));
      host.requests.clear();

      await tester.tap(find.text('Recovered log').first);
      await pumpFrames(tester);
      await tester.enterText(find.byType(TextField), 'Previously open chat');
      await switchToNext(host, controller);
      await pumpFrames(tester);
      await tester.tap(find.text(appL10n.commonSave));
      await pumpFrames(tester);
      expect(host.requests.where((r) => r['op'] == 'rename'), isEmpty);
      expect(find.byIcon(AppIcons.rename), findsNothing);
    }, detail: true);
  });

  testWidgets('fork needs host support and an idle session, and leaves the original open', (tester) async {
    await withSleepingChat(tester, 'pc-fork', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      final fork = find.byKey(const ValueKey('agent-overview-fork'));
      void advertise(bool supported) {
        host.onOpen = (req, socket) => socket.send({
          'id': req['id'],
          'ok': true,
          'result': {
            ...host.attachView(feed: false),
            'capabilities': {'fork': true, if (supported) 'sessionFork': true},
          },
        });
      }

      advertise(false);
      await controller.wake();
      await pumpFrames(tester);
      expect(fork, findsNothing);
      await controller.newChat();
      await controller.resume(const AgentSessionSummary(id: 's-recover', title: 'Recover', cwd: '/work'));
      advertise(true);
      await controller.wake();
      await pumpFrames(tester);
      await tester.ensureVisible(fork);
      await pumpFrames(tester);
      final history = agentSessionsProvider(null);
      final workspace = agentSessionsProvider('/work');
      container.listen(history, (_, _) {});
      container.listen(workspace, (_, _) {});
      host.requests.clear();
      void status(String value) => host.lastSocket!.send({
        'op': 'events',
        'key': host.key,
        'events': [
          {'type': 'session.status', 'status': value},
        ],
      });
      status('requires-action');
      await pumpFrames(tester);
      expect(container.read(agentChatProvider).running, isTrue);
      await tester.tap(fork);
      await pumpFrames(tester);
      expect(host.requests, isEmpty);

      status('idle');
      await pumpFrames(tester);
      late VoidCallback finish;
      host.onControl = (req, socket) => finish = () => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {'backendId': 'claude', 'sessionId': 'copy'},
      });
      await tester.tap(fork);
      await pumpFrames(tester);
      await tester.tap(fork);
      await pumpFrames(tester);
      expect(host.requests.single['op'], 'session-fork');
      expect(host.requests.single['key'], host.key);
      finish();
      await pumpFrames(tester);
      expect(find.textContaining('已创建分叉'), findsOneWidget);
      expect(container.read(agentChatProvider).session?.key, host.key);
      expect(host.requests.map((r) => r['op']), ['session-fork', 'sessions', 'sessions']);
      expect(host.requests.skip(1).map((r) => r['cwd']), unorderedEquals([null, '/work']));
      for (final list in [history, workspace]) {
        expect(container.read(list).sessions.single.id, 'copy');
      }
    }, detail: true);
  });

  testWidgets('a late fork result cannot open or notify another host', (tester) async {
    await withSleepingChat(tester, 'pc-fork-old', (host, container) async {
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {
          ...host.attachView(feed: false),
          'capabilities': {'sessionFork': true},
        },
      });
      await container.read(agentChatProvider.notifier).wake();
      await pumpFrames(tester);
      final fork = find.byKey(const ValueKey('agent-overview-fork'));
      await tester.ensureVisible(fork);
      late VoidCallback finish;
      host.onControl = (req, socket) => finish = () => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {'backendId': 'claude', 'sessionId': 'copy'},
      });
      host.requests.clear();
      await tester.tap(fork);
      await pumpFrames(tester);
      expect(host.requests.single['op'], 'session-fork');
      (container.read(activeHostProvider.notifier) as _FixedHost).pointAt(const HostRef.ssh('pc-fork-new'));
      finish();
      await pumpFrames(tester);
      expect(find.textContaining('已创建分叉'), findsNothing);
      expect(container.read(agentChatProvider).session, isNull);
      expect(host.requests.where((r) => r['op'] == 'open' || r['op'] == 'sessions'), isEmpty);
    }, detail: true);
  });

  testWidgets('a new chat detaches before the same session is opened again', (tester) async {
    await withSleepingChat(tester, 'pc-quick-reopen', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      host.requests.clear();
      host.onAttach = null;
      final leaving = controller.newChat();
      await controller.resume(const AgentSessionSummary(id: 's-recover', title: 'Recover', cwd: '/work'));
      await leaving;
      final ops = host.requests.map((req) => req['op']).where((op) => op == 'attach' || op == 'detach');
      expect(ops, ['detach', 'attach']);
      expect(container.read(agentChatProvider).session?.key, host.key);
    });
  });

  testWidgets('a late mode failure cannot mark a different conversation as ended', (tester) async {
    await withSleepingChat(tester, 'pc-late-mode', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      late VoidCallback finish;
      host.onControl = (req, socket) => finish = () => socket.send({
        'id': req['id'],
        'ok': false,
        'error': {'code': 'not-live', 'message': 'closed'},
      });
      final change = controller.setMode('plan');
      await pumpFrames(tester);
      await switchToNext(host, controller);
      finish();
      await change;
      expect(container.read(agentChatProvider).session?.key, 'claude/next');
      expect(container.read(agentChatProvider).error, isNull);
    });
  });

  const extended = 'ccs-claude-demo--flash[1m]';
  const switched = {
    'kind': 'switched',
    'effort': {
      'current': 'low',
      'levels': [
        {'id': 'low', 'label': 'Low'},
        {'id': 'max', 'label': 'Max'},
      ],
    },
  };

  for (final leave in [false, true]) {
    testWidgets('#4237 late ACP options follow the first prompt and stay in their session (leave=$leave)', (
      tester,
    ) async {
      await withSleepingChat(tester, 'late-options', (host, container) async {
        final controller = container.read(agentChatProvider.notifier);
        await controller.newChat();
        expect(await controller.send('first ACP prompt'), isTrue);
        expect(host.requests.where((r) => r['op'] == 'submit'), hasLength(1));
        expect(container.read(agentChatProvider).capabilities.models, isEmpty);
        late VoidCallback reply;
        host.onControl = (req, socket) =>
            reply = () => socket.send({'id': req['id'], 'ok': true, 'result': selectable});
        void update() => host.lastSocket!.send({
          'op': 'events',
          'key': host.key,
          'events': [
            {'type': 'model.changed', 'model': 'large', 'source': 'settings'},
          ],
        });
        update();
        update();
        await pumpFrames(tester);
        expect(host.requests.where((r) => r['op'] == 'capabilities'), hasLength(1));
        if (leave) await controller.newChat();
        reply();
        await pumpFrames(tester);
        final caps = container.read(agentChatProvider).capabilities;
        if (leave) {
          expect(caps.models, isEmpty);
          expect(caps.efforts, isEmpty);
        } else {
          expect(caps.models.map((o) => o.id), ['large', 'small']);
          expect(caps.efforts.single.id, 'focus');
          expect(caps.permissions, isTrue);
          update();
          await pumpFrames(tester);
          expect(host.requests.where((r) => r['op'] == 'capabilities'), hasLength(1));
          unawaited(showAgentModelSheet(tester.element(find.byType(AgentChatScreen))));
          await pumpFrames(tester);
          expect(find.text('Small'), findsOneWidget);
        }
        expect(host.requests.where((r) => r['op'] == 'submit'), hasLength(1));
      }, backend: 'acp:custom-test');
    });
  }

  testWidgets('#3986 refresh keeps the last list on errors and never changes the selected model', (tester) async {
    await withSleepingChat(tester, 'reload-models', (host, container) async {
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {...host.attachView(feed: false), 'capabilities': selectable},
      });
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      await pumpFrames(tester);
      unawaited(showAgentModelSheet(tester.element(find.byType(AgentChatScreen))));
      await pumpFrames(tester);
      late VoidCallback reply;
      const updated = {
        'models': {
          'current': 'new',
          'options': [
            {'id': 'new', 'label': 'Brand new'},
            {'id': 'large', 'label': 'Large'},
          ],
        },
      };
      host.onControl = (req, socket) {
        expect(req['op'], 'capabilities');
        expect(req['refreshModels'], isTrue);
        reply = () => socket.send({'id': req['id'], 'ok': true, 'result': updated});
      };
      Future<void> reload() async {
        await tester.tap(find.byTooltip('刷新可用模型'));
        await pumpFrames(tester);
      }

      await reload();
      expect(find.byTooltip('刷新可用模型'), findsNothing);
      expect(find.text('Small'), findsOneWidget);
      reply();
      await pumpFrames(tester);
      expect(find.text('Small'), findsNothing);
      expect(find.text('Brand new'), findsOneWidget);
      expect(container.read(agentChatProvider).model, 'large');
      host.onControl = (req, socket) => socket.send({'id': req['id'], 'ok': true, 'result': {}});
      await reload();
      expect(find.text('当前对话没有返回可选模型'), findsOneWidget);
      expect(find.text('Brand new'), findsOneWidget);
      host.onControl = (req, socket) => socket.send({
        'id': req['id'],
        'ok': false,
        'error': {'code': 'model-list-failed', 'message': 'offline'},
      });
      await reload();
      expect(find.text('未能刷新模型，已保留原列表'), findsOneWidget);
      expect(find.text('Brand new'), findsOneWidget);
      expect(host.requests.where((r) => r['op'] == 'model' || r['op'] == 'submit'), isEmpty);
    });
  });

  testWidgets('#3978 ACP groups survive the defaults cache and select the original id', (tester) async {
    await withSleepingChat(tester, 'grouped', (host, container) async {
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {
          ...host.attachView(feed: false),
          'capabilities': {
            'models': {
              'current': 'large',
              'options': [
                {'id': 'large', 'label': 'Shared', 'group': 'one', 'groupName': 'Primary'},
                {'id': 'custom:small', 'label': 'Shared', 'group': 'two', 'groupName': 'Backup'},
                {'id': 'other', 'label': 'Plain'},
              ],
            },
          },
        },
      });
      await container.read(agentChatProvider.notifier).wake();
      await pumpFrames(tester);
      final saved = container.read(agentChatDefaultsProvider(host.backend));
      final restored = AgentChatDefaults.fromJson(jsonDecode(jsonEncode(saved)));
      expect(restored.models.map((m) => (m.group, m.groupName)), [('one', 'Primary'), ('two', 'Backup'), (null, null)]);
      unawaited(showAgentModelSheet(tester.element(find.byType(AgentChatScreen))));
      await pumpFrames(tester);
      expect(find.textContaining('DSH acp 配置'), findsOneWidget);
      expect(find.text('Primary'), findsOneWidget);
      expect(find.text('Backup'), findsOneWidget);
      expect(find.text('Plain'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Backup')).dy,
        greaterThan(tester.getBottomLeft(find.byKey(const ValueKey('large'))).dy),
      );
      await tester.tap(find.byKey(const ValueKey('custom:small')));
      await pumpFrames(tester);
      expect(host.requests.singleWhere((r) => r['op'] == 'model')['model'], 'custom:small');
    }, backend: 'acp:dsh');
  });

  testWidgets('#4077 repeated model labels keep distinguishable slot IDs and select the requested slot', (tester) async {
    await withSleepingChat(tester, 'shared-model', (host, container) async {
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {
          ...host.attachView(feed: false),
          'capabilities': {
            'models': {
              'current': 'opus',
              'options': [
                {'id': 'opus', 'label': 'custom/shared'},
                {'id': 'sonnet', 'label': 'custom/shared'},
                {'id': 'haiku', 'label': 'custom/small'},
              ],
            },
          },
        },
      });
      await container.read(agentChatProvider.notifier).wake();
      await pumpFrames(tester);
      unawaited(showAgentModelSheet(tester.element(find.byType(AgentChatScreen))));
      await pumpFrames(tester);
      expect(find.text('opus · custom/shared'), findsOneWidget);
      expect(find.text('sonnet · custom/shared'), findsOneWidget);
      expect(find.text('custom/small'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('sonnet')));
      await pumpFrames(tester);
      expect(host.requests.singleWhere((req) => req['op'] == 'model')['model'], 'sonnet');
    });
  });

  testWidgets('#4495 a named Codex route stays distinguishable from a routing alias', (tester) async {
    await withSleepingChat(tester, 'codex-shared-model', (host, container) async {
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {
          ...host.attachView(feed: false),
          'capabilities': {
            'models': {
              'current': 'auto/chat',
              'options': [
                {'id': 'auto/chat', 'label': 'Chat'},
                {'id': '+direct/chat', 'label': 'Chat'},
              ],
            },
          },
        },
      });
      await container.read(agentChatProvider.notifier).wake();
      await pumpFrames(tester);
      unawaited(showAgentModelSheet(tester.element(find.byType(AgentChatScreen))));
      await pumpFrames(tester);
      expect(find.text('auto/chat · Chat'), findsOneWidget);
      expect(find.text('+direct/chat · Chat'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('+direct/chat')));
      await pumpFrames(tester);
      expect(host.requests.singleWhere((req) => req['op'] == 'model')['model'], '+direct/chat');
    }, backend: 'codex');
  });

  for (final transport in ['gateway', 'direct']) {
    testWidgets('#4046 Antigravity explains gateway options without replacing ACP models ($transport)', (tester) async {
      await withSleepingChat(
        tester,
        'agy-$transport',
        (host, container) async {
          host.onOpen = (req, socket) => socket.send({
            'id': req['id'],
            'ok': true,
            'result': {...host.attachView(feed: false), 'capabilities': selectable},
          });
          await container.read(agentChatProvider.notifier).wake();
          await pumpFrames(tester);
          unawaited(showAgentModelSheet(tester.element(find.byType(AgentChatScreen))));
          await pumpFrames(tester);
          expect(find.textContaining('模型由 Antigravity 提供'), transport == 'gateway' ? findsOneWidget : findsNothing);
          expect(find.textContaining('mapped/model'), transport == 'gateway' ? findsOneWidget : findsNothing);
          expect(find.text('Small'), findsOneWidget);
          expect(host.requests.where((req) => req['op'] == 'model' || req['op'] == 'channel-use'), isEmpty);
        },
        backend: 'acp:agy',
        activeChannel: AgentActiveChannelSummary.fromJson({
          'id': 'one', 'name': 'One', 'transport': transport, 'fallbackModel': 'mapped/model',
        }),
      );
    });
  }

  testWidgets('#4221 Pi channel without reported thinking levels explains the missing control', (tester) async {
    await withSleepingChat(tester, 'pi-basic', (host, container) async {
      const model = 'dsh-go-stepfun/basic';
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {
          ...host.attachView(feed: false),
          'capabilities': {
            'models': {
              'current': model,
              'options': [
                {'id': model, 'label': 'Basic'},
              ],
            },
          },
        },
      });
      await container.read(agentChatProvider.notifier).wake();
      await pumpFrames(tester);
      unawaited(showAgentModelSheet(tester.element(find.byType(AgentChatScreen))));
      await pumpFrames(tester);
      expect(find.textContaining('要用 Pi 自己的'), findsOneWidget);
      expect(find.textContaining('models.json'), findsOneWidget);
      expect(find.byType(SegmentedPill<String?>), findsNothing);
    }, backend: 'acp:pi');
  });

  for (final (channel, mixed) in [(true, false), (true, true), (false, false)]) {
    testWidgets('#4219 #4220 Pi uses explicit levels and reports channel-only models (channel=$channel mixed=$mixed)', (
      tester,
    ) async {
      await withSleepingChat(tester, 'pi-effort', (host, container) async {
        final controller = container.read(agentChatProvider.notifier);
        final model = channel ? 'dsh-go-stepfun/step-5' : 'stepfun/step-5';
        host.onOpen = (req, socket) => socket.send({
          'id': req['id'],
          'ok': true,
          'result': {
            ...host.attachView(feed: false),
            'capabilities': {
              'models': {
                'current': model,
                'options': [
                  {'id': model, 'label': 'Step 5'},
                  if (mixed) {'id': 'stepfun/step-5', 'label': 'Native'},
                ],
              },
              'effort': {
                'current': 'high',
                'levels': [
                  if (channel) {'id': 'default', 'label': 'Auto'},
                  {'id': 'high', 'label': 'High'},
                ],
              },
            },
          },
        });
        await controller.wake();
        await pumpFrames(tester);
        await controller.setEffort(null);
        expect(host.requests.where((req) => req['op'] == 'effort'), isEmpty);
        expect(container.read(agentChatProvider).effort, 'high');
        unawaited(showAgentModelSheet(tester.element(find.byType(AgentChatScreen))));
        await pumpFrames(tester);
        expect(find.textContaining('要用 Pi 自己的'), channel && !mixed ? findsOneWidget : findsNothing);
        expect(find.textContaining('models.json'), findsNothing);
        final pill = find.byType(SegmentedPill<String?>);
        if (channel) {
          final levels = tester.widget<SegmentedPill<String?>>(pill);
          expect(levels.segments.map((s) => s.value), ['default', 'high']);
          levels.onChanged!('default');
          await pumpFrames(tester);
          expect(host.requests.singleWhere((req) => req['op'] == 'effort')['effort'], 'default');
          expect(container.read(agentChatProvider).effort, 'default');
        } else {
          expect(pill, findsNothing);
        }
      }, backend: 'acp:pi');
    });
  }

  for (final backend in ['codex', 'acp:agy']) {
    testWidgets('#3852 $backend keeps asleep picks off new-chat defaults and applies them before submit', (
      tester,
    ) async {
      await withSleepingChat(tester, 'sleep-picks', (host, container) async {
        final ref = tester.element(find.byType(AgentChatScreen)) as WidgetRef;
        final defaults = agentChatDefaultsProvider(backend);
        await container.read(defaults.notifier).learn(const AgentSessionCapabilities());
        await container.read(defaults.notifier).pick(model: 'next-chat', effort: 'high');
        host.preview.addAll([
          {'type': 'model.changed', 'model': 'large', 'source': 'settings'},
          {'type': 'effort.changed', 'effort': 'low'},
        ]);
        await container.read(agentChatProvider.notifier).refreshSleeping();
        final kept = container.read(agentChatControlsProvider).view;
        expect((kept.model, kept.effort), ('large', 'low'));
        await pickAgentModel(ref, 'small');
        await pickAgentEffort(ref, 'focus');
        host.preview.add({'type': 'session.title', 'title': 'Another device'});
        await container.read(agentChatProvider.notifier).refreshSleeping();
        final asleep = container.read(agentChatControlsProvider).view;
        expect((asleep.asleep, asleep.model, asleep.effort), (true, 'small', 'focus'));
        expect((asleep.title, asleep.transcript.model, asleep.transcript.effort), ('Another device', 'large', 'low'));
        expect(host.requests.where((r) => r['op'] == 'open'), isEmpty);
        final saved = container.read(defaults);
        expect((saved.model, saved.effort), ('next-chat', 'high'));
        expect(await container.read(agentChatProvider.notifier).send('resume'), isTrue);
        final sent = host.requests.where((r) => const {'model', 'effort', 'submit'}.contains(r['op']));
        expect(sent.map((r) => r['op']), ['model', 'effort', 'submit']);
        expect(sent.first['model'], 'small');
        expect(sent.elementAt(1)['effort'], 'focus');
        expect(container.read(agentChatProvider).effort, 'focus');
      }, backend: backend);
    });
  }

  testWidgets('#3852 explicit effort reset survives wake and pending picks never leak to a new chat', (tester) async {
    await withSleepingChat(tester, 'sleep-reset', (host, container) async {
      final ref = tester.element(find.byType(AgentChatScreen)) as WidgetRef;
      final controller = container.read(agentChatProvider.notifier);
      await pickAgentEffort(ref, 'high');
      await pickAgentEffort(ref, null);
      await controller.wake();
      final reset = host.requests.singleWhere((r) => r['op'] == 'effort');
      expect(reset.containsKey('effort'), isTrue);
      expect(reset['effort'], isNull);
      expect(container.read(agentChatProvider).effort, isNull);
    });
    await withSleepingChat(tester, 'sleep-switch', (host, container) async {
      final ref = tester.element(find.byType(AgentChatScreen)) as WidgetRef;
      await pickAgentModel(ref, 'old-pick');
      await pickAgentEffort(ref, 'high');
      await container.read(agentChatProvider.notifier).newChat();
      final fresh = container.read(agentChatControlsProvider).view;
      expect((fresh.model, fresh.effort), (null, null));
    });
  });

  testWidgets('#3852 another client has resumed the chat and a newer effort pick wins during model switch', (
    tester,
  ) async {
    await withSleepingChat(tester, 'sleep-attach', (host, container) async {
      final ref = tester.element(find.byType(AgentChatScreen)) as WidgetRef;
      final controller = container.read(agentChatProvider.notifier);
      await pickAgentModel(ref, extended);
      await pickAgentEffort(ref, 'low');
      host.onAttach = null;
      late VoidCallback finish;
      host.onControl = (req, socket) => finish = () => socket.send({'id': req['id'], 'ok': true, 'result': switched});
      final waking = controller.wake();
      await pumpFrames(tester);
      await controller.setEffort('max');
      finish();
      await waking;
      expect(host.requests.where((r) => r['op'] == 'open'), isEmpty);
      expect(host.requests.singleWhere((r) => r['op'] == 'effort')['effort'], 'max');
      expect(container.read(agentChatProvider).effort, 'max');
    });
  });

  testWidgets('#3852 a rejected sleeping model does not submit to the old model', (tester) async {
    await withSleepingChat(tester, 'sleep-refusal', (host, container) async {
      final ref = tester.element(find.byType(AgentChatScreen)) as WidgetRef;
      await pickAgentModel(ref, 'removed');
      host.onControl = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {'kind': 'refused'},
      });
      expect(await container.read(agentChatProvider.notifier).send('only to selected model'), isFalse);
      expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
      expect(container.read(agentChatProvider).error, isNotEmpty);
    });
  });

  testWidgets('#4516 a sleeping Codex chat skips unsupported picks only on an explicit list', (tester) async {
    await withSleepingChat(tester, 'plain-effort', (host, container) async {
      final ref = tester.element(find.byType(AgentChatScreen)) as WidgetRef;
      await pickAgentModel(ref, 'plain');
      await pickAgentEffort(ref, 'high');
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {
          ...host.attachView(feed: false),
          'capabilities': {
            'models': {
              'options': [
                {'id': 'plain', 'efforts': []},
              ],
            },
          },
        },
      });
      expect(await container.read(agentChatProvider.notifier).send('go'), isTrue);
      expect(host.requests.where((r) => r['op'] == 'effort'), isEmpty);
      expect(host.requests.singleWhere((r) => r['op'] == 'model')['model'], 'plain');
    }, backend: 'codex');
  });

  testWidgets('#4516 Codex changes new-chat levels with the selected model and remembers an empty list', (
    tester,
  ) async {
    await withSleepingChat(tester, 'codex-levels', (host, container) async {
      final provider = agentChatDefaultsProvider('codex');
      final settings = container.read(provider.notifier);
      await pumpFrames(tester);
      await settings.learn(
        AgentSessionCapabilities.fromJson({
          'models': {
            'options': [
              for (final (id, levels) in [
                ('large', ['max', 'xhigh', 'ultra', 'persistent']),
                ('small', ['low']),
                ('plain', <String>[]),
              ])
                {
                  'id': id,
                  'efforts': [
                    for (final level in levels) {'id': level},
                  ],
                },
            ],
          },
        }),
      );
      await settings.pick(model: 'large', effort: 'max');
      final current = container.read(provider);
      expect(current.effort, 'max');
      expect(current.efforts.map((e) => effortLabel(e.id)).toSet(), hasLength(4));
      expect(AgentChatDefaults.fromJson(current.toJson()).models.last.efforts, isEmpty);
      await settings.pick(model: 'small');
      expect(container.read(provider).efforts.single.id, 'low');
      expect(container.read(provider).effort, isNull);
      await settings.pick(model: 'plain');
      expect(container.read(provider).efforts, isEmpty);
      expect(host.requests.where((r) => r['op'] == 'open'), isEmpty);
    }, backend: 'codex');
  });

  testWidgets('#4301 switching Claude models refreshes effort levels and clears them for a plain model', (
    tester,
  ) async {
    await withSleepingChat(tester, 'pc-claude-levels', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      host.onControl = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': req['model'] == extended
            ? switched
            : {
                'kind': 'switched',
                'effort': {'current': null, 'levels': []},
              },
      });
      await controller.setModel(extended);
      final view = container.read(agentChatProvider);
      expect((view.model, view.effort), (extended, 'low'));
      expect(view.capabilities.efforts.map((level) => level.id), ['low', 'max']);
      expect(view.capabilities.permissions, isTrue);
      await controller.setModel('plain');
      final plain = container.read(agentChatProvider);
      expect((plain.model, plain.effort), ('plain', null));
      expect(plain.capabilities.efforts, isEmpty);
      expect(host.requests.where((req) => req['op'] == 'capabilities'), isEmpty);
    });
  });

  testWidgets('#4301 delayed Claude switch refreshes the levels but preserves newer effort picks', (tester) async {
    await withSleepingChat(tester, 'pc-claude-late', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      late VoidCallback finish;
      host.onControl = (req, socket) => finish = () => socket.send({'id': req['id'], 'ok': true, 'result': switched});
      final switching = controller.setModel(extended);
      await pumpFrames(tester);
      await controller.setEffort('max');
      finish();
      await switching;
      final view = container.read(agentChatProvider);
      expect((view.model, view.effort), (extended, 'max'));
      expect(view.capabilities.efforts.map((level) => level.id), ['low', 'max']);
    });
  });

  testWidgets('#4301 a new chat applies its saved effort against the switched model before submitting', (tester) async {
    await withSleepingChat(tester, 'pc-claude-first', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.newChat();
      await (await SharedPreferences.getInstance()).setString(
        'agent_defaults.ssh.pc-claude-first.claude',
        jsonEncode({'learned': true, 'model': extended, 'effort': 'max'}),
      );
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {
          ...host.attachView(feed: false),
          'capabilities': {
            'models': {
              'current': 'plain',
              'options': [
                {'id': 'plain', 'label': 'Plain'},
                {'id': extended, 'label': 'Flash'},
              ],
            },
          },
        },
      });
      host.onControl = (req, socket) => socket.send({'id': req['id'], 'ok': true, 'result': switched});
      expect(await controller.send('first message'), isTrue);
      final sent = host.requests.where((r) => const {'model', 'effort', 'submit'}.contains(r['op']));
      expect(sent.map((r) => r['op']), ['model', 'effort', 'submit']);
      expect(sent.first['model'], extended);
      expect(sent.elementAt(1)['effort'], 'max');
      expect(container.read(agentChatProvider).effort, 'max');
    });
  });

  testWidgets('#4301 a late switch response cannot undo a newer model pick', (tester) async {
    await withSleepingChat(tester, 'pc-claude-new-pick', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      late VoidCallback finish;
      host.onControl = (req, socket) => finish = () => socket.send({'id': req['id'], 'ok': true, 'result': switched});
      final switching = controller.setModel(extended);
      await pumpFrames(tester);
      host.onControl = null;
      await controller.setModel('plain');
      finish();
      await switching;
      final view = container.read(agentChatProvider);
      expect((view.model, view.effort), ('plain', null));
      expect(view.capabilities.efforts, isEmpty);
    });
  });

  testWidgets('late new-chat defaults do not apply effort to another conversation', (tester) async {
    await withSleepingChat(tester, 'pc-late-model', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.newChat();
      await (await SharedPreferences.getInstance()).setString(
        'agent_defaults.ssh.pc-late-model.claude',
        jsonEncode({'learned': true, 'model': 'small', 'effort': 'focus'}),
      );
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {...host.attachView(feed: false), 'capabilities': selectable},
      });
      late VoidCallback finish;
      host.onControl = (req, socket) => finish = () => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {'kind': 'switched'},
      });
      final sending = controller.send('original');
      await pumpFrames(tester);
      await switchToNext(host, controller);
      finish();
      expect(await sending, isFalse);
      expect(host.requests.where((req) => req['op'] == 'effort' || req['op'] == 'submit'), isEmpty);
      expect(container.read(agentChatProvider).session?.key, 'claude/next');
    });
  });

  testWidgets('refusing the requested model returns the first message to the composer', (tester) async {
    await withSleepingChat(tester, 'pc-model-refusal', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.newChat();
      await (await SharedPreferences.getInstance()).setString(
        'agent_defaults.ssh.pc-model-refusal.claude',
        jsonEncode({'learned': true, 'model': 'small'}),
      );
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {...host.attachView(feed: false), 'capabilities': selectable},
      });
      host.onControl = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {'kind': 'refused'},
      });
      final sent = await controller.send('only on the selected model');
      expect(host.requests.where((r) => r['op'] == 'model'), hasLength(1));
      expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
      expect(container.read(agentChatProvider).error, isNotEmpty);
      expect(container.read(agentChatProvider).model, 'large');
      expect(sent, isFalse);
    });
  });

  for (final exit in ['SIGSEGV', 'code 139', 'code 1']) {
    testWidgets('app-server exit $exit keeps the unsent draft and original reason', (tester) async {
      await withSleepingChat(tester, 'pc-exit', (host, container) async {
        final controller = container.read(agentChatProvider.notifier);
        await controller.newChat();
        final crash = exit != 'code 1';
        final failure = 'codex app-server exited ($exit)';
        final reason = crash ? 'bubblewrap was not found. $failure' : failure;
        host.onOpen = (req, socket) => socket.send({
          'id': req['id'],
          'ok': false,
          'error': {'code': 'failed', 'message': reason},
        });
        expect(await controller.send('first question'), isFalse);
        await pumpFrames(tester);
        expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
        final banner = tester.widget<ErrorBanner>(find.byType(ErrorBanner));
        if (crash) {
          expect(banner.details, reason);
          expect(banner.message, contains('SIGSEGV'));
          expect(banner.message, contains('139'));
          await tester.tap(find.text(banner.message));
          await pumpFrames(tester);
          expect(find.textContaining(failure, findRichText: true), findsWidgets);
        } else {
          expect(banner.details, isNull);
          expect(banner.message, reason);
        }
      }, backend: 'codex');
    });
  }

  for (final code in ['bad-request', 'submission-unknown']) {
    testWidgets('a submit error $code distinguishes rejection from unknown delivery', (tester) async {
      await withSleepingChat(tester, 'pc-$code', (host, container) async {
        final controller = container.read(agentChatProvider.notifier);
        await controller.wake();
        host.onSubmit = (req, socket) => socket.send({
          'id': req['id'],
          'ok': false,
          'error': {'code': code, 'message': 'input error'},
        });
        expect(await controller.send('test input'), code == 'submission-unknown');
        expect(container.read(agentChatProvider).pending, isNull);
        expect(container.read(agentChatProvider).error, isNotEmpty);
        controller.dismissError();
        expect(container.read(agentChatProvider).error, isNull);
        expect(host.requests.where((r) => r['op'] == 'submit'), hasLength(1));
      });
    });
  }

  for (final queued in [false, true]) {
    testWidgets('a late submit reply cannot displace the next message (queued: $queued)', (tester) async {
      await withSleepingChat(tester, 'pc-recorded-$queued', (host, container) async {
        final controller = container.read(agentChatProvider.notifier);
        await controller.wake();
        late VoidCallback lateReply;
        host.onSubmit = (req, socket) {
          final id = (req['input'] as Map)['clientMessageId'];
          final input = {'id': id, 'text': 'first'};
          socket.send({
            'op': 'events',
            'key': host.key,
            'events': [
              if (queued)
                {
                  'type': 'pending.changed',
                  'items': [input],
                }
              else
                {'type': 'user.message', ...input},
            ],
          });
          lateReply = () => socket.send({
            'id': req['id'],
            'ok': false,
            'error': {'code': 'submission-unknown', 'message': 'late reply'},
          });
        };
        final first = controller.send('first');
        await pumpFrames(tester);
        expect(container.read(agentChatProvider).pending, isNull);
        host.onSubmit = null;
        expect(await controller.send('second'), isTrue);
        lateReply();
        expect(await first, isTrue);
        expect(container.read(agentChatProvider).pending?.text, 'second');
        expect(container.read(agentChatProvider).error, isNull);
        expect(host.requests.where((r) => r['op'] == 'submit'), hasLength(2));
      });
    });
  }

  testWidgets('two same-tick sends cannot race past the pending message', (tester) async {
    await withSleepingChat(tester, 'pc-double-send', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      final first = controller.send('first');
      final second = controller.send('second');
      expect(await Future.wait([first, second]), [true, false]);
      expect(host.requests.where((req) => req['op'] == 'submit'), hasLength(1));
      expect(container.read(agentChatProvider).pending?.text, 'first');
    });
  });

  testWidgets('restoring the desktop reads phone updates without waking a sleeping conversation', (tester) async {
    final window = DesktopWindow.instance;
    final oldDesktop = debugDesktop;
    debugDesktop = true;
    addTearDown(() {
      debugDesktop = oldDesktop;
      window.debugReset();
    });
    await withSleepingChat(tester, 'pc-restore', (host, container) async {
      AgentChatView view() => container.read(agentChatProvider);
      expect(view().asleep, isTrue);
      window.onWindowEvent('hide');
      host.preview.add({'type': 'session.title', 'title': 'Continued from phone'});
      await pumpFrames(tester);
      expect(host.requests.where((r) => r['op'] == 'preview'), hasLength(1));
      window.onWindowEvent('show');
      window.onWindowEvent('focus');
      await pumpFrames(tester);
      expect(view().transcript.title, 'Continued from phone');
      expect(view().asleep, isTrue);
      expect(host.requests.where((r) => r['op'] == 'preview'), hasLength(2));
      expect(host.requests.where((r) => r['op'] == 'open' || r['op'] == 'submit'), isEmpty);
      await container.read(agentChatProvider.notifier).wake();
      window.onWindowEvent('minimize');
      window.onWindowEvent('restore');
      await pumpFrames(tester);
      expect(host.requests.where((r) => r['op'] == 'preview'), hasLength(2));
    });
  });

  for (final readable in [false, true]) {
    testWidgets('explicitly reopening an empty restored ACP chat with disk preview=$readable (#4118)', (tester) async {
      await withSleepingChat(tester, 'pc-acp-$readable', (host, container) async {
        final controller = container.read(agentChatProvider.notifier);
        expect(container.read(agentChatProvider).asleep, isTrue);
        expect(host.requests.where((r) => r['op'] == 'open'), isEmpty);
        if (readable) host.preview.add({'type': 'session.title', 'title': 'On disk'});
        await controller.resume(const AgentSessionSummary(id: 's-recover', title: 'Recover', cwd: '/work'));
        await pumpFrames(tester);
        final view = container.read(agentChatProvider);
        expect(view.transcript.title, readable ? 'On disk' : 'Recovered log');
        expect(view.asleep, readable);
        final opened = host.requests.where((r) => r['op'] == 'open');
        if (readable) {
          expect(opened, isEmpty);
        } else {
          expect(opened.single['target'], {'kind': 'resume', 'sessionId': 's-recover', 'cwd': '/work'});
        }
        expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
      }, backend: 'acp:agy');
    });
  }

  testWidgets('a cold restore keeps the sleeping session and can wake it without submitting', (tester) async {
    await withSleepingChat(tester, 'pc-recover', (host, container) async {
      AgentChatView view() => container.read(agentChatProvider);
      expect(view().sessionId, 's-recover');
      expect(view().asleep, isTrue);
      expect(host.requests.where((r) => r['op'] == 'preview'), hasLength(1));
      expect(host.requests.where((r) => r['op'] == 'open'), isEmpty);
      await tester.tap(find.text('唤醒对话'));
      await pumpFrames(tester);
      expect(host.requests.singleWhere((r) => r['op'] == 'open')['target'], {
        'kind': 'resume',
        'sessionId': 's-recover',
        'cwd': '/work',
      });
      expect(view().transcript.title, 'Recovered log');
      expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
      expect(find.text('唤醒对话'), findsNothing);
    });
  });

  testWidgets('#3941 a cached ACP menu can read a new host catalog before sending a message', (tester) async {
    await withSleepingChat(tester, 'acp-cache', (host, container) async {
      final chat = container.read(agentChatProvider.notifier);
      await chat.newChat();
      final defaults = container.read(agentChatDefaultsProvider(host.backend).notifier);
      await defaults.learn(
        const AgentSessionCapabilities(
          models: [AgentOption(id: 'old-default', label: 'Old default')],
        ),
      );
      await defaults.pick(model: 'old-default');
      await pumpFrames(tester);
      await tester.tap(find.byType(AgentModelChip));
      await pumpFrames(tester);
      expect(find.byKey(const ValueKey('old-default')), findsOneWidget);
      expect(host.requests.where((r) => r['op'] == 'open'), isEmpty);
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {...host.attachView(feed: false), 'capabilities': selectable},
      });
      const read = '启动空对话并读取模型';
      await tester.tap(find.text(read));
      await pumpFrames(tester);
      expect(host.requests.singleWhere((r) => r['op'] == 'open')['target'], {'kind': 'create'});
      expect(find.byKey(const ValueKey('old-default')), findsNothing);
      expect(find.byKey(const ValueKey('small')), findsOneWidget);
      expect(find.text(read), findsNothing);
      expect(host.requests.where((r) => r['op'] == 'model' || r['op'] == 'submit'), isEmpty);
    }, backend: 'acp:dsh');
  });

  testWidgets('#4395 host menu offers first picks without starting a chat or copying current values', (tester) async {
    await withSleepingChat(tester, 'pc-from-host', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.newChat();
      await pumpFrames(tester);
      expect(host.requests.where((r) => r['op'] == 'model-menu'), isEmpty);
      host.onMenu = (request, socket) {
        expect(request['backend'], host.backend);
        socket.send({'id': request['id'], 'ok': true, 'result': selectable});
      };
      await tester.tap(find.byType(AgentModelChip));
      await pumpFrames(tester);
      expect(find.byKey(const ValueKey('small')), findsOneWidget);
      expect(host.requests.where((r) => r['op'] == 'model-menu'), hasLength(1));
      final defaults = agentChatDefaultsProvider(host.backend);
      expect(container.read(defaults).model, isNull);
      expect(container.read(defaults).effort, isNull);
      await tester.tap(find.byKey(const ValueKey('small')));
      await pumpFrames(tester);
      expect(container.read(defaults).model, 'small');
      expect(container.read(defaults).learned, isFalse);
      expect(host.requests.where((r) => ['open', 'submit', 'model'].contains(r['op'])), isEmpty);
    });
  });

  testWidgets('#4395 a late host menu cannot replace a resumed conversation', (tester) async {
    await withSleepingChat(tester, 'pc-menu-late', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.newChat();
      await pumpFrames(tester);
      late VoidCallback complete;
      host.onMenu = (request, socket) {
        complete = () => socket.send({
          'id': request['id'],
          'ok': true,
          'result': {
            'models': {
              'options': [
                {'id': 'late', 'label': 'Late'},
              ],
            },
          },
        });
      };
      await tester.tap(find.byType(AgentModelChip));
      await pumpFrames(tester);
      await switchToNext(host, controller);
      await pumpFrames(tester);
      complete();
      await pumpFrames(tester);
      expect(find.byKey(const ValueKey('small')), findsOneWidget);
      expect(find.byKey(const ValueKey('late')), findsNothing);
      expect(container.read(agentChatDefaultsProvider(host.backend)).models.map((m) => m.id), ['large', 'small']);
    });
  });

  testWidgets('#4395 starts only on request, preserves the draft and picks models for this session', (tester) async {
    await withSleepingChat(tester, 'pc-models', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      final chat = tester.element(find.byType(AgentChatScreen));
      const start = '启动空对话并读取模型';
      unawaited(showAgentModelSheet(chat));
      await pumpFrames(tester);
      expect(find.text(start), findsNothing); // sleeping conversation
      Navigator.of(chat).pop();
      await pumpFrames(tester);

      final image = DraftAttachment(name: 'draft.png', bytes: tinyPng, mediaType: 'image/png');
      const prefix = 'agent:ssh.pc-models:claude:';
      container.read(draftStoreProvider.notifier).save('${prefix}new', 'not sent yet', [image]);
      await controller.newChat();
      await pumpFrames(tester);
      await tester.tap(find.byType(AgentModelChip));
      await pumpFrames(tester);
      expect(host.requests.where((r) => r['op'] == 'open'), isEmpty);

      late VoidCallback finish;
      host.onOpen = (req, socket) => finish = () => socket.send({
        'id': req['id'],
        'ok': true,
        'result': {...host.attachView(feed: false), 'capabilities': selectable},
      });
      await tester.tap(find.text(start));
      await pumpFrames(tester);
      expect(container.read(agentChatProvider).opening, isTrue);
      expect(find.text(start), findsNothing);
      finish();
      await pumpFrames(tester);
      expect(host.requests.singleWhere((r) => r['op'] == 'open')['target'], {'kind': 'create'});
      await tester.tap(find.byKey(const ValueKey('small')));
      await pumpFrames(tester);
      await tester.tap(find.text('Focused').first);
      await pumpFrames(tester, 10);
      final view = container.read(agentChatProvider);
      expect((view.model, view.effort), ('small', 'focus'));
      expect(host.requests.singleWhere((r) => r['op'] == 'model')['key'], host.key);
      expect(host.requests.singleWhere((r) => r['op'] == 'effort')['key'], host.key);
      final defaults = container.read(agentChatDefaultsProvider('claude'));
      expect((defaults.learned, defaults.model, defaults.effort), (true, null, null));
      final drafts = container.read(draftStoreProvider).drafts;
      expect(drafts['${prefix}new'], isNull);
      expect(drafts['$prefix${host.key}']?.text, 'not sent yet');
      expect(drafts['$prefix${host.key}']?.attachments.single, image);
      expect(tester.widget<EditableText>(find.byType(EditableText).last).controller.text, 'not sent yet');
      await controller.newChat();
      await pumpFrames(tester);
      unawaited(showAgentModelSheet(chat));
      await pumpFrames(tester);
      expect(find.byKey(const ValueKey('small')), findsOneWidget); // learned defaults
      expect(find.text(start), findsOneWidget); // no automatic session for a cached menu
      expect(host.requests.where((r) => r['op'] == 'open'), hasLength(1));
      expect(host.requests.where((r) => r['op'] == 'submit' || r['op'] == 'put-file'), isEmpty);
    });
  });

  test('#4623 quota labels keep the pool and localize the window', () {
    expect(agentRateWindowLabel(appL10n, 'Pool · 5h'), 'Pool · ${appL10n.agentControlWindowFiveHour}');
    expect(agentRateWindowLabel(appL10n, 'Pool · weekly'), 'Pool · ${appL10n.agentControlWindowWeekly}');
    expect(agentRateWindowLabel(appL10n, '5h'), appL10n.agentControlWindowFiveHour);
    expect(agentRateWindowLabel(appL10n, 'other'), 'other');
  });

  testWidgets('#4550 a missing work directory keeps the saved conversation and offers retry', (tester) async {
    await withSleepingChat(tester, 'cwd-gone', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      final id = container.read(agentChatProvider).saved!.sessionId;
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': false,
        'error': {'code': 'cwd-unavailable', 'message': 'ENOENT'},
      });
      await controller.wake();
      await pumpFrames(tester);
      final failed = container.read(agentChatProvider);
      expect(failed.saved?.sessionId, id);
      expect(failed.error, appL10n.agentOpenCwdMissing);
      expect(failed.retryable, isTrue);
      expect(find.text(appL10n.agentOpenCwdMissing), findsWidgets);
      host.onOpen = (req, socket) => socket.send({'id': req['id'], 'ok': true, 'result': host.attachView(feed: false)});
      await controller.retry();
      await pumpFrames(tester);
      expect(container.read(agentChatProvider).error, isNull);
      expect(container.read(agentChatProvider).session, isNotNull);
    });
  });

  testWidgets('#4395 reports startup failure and discards a late empty session after switching chats', (tester) async {
    await withSleepingChat(tester, 'pc-model-retry', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.newChat();
      await pumpFrames(tester);
      unawaited(showAgentModelSheet(tester.element(find.byType(AgentChatScreen))));
      await pumpFrames(tester);
      host.onOpen = (req, socket) => socket.send({
        'id': req['id'],
        'ok': false,
        'error': {'code': 'too-many-sessions', 'message': 'full'},
      });
      const start = '启动空对话并读取模型';
      await tester.tap(find.text(start));
      await pumpFrames(tester);
      final failed = container.read(agentChatProvider);
      expect(failed.opening, isFalse);
      expect(failed.error, isNotEmpty);
      expect(find.text(failed.error!), findsWidgets);

      late VoidCallback reply;
      host.onOpen = (req, socket) =>
          reply = () => socket.send({'id': req['id'], 'ok': true, 'result': host.attachView(feed: false)});
      await tester.tap(find.text(start));
      await pumpFrames(tester);
      await controller.newChat();
      reply();
      await pumpFrames(tester);
      expect(container.read(agentChatProvider).session, isNull);
      expect(container.read(agentChatProvider).error, isNull);
      expect(host.requests.singleWhere((r) => r['op'] == 'close')['key'], host.key);
      expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
    });
  });

  const cardSource =
      '```dsh-ui\n{"type":"options","id":"plan","title":"选一个方案","options":[{"label":"方案 A"},{"label":"方案 B"}]}\n```';
  const cardMessage = {
    'type': 'assistant.message',
    'seq': 1,
    'canonical': true,
    'blocks': [
      {'type': 'text', 'text': cardSource},
    ],
  };

  for (final backend in ['acp:agy', 'claude']) {
    testWidgets('#3836 the active $backend card answers once without consuming the draft', (tester) async {
      await withSleepingChat(tester, 'pc-card', (host, container) async {
        host.legacyEvents.add(cardMessage);
        await container.read(agentChatProvider.notifier).wake();
        await pumpFrames(tester);
        final editor = find.byType(EditableText).last;
        await tester.enterText(editor, '下一条消息');
        await pumpFrames(tester);
        expect(find.byType(DshUiCard), findsOneWidget);
        final card = tester.element(find.byType(DshUiCard));
        expect(DshUiScope.forApp(card), isNull, reason: 'external sessions are not DSH web app sessions');
        await tester.ensureVisible(find.text('方案 B'));
        await tester.tap(find.text('方案 B'));
        await pumpFrames(tester);
        final submits = host.requests.where((r) => r['op'] == 'submit');
        expect(submits, hasLength(1));
        expect(submits.single['key'], host.key);
        final reply = (submits.single['input'] as Map)['text'] as String;
        expect(parseDshUiReply(reply)?.chipLabel, contains('方案 B'));
        expect(find.byType(DshUiReplyChip), findsOneWidget);
        expect(find.textContaining('[dsh-ui reply]'), findsNothing);
        expect(tester.widget<EditableText>(editor).controller.text, '下一条消息');
        await tester.tap(find.text('方案 A'), warnIfMissed: false);
        await pumpFrames(tester);
        expect(submits, hasLength(1));
      }, backend: backend);
    });
  }

  for (final change in ['answered', 'replaced', 'unchanged']) {
    testWidgets('#3836 a card rechecks the history returned by reattach ($change)', (tester) async {
      await withSleepingChat(tester, 'pc-card-reattach', (host, container) async {
        host.legacyEvents.add(cardMessage);
        await container.read(agentChatProvider.notifier).wake();
        await pumpFrames(tester);
        final editor = find.byType(EditableText).last;
        await tester.enterText(editor, 'keep this draft');
        await host.lastSocket!.close();
        await pumpFrames(tester);
        expect(container.read(agentChatProvider).connected, isFalse);
        host.onAttach = null;
        if (change == 'answered') {
          host.appendEvent({'type': 'user.message', 'id': 'phone', 'text': 'answered elsewhere'});
        }
        if (change == 'replaced') {
          host.legacyEvents.last = {
            ...cardMessage,
            'blocks': [
              {'type': 'text', 'text': cardSource.replaceFirst('方案 B', '方案 C')},
            ],
          };
        }
        await tester.ensureVisible(find.text('方案 B'));
        await tester.tap(find.text('方案 B'));
        await pumpFrames(tester);
        expect(container.read(agentChatProvider).connected, isTrue);
        expect(host.requests.where((r) => r['op'] == 'submit'), hasLength(change == 'unchanged' ? 1 : 0));
        expect(tester.widget<EditableText>(editor).controller.text, 'keep this draft');
      });
    });
  }

  testWidgets('#3836 a refused card waits for a fresh tap after waking the same session', (tester) async {
    await withSleepingChat(tester, 'pc-card-sleep', (host, container) async {
      host.legacyEvents.add({
        ...cardMessage,
        'blocks': [
          {'type': 'text', 'text': cardSource.replaceFirst('"id":"plan"', '"id":"plan","multi":true')},
        ],
      });
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      await pumpFrames(tester);
      final opens = host.requests.where((r) => r['op'] == 'open');
      final submissions = host.requests.where((r) => r['op'] == 'submit');
      host.onSubmit = (req, socket) => socket.send({
        'id': req['id'],
        'ok': false,
        'error': {'code': 'not-live', 'message': 'closed'},
      });
      await tester.ensureVisible(find.text('方案 B'));
      await tester.tap(find.text('方案 B'));
      await pumpFrames(tester);
      final send = find.descendant(of: find.byType(DshUiCard), matching: find.text('发送'));
      await tester.ensureVisible(send);
      await tester.tap(send);
      await pumpFrames(tester);
      expect(submissions, hasLength(1));
      expect(opens, hasLength(1));
      expect(container.read(agentChatProvider).asleep, isTrue);
      expect(container.read(agentChatProvider).pending, isNull);
      host.onSubmit = null;
      await controller.wake();
      await pumpFrames(tester);
      await tester.ensureVisible(send);
      await tester.tap(send);
      await pumpFrames(tester);
      expect(submissions, hasLength(2));
      expect(opens, hasLength(2));
      expect((submissions.last['input'] as Map)['text'], contains('方案 B'));
    });
  });

  testWidgets('#3836 a form that returns after a switch cannot answer in a new conversation', (tester) async {
    await withSleepingChat(tester, 'pc-late-card', (host, container) async {
      host.legacyEvents.add(cardMessage);
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      await pumpFrames(tester);
      final reply = DshUiScope.maybeOf(tester.element(find.byType(DshUiCard)))!.onReply!;
      await controller.newChat();
      expect(await reply('[dsh-ui reply] 选一个方案\n选择：方案 B'), isFalse);
      expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
    });
  });

  testWidgets('#3836 a subagent lane remains read-only', (tester) async {
    usePhoneView(tester);
    await tester.pumpWidget(
      testApp(
        const Scaffold(
          body: AgentChatList(
            items: [AssistantChatItem(id: 'a1', text: cardSource, reasoning: '')],
            turns: [],
            running: false,
            readOnly: true,
            sessionId: 'ext:claude:lane',
          ),
        ),
      ),
    );
    await pumpFrames(tester);
    expect(DshUiScope.maybeOf(tester.element(find.byType(DshUiCard))), isNull);
  });

  testWidgets('an accepted external message dismisses the on-screen keyboard', (tester) async {
    await withSleepingChat(tester, 'pc-soft-keyboard', (host, container) async {
      await container.read(agentChatProvider.notifier).wake();
      tester.view.viewInsets = const FakeViewPadding(bottom: 530);
      addTearDown(tester.view.resetViewInsets);
      await pumpFrames(tester);
      final editor = find.byType(EditableText).last;
      await tester.enterText(editor, 'send this');
      await pumpFrames(tester);
      expect(tester.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
      await tester.tap(find.byIcon(AppIcons.send));
      await pumpFrames(tester);
      expect(host.requests.where((request) => request['op'] == 'submit'), hasLength(1));
      expect(tester.widget<EditableText>(editor).focusNode.hasFocus, isFalse);
    });
  });

  testWidgets('a rejected submit cannot add an earlier quote to the next message', (tester) async {
    await withSleepingChat(tester, 'pc-quoted', (host, container) async {
      await container.read(agentChatProvider.notifier).wake();
      await pumpFrames(tester);
      const key = 'agent:ssh.pc-quoted:claude:claude/s-recover';
      container.read(composerQuoteProvider.notifier).set(key, 'old quote');
      late VoidCallback reject;
      host.onSubmit = (req, socket) {
        reject = () => socket.send({
          'id': req['id'],
          'ok': false,
          'error': {'code': 'bad-request', 'message': 'input error'},
        });
      };
      final editor = find.byType(EditableText).last;
      await tester.enterText(editor, 'first message');
      await pumpFrames(tester);
      await tester.tap(find.byIcon(AppIcons.send));
      await pumpFrames(tester);
      expect(container.read(composerQuoteProvider)[key], isNull);
      await tester.enterText(editor, 'next message');
      reject();
      await pumpFrames(tester);
      expect(tester.widget<EditableText>(editor).controller.text, 'next message');
      expect(container.read(composerQuoteProvider)[key], isNull);
    });
  });

  for (final edit in [false, true]) {
    testWidgets('a rejected typed answer restores only an empty composer (new draft: $edit)', (tester) async {
      await withSleepingChat(tester, 'pc-answer-$edit', (host, container) async {
        host.legacyEvents.add({
          'type': 'question.request',
          'request': {
            'requestId': 'q1',
            'questions': [
              {'question': 'Which branch?'},
            ],
          },
        });
        await container.read(agentChatProvider.notifier).wake();
        await pumpFrames(tester);
        expect(container.read(agentChatProvider).questions.single.eventId, 'q1');
        late VoidCallback reject;
        host.onControl = (req, socket) {
          reject = () => socket.send({
            'id': req['id'],
            'ok': false,
            'error': {'code': 'bad-request', 'message': 'answer refused'},
          });
        };
        final editor = find.byType(EditableText).last;
        await tester.enterText(editor, 'feature/first');
        await pumpFrames(tester);
        await tester.tap(find.byIcon(AppIcons.send));
        await pumpFrames(tester);
        expect(host.requests.singleWhere((r) => r['op'] == 'question')['requestId'], 'q1');
        if (edit) await tester.enterText(editor, 'new draft');
        reject();
        await pumpFrames(tester);
        expect(tester.widget<EditableText>(editor).controller.text, edit ? 'new draft' : 'feature/first');
        expect(container.read(agentChatProvider).error, isNotEmpty);
        expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
      });
    });
  }

  testWidgets('switching chats during attach keeps the draft in its own chat without waking it', (tester) async {
    await withSleepingChat(tester, 'pc-switch', (host, container) async {
      final closed = host.onAttach!;
      late VoidCallback reply;
      host.onAttach = (req, socket) => reply = () => closed(req, socket);
      await tester.enterText(find.byType(EditableText).last, 'for the original chat');
      await pumpFrames(tester);
      await tester.tap(find.byIcon(AppIcons.send));
      await pumpFrames(tester);
      expect(container.read(agentChatProvider).pending, isNotNull);
      await container.read(agentChatProvider.notifier).newChat();
      reply();
      await pumpFrames(tester);
      expect(host.requests.where((r) => r['op'] == 'open' || r['op'] == 'submit'), isEmpty);
      expect(tester.widget<EditableText>(find.byType(EditableText).last).controller.text, isEmpty);
      final drafts = container.read(draftStoreProvider).drafts;
      expect(drafts['agent:ssh.pc-switch:claude:claude/s-recover']?.text, 'for the original chat');
    });
  });

  testWidgets('a late image error stays out of the next chat', (tester) async {
    await withSleepingChat(tester, 'pc-image-switch', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      // This host has no image support. Switch after the optimistic bubble,
      // before the async image check delivers its error.
      final sub = container.listen(agentChatProvider, (previous, next) {
        if (previous?.pending == null && next.pending != null) scheduleMicrotask(controller.newChat);
      });
      final sent = await controller.send(
        'image for A',
        images: [DraftAttachment(name: 'a.png', bytes: Uint8List(1), mediaType: 'image/png')],
      );
      sub.close();
      await pumpFrames(tester);
      expect(sent, isFalse);
      expect(container.read(agentChatProvider).sessionId, isNull);
      expect(container.read(agentChatProvider).error, isNull);
      expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
    });
  });

  testWidgets('interrupt and send never submits to a chat opened while cancellation was pending', (tester) async {
    await withSleepingChat(tester, 'pc-interrupt-switch', (host, container) async {
      host.status = 'running';
      host.legacyEvents.add({'type': 'session.status', 'status': 'running'});
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      expect(container.read(agentChatProvider).running, isTrue);
      final result = controller.interruptAndSend('only for A');
      await tester.pump();
      expect(host.cancelTargets, hasLength(1));
      await controller.newChat();
      await tester.pump(const Duration(seconds: 9));
      expect(await result, isFalse);
      expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
      expect(container.read(agentChatProvider).sessionId, isNull);
    });
  });

  testWidgets('a stale cancellation error cannot end or mark the next chat', (tester) async {
    await withSleepingChat(tester, 'pc-cancel-switch', (host, container) async {
      final controller = container.read(agentChatProvider.notifier);
      await controller.wake();
      late VoidCallback reject;
      host.onCancel = (req, socket) {
        reject = () => socket.send({
          'id': req['id'],
          'ok': false,
          'error': {'code': 'not-live', 'message': 'closed'},
        });
      };
      final stopping = controller.stop();
      await tester.pump();
      await controller.newChat();
      reject();
      await stopping;
      expect(container.read(agentChatProvider).error, isNull);
    });
  });

  testWidgets('slow history times out once and retries only on request', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final host = _FakeFeedHost(supportsLinks: false);
    final client = host.client();

    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(const HostRef.ssh('pc-timeout'))),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('claude')),
        agentTranscriptCacheProvider.overrideWithValue(_memoryCache()),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-timeout'),
          ),
        ),
      ],
    );

    final sub = container.listen(agentChatProvider, (_, _) {});

    await tester.pump();
    host.onAttach = (req, s) {};
    final controller = container.read(agentChatProvider.notifier);
    final open = controller.resume(const AgentSessionSummary(id: 's1', title: 'Session', cwd: '/work'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 91));
    await open;
    final timedOut = container.read(agentChatProvider);
    expect(timedOut.retryable, isTrue);
    expect(timedOut.error, isNotEmpty);
    expect(timedOut.opening, isFalse);
    await tester.pump(const Duration(seconds: 32));
    expect(host.requests.where((r) => r['op'] == 'attach'), hasLength(1));
    host.onAttach = null;
    await controller.retry();
    expect(container.read(agentChatProvider).session?.key, host.key);
    expect(host.requests.where((r) => r['op'] == 'attach'), hasLength(2));
    expect(host.requests.where((r) => r['op'] == 'submit' || r['op'] == 'open'), isEmpty);
    sub.close();
    container.dispose();
    await client.close();
  });

  for (final explicit in [true, false]) {
    testWidgets('#4009 reattach settles a lost end only for an explicit idle snapshot ($explicit)', (tester) async {
      await withSleepingChat(tester, 'pc-ended-$explicit', (host, container) async {
        host
          ..status = 'running'
          ..activeTurn = {'turn': 1, 'turnToken': 7}
          ..appendEvent({'type': 'turn.start', 'turn': 1})
          ..appendEvent({
            'type': 'assistant.delta',
            'attemptId': 'stream',
            'delta': {'kind': 'text', 'text': 'partial'},
          });
        final controller = container.read(agentChatProvider.notifier);
        await controller.wake();
        expect(container.read(agentChatProvider).running, isTrue);
        host
          ..status = 'idle'
          ..activeTurn = null;
        host.onAttach = (req, socket) {
          final result = host.attachView(feed: false);
          if (!explicit) result.remove('activeTurn');
          socket.send({'id': req['id'], 'ok': true, 'result': result});
        };
        await host.lastSocket!.close();
        await pumpFrames(tester);
        await tester.pump(const Duration(seconds: 2));
        await pumpFrames(tester);
        final view = container.read(agentChatProvider);
        expect(view.connected, isTrue);
        expect(view.running, !explicit);
        expect(view.transcript.turns.single.end != null, explicit);
        expect(view.transcript.turns.single.endReason, isNull);
        final reply = view.transcript.items.whereType<AssistantChatItem>().single;
        expect((reply.text, reply.streaming), ('partial', !explicit));
        expect(host.requests.where((r) => r['op'] == 'submit'), isEmpty);
      });
    });
  }

  testWidgets('#4009 an older end cannot settle a newer turn', (tester) async {
    await withSleepingChat(tester, 'pc-late-idle', (host, container) async {
      await container.read(agentChatProvider.notifier).wake();
      void push(List<Map<String, Object?>> events, {int? active, int? ended, String? instance}) {
        host.lastSocket!.send({
          'op': 'events',
          'key': host.key,
          'instanceId': instance ?? host.instanceId,
          'activeTurn': active == null ? null : {'turn': 2, 'turnToken': active},
          'lastTurnToken': ?ended,
          'events': events,
        });
      }

      push([
        {'type': 'turn.start', 'turn': 2},
      ], active: 8);
      push([
        {'type': 'turn.end', 'turn': 1},
      ], active: 8);
      push([], active: 7);
      push([
        {'type': 'session.status', 'status': 'idle'},
      ], ended: 7);
      push([], ended: 8, instance: 'old');
      push([]);
      await pumpFrames(tester);
      expect(container.read(agentChatProvider).running, isTrue);
      expect(container.read(agentChatProvider).transcript.turns.single.end, isNull);
      await container.read(agentChatProvider.notifier).stop();
      expect(host.cancelTargets.single, {'instanceId': host.instanceId, 'turnToken': 8});
      push([], ended: 8);
      await pumpFrames(tester);
      final view = container.read(agentChatProvider);
      expect((view.running, view.stopping), (false, false));
      expect(view.transcript.turns.single.end, isNotNull);
      push([
        {'type': 'turn.start', 'turn': 3},
      ], active: 9);
      push([], ended: 10);
      await pumpFrames(tester);
      expect(container.read(agentChatProvider).running, isFalse);
      push([
        {'type': 'turn.start', 'turn': 5},
      ], active: 11);
      host.lastSocket!.send({'op': 'closed', 'key': host.key, 'reason': 'ended'});
      await pumpFrames(tester);
      final asleep = container.read(agentChatProvider);
      expect(asleep.asleep, isTrue);
      expect(asleep.transcript.turns.last.running, isFalse);
    });
  });

  for (final (restarted, recorded) in [(true, false), (true, true), (false, false)]) {
    testWidgets('#4165 reattach checks instance and history (restarted=$restarted, recorded=$recorded)', (
      tester,
    ) async {
      await withSleepingChat(tester, 'pc-restarted-$restarted-$recorded', (host, container) async {
        final controller = container.read(agentChatProvider.notifier);
        await controller.wake();
        expect(await controller.send('unconfirmed'), isTrue);
        final pending = container.read(agentChatProvider).pending!;
        if (recorded) {
          host.appendEvent({'type': 'user.message', 'id': pending.requestId, 'text': pending.text});
        }
        final instance = restarted ? 'new-process' : host.instanceId;
        host.onAttach = (req, socket) => socket.send({
          'id': req['id'],
          'ok': true,
          'result': {...host.attachView(feed: false), 'instanceId': instance},
        });
        await host.lastSocket!.close();
        await pumpFrames(tester);
        expect(container.read(agentChatProvider).connected, isFalse);
        await tester.pump(const Duration(seconds: 2));
        await pumpFrames(tester);
        final view = container.read(agentChatProvider);
        expect(view.connected, isTrue);
        expect(view.session?.instanceId, instance);
        expect(view.pending, restarted ? isNull : isNotNull);
        expect(view.error, restarted && !recorded ? appL10n.agentSubmitUnsure : isNull);
        expect(host.requests.where((r) => r['op'] == 'submit'), hasLength(1));
        if (restarted) expect(await controller.send('next'), isTrue);
      });
    });
  }

  for (final recorded in [false, true]) {
    test('#4165 engine restart reports only unrecorded sends and never replays (recorded=$recorded)', () async {
      SharedPreferences.setMockInitialValues({});
      final previous = _FakeFeedHost(supportsLinks: false);
      final restarted = _FakeFeedHost(supportsLinks: false, instanceId: 'restarted');
      final first = previous.client();
      final second = restarted.client();
      addTearDown(first.close);
      addTearDown(second.close);
      HostConnection? connection = HostConnection(client: first, isLocal: true);
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(HostRef.local)),
          agentBackendChoiceProvider.overrideWith(() => _FixedChoice('claude')),
          agentTranscriptCacheProvider.overrideWithValue(_memoryCache()),
          agentBackendsConnectionProvider.overrideWith((ref) => connection),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(agentChatProvider, (_, _) {});
      addTearDown(sub.close);
      await pumpEventQueue();
      final controller = container.read(agentChatProvider.notifier);
      final notices = <String>[];
      final listener = controller.toasts.listen(notices.add);
      addTearDown(listener.cancel);
      await controller.resume(const AgentSessionSummary(id: 's1', title: 'Session', cwd: '/work'));
      expect(await controller.send('first'), isTrue);
      final pending = container.read(agentChatProvider).pending!;
      if (recorded) {
        previous.lastSocket!.send({
          'op': 'events',
          'key': previous.key,
          'events': [
            {'type': 'user.message', 'id': pending.requestId, 'text': 'first'},
          ],
        });
        await pumpEventQueue();
        expect(container.read(agentChatProvider).pending, isNull);
      }

      connection = null;
      container.invalidate(agentBackendsConnectionProvider);
      await pumpEventQueue();
      connection = HostConnection(client: second, isLocal: true);
      container.invalidate(agentBackendsConnectionProvider);
      await pumpEventQueue();
      expect(container.read(agentChatProvider).session?.key, previous.key);
      expect(container.read(agentChatProvider).pending, isNull);
      expect(restarted.requests.where((r) => r['op'] == 'open' || r['op'] == 'submit'), isEmpty);
      expect(notices, recorded ? isEmpty : [appL10n.agentSubmitUnsure]);
      expect(await controller.send('next'), isTrue);
      expect(restarted.requests.where((r) => r['op'] == 'submit'), hasLength(1));
    });
  }

  test('an ended session releases an unconfirmed message without replaying it', () async {
    SharedPreferences.setMockInitialValues({});
    final host = _FakeFeedHost(supportsLinks: false);
    final client = host.client();
    addTearDown(client.close);
    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(const HostRef.ssh('pc-ended'))),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('claude')),
        agentTranscriptCacheProvider.overrideWithValue(_memoryCache()),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-ended'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await pumpEventQueue();
    final controller = container.read(agentChatProvider.notifier);
    await controller.resume(const AgentSessionSummary(id: 's1', title: 'Session', cwd: '/work'));
    expect(await controller.send('first'), isTrue);
    expect(container.read(agentChatProvider).pending, isNotNull);
    host.lastSocket!.send({'op': 'closed', 'key': host.key, 'reason': 'ended'});
    await pumpEventQueue();
    final ended = container.read(agentChatProvider);
    expect(ended.asleep, isTrue);
    expect(ended.pending, isNull);
    expect(ended.error, isNotEmpty);
    expect(host.requests.where((r) => r['op'] == 'submit'), hasLength(1));
    expect(await controller.send('next'), isTrue);
    expect(host.requests.where((r) => r['op'] == 'submit'), hasLength(2));
  });

  testWidgets('AgentChatScreen shows 运行中 and Stop button during streaming after trimmed attach and cancels on tap', (
    tester,
  ) async {
    usePhoneView(tester);
    const hostRef = HostRef.ssh('pc-ui');
    SharedPreferences.setMockInitialValues({
      'agent_session.ssh.pc-ui.claude': jsonEncode({'sessionId': 's-ui', 'cwd': '/work', 'title': 'Claude UI'}),
    });

    final host = _FakeFeedHost(sessionId: 's-ui', instanceId: 'inst-ui')..status = 'running';
    // Trimmed mid-turn feed (no turn.start), actively streaming reasoning + tool call.
    host.appendEvent({'type': 'assistant.attempt.start', 'attemptId': 'a1', 'turn': 1, 'step': 2, 'time': 2});
    host.appendEvent({
      'type': 'assistant.delta',
      'attemptId': 'a1',
      'index': 0,
      'time': 3,
      'delta': {'kind': 'reasoning', 'text': 'analyzing files'},
    });
    host.appendHostState(turn: {'turn': 1, 'turnToken': 19});

    final client = host.client();
    final cache = _memoryCache();

    await tester.pumpWidget(
      testApp(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(hostRef)),
          agentBackendChoiceProvider.overrideWith(() => _FixedChoice('claude')),
          agentTranscriptCacheProvider.overrideWithValue(cache),
          localConnectionProvider.overrideWith(NoLocalEngine.new),
          sessionsProvider.overrideWith(() => FakeSessions()),
          engineSettingsProvider.overrideWith(_NoEngineSettings.new),
          agentBackendsProvider.overrideWith((ref) async => null),
          settingsProvider.overrideWith(() => TestSettings()),
          activeConnectionProvider.overrideWithValue(
            AsyncData<HostConnection?>(
              HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-ui'),
            ),
          ),
        ],
        const AgentChatScreen(),
      ),
    );
    await pumpFrames(tester);
    await tester.pump(const Duration(milliseconds: 100));
    await pumpFrames(tester);

    expect(find.text('运行中'), findsOneWidget);
    expect(find.byIcon(AppIcons.stopGenerating), findsOneWidget);

    await tester.tap(find.byIcon(AppIcons.stopGenerating));
    await pumpFrames(tester);
    expect(host.cancelTargets, [
      {'instanceId': 'inst-ui', 'turnToken': 19},
    ]);

    host.status = 'idle';
    host.appendEvent({
      'type': 'turn.end',
      'turn': 1,
      'time': 20,
      'reason': {'kind': 'interrupted'},
    });
    host.appendHostState(turn: null);
    await pumpFrames(tester);
    await tester.pump(const Duration(milliseconds: 100));
    await pumpFrames(tester);

    expect(find.text('运行中'), findsNothing);
    expect(find.byIcon(AppIcons.stopGenerating), findsNothing);
    expect(find.byIcon(AppIcons.send), findsOneWidget);
    expect(find.text(appL10n.chatTurnEngineRestarted), findsNothing);
    expect(find.text(appL10n.activityTraceEngineRestarted), findsWidgets);

    // Unmount and drain timers inside FakeAsync so teardown never waits across zones.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
    await cache.flush();
    await client.close();
  });
}

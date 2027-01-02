import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/pets/pet_mood.dart';
import 'package:dsh_app/pets/pet_signals.dart';
import 'package:dsh_app/pets/pet_state.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_live_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/live_activity_state.dart';
import 'package:dsh_app/state/notify_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/ui/shell/drawer/remote_attention.dart';
import 'package:dsh_client/dsh_client.dart' show AgentLiveSession, AgentSessionSummary;
import 'package:dsh_remote/dsh_remote.dart' show RemoteEvent, RemoteHostSession;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import 'support.dart';

class _Rpc extends WebRpc {
  final updates = StreamController<RemoteEvent>.broadcast();
  Object? receipt;

  @override
  Future<Object?> call(String method, Object? params, {Duration? timeout}) {
    if (method == 'attention.ackUnread') receipt = params;
    return super.call(method, params, timeout: timeout);
  }

  @override
  Stream<RemoteEvent> get events => updates.stream;

  void send(Map<String, Object?> frame) => updates.add(RemoteEvent('attention.follow.event', frame));
}

class _ExternalChat extends AgentChatController {
  final opened = <(String?, String, String)>[];

  @override
  AgentChatView build() => AgentChatView(backendId: ref.watch(activeAgentBackendProvider) ?? '');

  @override
  Future<void> resume(AgentSessionSummary summary, {bool attachOnly = false}) async {
    expect(attachOnly, isTrue);
    opened.add((ref.read(activeAgentBackendProvider), summary.id, summary.cwd));
  }
}

class _Host extends ActiveHostController {
  @override
  HostRef build() => const HostRef.relay('host');
}

class _Prefs extends NotifyPrefsController {
  @override
  NotifyPrefs build() => const NotifyPrefs(loaded: true);
  void update(NotifyPrefs next) => state = next;
}

Map<String, Object?> _item(String id, String status, {String backend = 'harness'}) => {
  'id': id,
  'backend': backend,
  'mode': backend == 'ds-bot' ? 'bot' : 'agent',
  'sessionId': 'session-$id',
  'sessionTitle': 'Title $id',
  'workspaceLabel': 'Work',
  'summary': 'Summary $id',
  'updatedAt': 20,
  'status': status,
};

void main() {
  late _Rpc rpc;
  late WebCarrier carrier;
  var closed = 0;
  const capabilities = ['attention.inbox.v1'];

  setUp(() {
    AppLocale.use(AppLocale.zhCN);
    SharedPreferences.setMockInitialValues({});
    closed = 0;
    rpc = _Rpc();
    carrier = WebCarrier(RemoteHostSession(rpc: rpc, capabilities: capabilities));
    rpc.handler = (method) => method == 'attention.follow'
        ? {
            'revision': 1,
            'items': [
              _item('done', 'completed_unread', backend: 'ds-bot'),
              _item('approve', 'waiting_approval', backend: 'codex'),
              _item('ask', 'waiting_question'),
            ],
          }
        : {'ok': true};
  });

  tearDown(() async {
    await rpc.updates.close();
    await rpc.close();
    await carrier.close();
  });

  Future<ProviderContainer> pump(
    WidgetTester tester, {
    PetSignals? signals,
    PetState pet = const PetState(),
    String os = 'android',
    String hostId = 'host',
    List<AgentLiveSession> live = const [],
    _ExternalChat? external,
  }) async {
    await tester.pumpWidget(
      testApp(
        Scaffold(body: RemoteAttentionRow(onClose: () => closed++)),
        overrides: [
          activeHostProvider.overrideWith(_Host.new),
          operatingSystemProvider.overrideWithValue(os),
          activeConnectionProvider.overrideWithValue(
            AsyncData(
              HostConnection(
                client: WebClient(carrier),
                isLocal: false,
                kind: HostKind.relay,
                hostId: hostId,
                hasDsh: carrier.current!.hasDsh,
              ),
            ),
          ),
          currentSessionProvider.overrideWith(() => FixedSession('older')),
          agentLiveProvider.overrideWith((_) async => live),
          if (external == null)
            activeAgentBackendProvider.overrideWithValue(null)
          else ...[
            activeAgentBackendProvider.overrideWith((ref) => ref.watch(agentBackendChoiceProvider)),
            agentChatProvider.overrideWith(() => external),
          ],
          notifyPrefsProvider.overrideWith(_Prefs.new),
          petSignalsProvider.overrideWithValue(signals ?? PetSignals(lastInteraction: DateTime(2026))),
          petStateProvider.overrideWithValue(pet),
        ],
      ),
    );
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
  }

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.text(appL10n.remoteAttentionTitle));
    await tester.pumpAndSettle();
  }

  testWidgets('legacy Hosts get no inbox or subscription and a replacement can opt in', (tester) async {
    carrier.current = RemoteHostSession(rpc: rpc, capabilities: const ['dsh.web.v1']);
    await pump(tester);
    expect(find.text(appL10n.remoteAttentionTitle), findsNothing);
    expect(rpc.calls, isEmpty);
    carrier.replace(RemoteHostSession(rpc: rpc, capabilities: capabilities));
    await tester.pumpAndSettle();
    expect(find.text(appL10n.remoteAttentionTitle), findsOneWidget);
    expect(rpc.calls, ['attention.follow']);
  });

  testWidgets('an agents-only Host can show remote work without opening native DSH', (tester) async {
    carrier.current = RemoteHostSession(rpc: rpc, capabilities: capabilities, hasDsh: false);
    rpc.handler = (_) => {
      'revision': 1,
      'items': [_item('approve', 'waiting_approval', backend: 'codex')],
    };
    final container = await pump(tester);
    expect(find.text('待处理 1'), findsOneWidget);
    await open(tester);
    expect(find.text('等待确认 · Codex · Work'), findsOneWidget);
    expect(find.byTooltip(appL10n.shellCopySessionId), findsOneWidget);
    expect(container.read(currentSessionProvider), 'older');
    expect(rpc.calls, ['attention.follow']);
  });

  testWidgets('a previous host connection is never used for the new selection', (tester) async {
    await pump(tester, hostId: 'previous');
    expect(find.text(appL10n.remoteAttentionTitle), findsNothing);
    expect(rpc.calls, isEmpty);
  });

  for (final (kind, adapter, backend) in [('codex', null, 'codex'), ('acp', 'pi', 'acp:pi')]) {
    testWidgets('opens a live $backend inbox target by host id, never by the display workspace', (tester) async {
      rpc.handler = (_) => {
        'revision': 1,
        'items': [
          {
            ..._item('request', 'waiting_approval', backend: kind),
            'acpAdapter': ?adapter,
            'sessionId': '${adapter ?? kind}:thread:42',
          },
          {..._item('other', 'running', backend: kind), 'acpAdapter': ?adapter, 'sessionId': 'other:thread:42'},
        ],
      };
      final chat = _ExternalChat();
      final container = await pump(tester, external: chat, live: [
        for (final id in ['acp:other', backend])
          AgentLiveSession(key: '$id:k', backendId: id, sessionId: 'thread:42', cwd: '/work/$id', status: 'running'),
      ]);
      await open(tester);
      await tester.tap(find.text('Title other'));
      await tester.pumpAndSettle();
      expect(chat.opened, isEmpty);
      await tester.tap(find.text('Title request'));
      await tester.pumpAndSettle();
      expect(chat.opened, [(backend, 'thread:42', '/work/$backend')]);
      expect(container.read(currentSessionProvider), 'older');
      expect(closed, 1);
      expect(rpc.calls, ['attention.follow']);
    });
  }

  testWidgets('mark all read sends one receipt for results, leaving questions and approvals alone', (tester) async {
    await pump(tester);
    await open(tester);
    expect(find.byTooltip(appL10n.remoteForumMarkAllRead), findsNothing);
    rpc.send({'type': 'upsert', 'item': _item('failed', 'failed_unread'), 'revision': 2});
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(appL10n.remoteForumMarkAllRead));
    await tester.pump();
    expect(rpc.calls, ['attention.follow', 'attention.ackUnread']);
    expect(rpc.receipt, {
      'itemIds': ['failed', 'done'],
    });
    rpc.send({'type': 'remove', 'itemId': 'done', 'revision': 3});
    rpc.send({'type': 'remove', 'itemId': 'failed', 'revision': 3});
    await tester.pumpAndSettle();
    expect(find.byTooltip(appL10n.remoteForumMarkAllRead), findsNothing);
    expect(find.text('Title ask'), findsOneWidget);
    expect(find.text('Title approve'), findsOneWidget);
  });

  testWidgets('one follower, receipts only for results, and copy for unmatched external sessions', (
    tester,
  ) async {
    final container = await pump(tester);
    expect(find.text('待处理 2'), findsOneWidget);
    await open(tester);
    expect(find.text('等待确认 · Codex · Work'), findsOneWidget);
    expect(find.text('Summary ask'), findsOneWidget);
    expect(find.byTooltip(appL10n.remoteAttentionRead), findsOneWidget);
    expect(rpc.calls, ['attention.follow']);
    await tester.tap(find.byTooltip(appL10n.remoteAttentionRead));
    await tester.pump();
    expect(rpc.calls.last, 'attention.ackUnread');
    rpc.send({'revision': 2, 'type': 'remove', 'itemId': 'done'});
    await tester.pumpAndSettle();
    expect(find.text('Title done'), findsNothing);
    expect(find.byTooltip(appL10n.remoteAttentionRead), findsNothing);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'] as String;
      return null;
    });
    await tester.tap(find.byTooltip(appL10n.shellCopySessionId));
    await tester.pump();
    expect(copied, 'session-approve');
    expect(container.read(currentSessionProvider), 'older');
    await tester.tap(find.text('Title ask'));
    await tester.pumpAndSettle();
    expect(container.read(currentSessionProvider), 'session-ask');
    expect(closed, 1);
    expect(rpc.calls, ['attention.follow', 'attention.ackUnread']);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(rpc.calls.last, 'attention.unfollow');
  });

  testWidgets('disconnect hides old titles and receipts, even with the old inbox still open', (tester) async {
    final container = await pump(tester);
    await open(tester);
    carrier.disconnect();
    await tester.pumpAndSettle();
    expect(find.text('Summary ask'), findsNothing);
    expect(find.text(appL10n.remoteAttentionChanged), findsOneWidget);
    expect(find.byTooltip(appL10n.remoteAttentionRead), findsNothing);
    expect(container.read(currentSessionProvider), 'older');
    expect(rpc.calls, ['attention.follow', 'attention.unfollow']);
  });

  testWidgets('failed follow can retry and shows no server payload', (tester) async {
    rpc.handler = (method) {
      if (method == 'attention.follow') throw StateError('internal details');
      return {'ok': true};
    };
    await pump(tester);
    await open(tester);
    expect(find.textContaining('internal details'), findsNothing);
    rpc.handler = (_) => {'revision': 2, 'items': []};
    await tester.tap(find.text(appL10n.commonRetry));
    await tester.pumpAndSettle();
    expect(find.text(appL10n.remoteAttentionEmpty), findsOneWidget);
    expect(rpc.calls, ['attention.follow', 'attention.unfollow', 'attention.follow']);
  });

  testWidgets('waiting activity counts other backends, without leaking titles or offering remote approval', (
    tester,
  ) async {
    final container = await pump(tester);
    final prefs = container.read(notifyPrefsProvider.notifier) as _Prefs;
    final live = container.read(liveActivityProvider)!;
    expect(live.kind, LiveKind.waiting);
    expect(live.title, appL10n.remoteAttentionTitle);
    expect(live.badgeCount, 1);
    expect(live.chip, appL10n.liveChipQuestion);
    expect(live.target, isNull);
    expect(live.requestId, isNull);
    expect(live.toMap().toString(), isNot(contains('Summary')));
    expect(rpc.calls, ['attention.follow']);
    prefs.update(const NotifyPrefs(loaded: true, hideDetails: true, question: false));
    final masked = container.read(liveActivityProvider)!;
    expect(masked.badgeCount, 0);
    expect(masked.chip, appL10n.liveChipApproval);
    expect(masked.text, appL10n.livePublicWaiting);
    expect(masked.title, isNot(appL10n.remoteAttentionTitle));
    prefs.update(const NotifyPrefs(loaded: true, approval: false, question: false));
    expect(container.read(liveActivityProvider), isNull);
    rpc.send({'revision': 2, 'type': 'upsert', 'item': _item('job', 'running', backend: 'acp')});
    await tester.pumpAndSettle();
    expect(container.read(liveActivityProvider)?.kind, LiveKind.running);
    carrier.disconnect();
    await tester.pumpAndSettle();
    expect(container.read(liveActivityProvider), isNull);
  });

  testWidgets('one remote run and its question count once, even while an idle DSH chat has focus', (tester) async {
    rpc.handler = (_) => {
      'revision': 1,
      'items': [
        _item('job', 'running', backend: 'acp'),
        {..._item('job', 'waiting_question', backend: 'acp'), 'id': 'question'},
      ],
    };
    final container = await pump(tester, pet: const PetState(target: PetTarget(HostRef.relay('host'), 'idle')));
    final live = container.read(liveActivityProvider)!;
    expect(live.kind, LiveKind.waiting);
    expect(live.hasActiveRuns, isTrue);
    expect(live.badgeCount, 0);
    rpc.send({'revision': 2, 'type': 'remove', 'itemId': 'question'});
    await tester.pumpAndSettle();
    final running = container.read(liveActivityProvider);
    expect(running?.kind, LiveKind.running);
    expect(running?.target, isNull);
    expect(running?.requestId, isNull);
    expect(running?.badgeCount, 0);
    rpc.send({
      'revision': 3,
      'type': 'upsert',
      'item': {..._item('job', 'waiting_approval', backend: 'codex'), 'id': 'other'},
    });
    await tester.pumpAndSettle();
    expect(container.read(liveActivityProvider)?.badgeCount, 1);
  });

  testWidgets('remote DSH children already represented by their root do not add a second run', (tester) async {
    const host = HostRef.relay('host');
    const target = PetTarget(host, 'parent');
    rpc.handler = (_) => {
      'revision': 1,
      'items': [_item('child', 'running')],
    };
    final container = await pump(
      tester,
      pet: const PetState(state: PetStateName.working, target: target),
      signals: PetSignals(
        lastInteraction: DateTime(2026),
        runs: const [PetRun(host, 'session-child', root: 'parent', subagent: true)],
      ),
    );
    final live = container.read(liveActivityProvider)!;
    expect(live.target, target);
    expect(live.badgeCount, 0);
    expect(live.text, appL10n.liveWorking);
  });

  testWidgets('a lingering local approval mood cannot route a remote wait to the previous chat', (tester) async {
    final container = await pump(
      tester,
      pet: const PetState(state: PetStateName.notification, target: PetTarget(HostRef.relay('host'), 'old')),
    );
    final live = container.read(liveActivityProvider)!;
    expect(live.target, isNull);
    expect(live.requestId, isNull);
    expect(live.chip, appL10n.liveChipQuestion);
  });

  testWidgets('a host replacement between frames invalidates old taps before the page rebuilds', (tester) async {
    final container = await pump(tester);
    await open(tester);
    final buttons = tester.widgetList<IconButton>(find.byType(IconButton));
    final copy = buttons.firstWhere((b) => b.tooltip == appL10n.shellCopySessionId);
    final read = buttons.singleWhere((b) => b.tooltip == appL10n.remoteAttentionRead);
    final tile = tester.widget<ListTile>(find.byKey(const ValueKey('ask')));
    var clipboardWrites = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboardWrites++;
      return null;
    });
    carrier.replace(RemoteHostSession(rpc: rpc, capabilities: const []));
    read.onPressed!();
    copy.onPressed!();
    tile.onTap!();
    await tester.pumpAndSettle();
    expect(clipboardWrites, 0);
    expect(rpc.calls, isNot(contains('attention.ackUnread')));
    expect(container.read(currentSessionProvider), 'older');
    expect(find.text(appL10n.remoteAttentionChanged), findsOneWidget);
  });

  for (final os in ['ios', 'ohos']) {
    testWidgets('$os retains a real activity target when remote requests arrive', (tester) async {
      const host = HostRef.relay('host');
      const target = PetTarget(host, 'focused');
      final container = await pump(
        tester,
        os: os,
        pet: const PetState(state: PetStateName.working, target: target),
        signals: PetSignals(lastInteraction: DateTime(2026), runs: const [PetRun(host, 'focused')]),
      );
      final live = container.read(liveActivityProvider)!;
      expect(live.kind, LiveKind.running);
      expect(live.target, target);
      expect(live.badgeCount, 2);
      expect(live.requestId, isNull);
    });
  }

  testWidgets('an existing approval keeps its action and a shared DSH id counts once', (tester) async {
    const host = HostRef.relay('host');
    const target = PetTarget(host, 'session-ask');
    final container = await pump(
      tester,
      pet: const PetState(state: PetStateName.notification, target: target),
      signals: PetSignals(
        lastInteraction: DateTime(2026),
        runs: const [PetRun(host, 'session-ask')],
        pending: const [PetPending(host: host, sessionId: 'session-ask', key: 'local-approval')],
      ),
    );
    final live = container.read(liveActivityProvider)!;
    expect(live.target, target);
    expect(live.requestId, 'local-approval');
    expect(live.badgeCount, 1);
    rpc.send({'revision': 2, 'type': 'remove', 'itemId': 'approve'});
    await tester.pumpAndSettle();
    expect(container.read(liveActivityProvider)?.badgeCount, 0);
  });
}

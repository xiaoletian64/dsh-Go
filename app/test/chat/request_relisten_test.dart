import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/notify_state.dart' show appForegroundProvider;
import 'package:dsh_app/ui/bots/bot_chat_page.dart';
import 'package:dsh_app/ui/chat/run_info.dart' show formatSpan;
import 'package:dsh_app/ui/chat/widgets/approval_card.dart';
import 'package:dsh_app/ui/chat/widgets/auto_approve_pill.dart';
import 'package:dsh_app/ui/chat/widgets/chat_sync_banner.dart';
import 'package:dsh_app/ui/chat/widgets/question_card.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../bots/support.dart' show FakeDsBotTransport, dsBotOverrides, sampleTeam;
import '../shell/golden_harness.dart' show goldenApp;
import 'support/harness.dart' show testApp, usePhoneView;
import 'support/session_sync_host.dart' show syncEvent;

// One Host survives replacement client objects. Only still-pending waterfalls
// are replayed to each ready connection, as on the production mux protocol.
class _Host {
  final pending = <String, Map<String, Object?>>{};
  final links = <_Link>[];
  final answers = <Map<String, Object?>>[];
  final records = <Map<String, Object?>>[];
  int follows = 0;
  bool hold = false;
  Completer<void>? answerGate;

  void ask(
    String kind,
    String id, {
    String sessionId = 's',
    String question = 'Choose',
    String? callId,
    bool consent = false,
  }) {
    final frame = {
      'type': 'waterfall',
      'event': kind == 'question' ? 'user-questions/request' : 'approval/request',
      'eventId': id,
      'agentId': sessionId,
      'request': kind == 'question'
          ? {
              if (callId != null) 'wait': {'callId': callId, 'timed': true},
              'questions': [
                {
                  'id': 'choice',
                  'question': question,
                  'options': <Object?>[
                    if (consent) {'label': 'Allow'},
                  ],
                  if (consent) 'intent': {'kind': 'approval'},
                },
              ],
            }
          : {'toolName': 'read', 'callId': 'call-$id'},
    };
    pending[id] = frame;
    for (final link in links.where((link) => !link.closed)) {
      link.event(frame);
    }
  }

  void settle(String id) {
    pending.remove(id);
    for (final link in links.where((link) => !link.closed)) {
      link.event({'type': 'cancel', 'eventId': id});
    }
  }

  DshClient client() => DshClient.withCarrier(_Carrier(this));
}

class _Carrier extends DshCarrier {
  _Carrier(this.host);
  final _Host host;
  @override
  String get kind => 'controlled';
  @override
  DshTracer? get tracer => null;
  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == r'$events/result') {
      host.answers.add(args);
      await host.answerGate?.future;
      host.settle(args['eventId']! as String);
      return const RpcOk(null);
    }
    if (endpoint == 'session/projections') return const RpcOk(null);
    throw StateError('unexpected RPC $endpoint');
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async {
    final link = _Link(host, 'client-${host.links.length + 1}');
    host.links.add(link);
    return link;
  }

  @override
  Future<void> close() async {}
}

class _Link implements MuxTransferLink {
  _Link(this.host, this.clientId);
  final _Host host;
  final String clientId;
  late DshMuxFrameHandler onFrame;
  @override
  late void Function(String, MuxTransferProgress) onTransfer;
  late String follow;
  late Map<String, Object?> request;
  final waits = <String, Map<String, Object?>>{};
  final cancelled = <String>[];
  void progress(int chunks, {int total = 2}) => onTransfer(follow, (
    receivedBytes: chunks * 524288,
    totalBytes: total * 524288,
    receivedChunks: chunks,
    totalChunks: total,
  ));
  String? eventsId;
  bool closed = false;

  void item(String stream, Object? value) {
    if (!closed) onFrame({'type': 'item', 'streamId': stream, 'value': value});
  }

  void event(Object? value) => item(eventsId!, value);

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    this.onFrame = onFrame;
  }

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    if (endpoint == r'$events') {
      eventsId = streamId;
      scheduleMicrotask(() {
        event({
          'type': 'ready',
          'clientId': clientId,
          'host': {'home': '/home'},
        });
        for (final request in host.pending.values) {
          event(request);
        }
      });
      return;
    }
    if (endpoint == 'userQuestions/attachWait') {
      waits[streamId] = payload;
      return;
    }
    if (endpoint != 'session/follow') throw StateError('unexpected stream $endpoint');
    host.follows++;
    request = ((payload['args']! as Map)['request']! as Map).cast<String, Object?>();
    follow = streamId;
    if (host.hold) return;
    scheduleMicrotask(() => snapshot(streamId));
  }

  void snapshot(String streamId) {
    item(streamId, {
      'type': 'snapshot',
      'header': {'version': 4, 'id': 's', 'createdAt': 1800000000000, 'cwd': '/$clientId'},
      'cursor': host.records.length - 1,
      'records': [...host.records],
      'hasMore': false,
      'projections': {'asOfSeq': host.records.length - 1, 'values': <String, Object?>{}},
    });
  }

  @override
  void cancel(String streamId) => cancelled.add(streamId);
  @override
  void sendItem(String streamId, Object? value) => throw StateError('no uplink');
  @override
  void endUplink(String streamId) => throw StateError('no uplink');
  @override
  Future<void> close(int code, String reason) async => closed = true;
}

class _Harness {
  _Harness(this.host, this.clients, this.container);
  final _Host host;
  final List<DshClient> clients;
  final ProviderContainer container;
  ChatController get chat => container.read(chatProvider('s').notifier);
  ChatState get state => container.read(chatProvider('s'));

  static Future<_Harness> start(WidgetTester tester, {bool remote = false, bool hold = false}) async {
    final host = _Host()..hold = hold;
    final first = host.client();
    await first.mux.ready();
    final container = ProviderContainer(
      overrides: [
        activeConnectionProvider.overrideWithValue(
          AsyncData(HostConnection(client: first, label: 'same host', isLocal: !remote)),
        ),
      ],
    );
    container.listen(chatProvider('s'), (_, _) {});
    final h = _Harness(host, [first], container);
    addTearDown(() async {
      container.dispose();
      for (final client in h.clients) {
        await client.close();
      }
    });
    await h.flush(tester);
    expect(h.state.controlReady, !hold);
    return h;
  }

  Future<void> flush(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
  }

  Future<DshClient> replace(WidgetTester tester, {required bool alreadyReady}) async {
    final next = host.client();
    clients.add(next);
    if (alreadyReady) await next.mux.ready();
    final before = chat;
    container.updateOverrides([
      activeConnectionProvider.overrideWithValue(
        AsyncData(HostConnection(client: next, label: 'same host', isLocal: true)),
      ),
    ]);
    // A standalone container schedules rebuilds on Timer.zero. Drive that
    // virtual timer before awaiting anything that depends on the rebuild.
    await flush(tester);
    // This must also hold after the watch's existing reconnect grace period:
    // a later reconciliation must not be mistaken for a permanently stale card.
    await tester.pump(const WatchOptions().hostRequestGrace);
    await flush(tester);
    expect(chat, same(before), reason: 'dependency rebuild retains the real controller');
    expect(state.controlReady, isTrue);
    return next;
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final failed in [false, true]) {
    testWidgets('a replacement snapshot settles a tool whose result was missed (failed=$failed)', (tester) async {
      final h = await _Harness.start(tester);
      final link = h.host.links.single;
      final call = syncEvent('tool/call', 1, 1);
      (call['event'] as Map)['data'] = {'turn': 1, 'step': 1, 'callId': 'job', 'name': 'bash', 'arguments': '{}'};
      h.host.records.addAll([syncEvent('turn/start', 0, 1), call]);
      for (final record in h.host.records) {
        link.item(link.follow, record);
      }
      await h.flush(tester);
      expect(h.state.items.whereType<ToolChatItem>().single.status, ToolStatus.running);

      // The old connection never saw either terminal event.
      final result = syncEvent('tool/result', 2, 1);
      (result['event'] as Map)['data'] = {
        'turn': 1,
        'step': 1,
        'callSeq': 1,
        'message': {
          'role': 'tool',
          'toolCallId': 'job',
          'isError': failed,
          'content': [
            {'type': 'text', 'text': failed ? 'failed' : 'done'},
          ],
        },
      };
      h.host.records.addAll([result, syncEvent('turn/end', 3, 1)]);
      await h.replace(tester, alreadyReady: true);
      final tool = h.state.items.whereType<ToolChatItem>().single;
      expect(tool.status, failed ? ToolStatus.failed : ToolStatus.succeeded);
      expect(tool.resultText, failed ? 'failed' : 'done');
      expect(h.state.running, isFalse);
      expect(h.state.streamLost, isFalse);
    });
  }

  for (final chunks in [1, 2]) {
    testWidgets('a stalled snapshot can restart without dropping the connection (received: $chunks)', (tester) async {
      final h = await _Harness.start(tester);
      final link = h.host.links.single;
      final generation = h.clients.single.mux.generation;
      h.host.hold = true;
      final attempt = h.chat.resync();
      await h.flush(tester);
      final old = link.follow;
      link.progress(chunks);
      await h.flush(tester);
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: UncontrolledProviderScope(
              container: h.container,
              child: const SizedBox(width: 320, child: ChatSyncBanner(sessionId: 's')),
            ),
          ),
        ),
      );
      await h.flush(tester);
      expect(find.text(appL10n.stateChatSyncRetry), findsNothing);
      await tester.pump(const Duration(seconds: 11));
      expect(await attempt, isFalse);
      await h.flush(tester);
      expect(h.host.follows, 2);
      await tester.tap(find.text(appL10n.stateChatSyncRetry));
      await h.flush(tester);
      expect(link.cancelled, contains(old));
      expect(h.host.follows, 3);
      link.snapshot(old);
      await h.flush(tester);
      expect(h.state.controlReady, isFalse);
      link.snapshot(link.follow);
      await h.flush(tester);
      expect(h.state.controlReady, isTrue);
      expect(h.clients.single.mux.generation, same(generation));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('#2538 a slow first snapshot can load recent messages without changing later follows', (tester) async {
    final h = await _Harness.start(tester, hold: true);
    final link = h.host.links.single;
    final first = link.follow;
    expect(link.request['maxMessages'], 500);
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: UncontrolledProviderScope(
            container: h.container,
            child: const SizedBox(width: 320, child: ChatSyncBanner(sessionId: 's')),
          ),
        ),
      ),
    );
    final recent = find.text(appL10n.stateChatSyncRecent);
    expect(recent, findsNothing);
    await tester.pump(const Duration(seconds: 11));
    expect(recent, findsOneWidget);
    expect(find.text(appL10n.stateChatSyncRetry), findsOneWidget);
    await tester.tap(recent);
    await h.flush(tester);
    expect(link.cancelled, contains(first));
    expect(h.host.follows, 2);
    expect(link.request['maxMessages'], 50);
    expect(link.request['turnWindow'], {'minMessages': 1, 'minTurns': 1});
    link.snapshot(first);
    link.progress(1, total: 4);
    await tester.pump();
    expect(h.state.controlReady, isFalse);
    await tester.pump(const Duration(seconds: 2));
    link.progress(2, total: 4);
    await h.flush(tester);
    expect(find.textContaining('256 KB/s'), findsOneWidget);
    await tester.pump(const Duration(seconds: 11));
    expect(recent, findsNothing);
    expect(find.textContaining(appL10n.stateChatSyncRestartHint), findsOneWidget);
    await tester.tap(find.text(appL10n.stateChatSyncRetry));
    await h.flush(tester);
    expect(link.request['maxMessages'], 50);
    link.progress(1);
    await h.flush(tester);
    expect(find.textContaining('KB/s'), findsNothing);
    await tester.tap(find.text(appL10n.commonCancel));
    await h.flush(tester);
    expect(find.text(appL10n.stateChatSyncCancelled), findsOneWidget);
    expect(h.state.controlReady, isFalse);
    h.host.hold = false;
    await tester.tap(find.text(appL10n.stateChatSyncRetry));
    await h.flush(tester);
    expect(link.request['maxMessages'], 50);
    expect(h.state.controlReady, isTrue);
    final next = h.chat.resync();
    await h.flush(tester);
    expect(await next, isTrue);
    expect(link.request['maxMessages'], 500);
    expect(h.host.follows, 5);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the visible question samples the remaining time and immediately returns the wait to the host', (tester) async {
    final h = await _Harness.start(tester);
    h.host.ask('question', 'question-1', callId: 'c1');
    await h.flush(tester);
    final request = h.state.questions.single;
    final link = h.host.links.single;
    final wait = questionWaitProvider(request);
    final listener = h.container.listen(wait, (_, _) {});
    await h.flush(tester);
    expect(link.waits.values.single['args'], {'agentId': 's', 'callId': 'c1'});
    final id = link.waits.keys.single;
    link.item(id, {'remainingMs': 3550});
    await h.flush(tester);
    expect(h.container.read(wait).requireValue?.budget, const Duration(milliseconds: 3550));
    expect(link.cancelled, containsOnce(id));
    await tester.pump(const Duration(seconds: 4));
    expect(h.host.answers, isEmpty);
    expect(h.state.questions.single, same(request));
    listener.close();
    await h.flush(tester);
    expect(link.cancelled, containsOnce(id));
  });

  testWidgets('leaving before the countdown arrives releases the right wait without answering', (tester) async {
    final h = await _Harness.start(tester);
    h.host.ask('question', 'question-2', callId: 'c2');
    await h.flush(tester);
    final request = h.state.questions.single;
    final link = h.host.links.single;
    final listener = h.container.listen(questionWaitProvider(request), (_, _) {});
    await h.flush(tester);
    final id = link.waits.keys.single;
    listener.close();
    await h.flush(tester);
    expect(link.cancelled, containsOnce(id));
    link.item(id, {'remainingMs': 500});
    await h.flush(tester);
    expect(h.host.answers, isEmpty);
  });

  testWidgets('snapshot speed and ETA use received chunks from just the current attempt', (tester) async {
    final h = await _Harness.start(tester);
    final link = h.host.links.single;
    h.host.hold = true;
    final attempt = h.chat.resync();
    await h.flush(tester);
    link.progress(1, total: 4);
    await h.flush(tester);
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: UncontrolledProviderScope(
            container: h.container,
            child: const SizedBox(width: 320, child: ChatSyncBanner(sessionId: 's')),
          ),
        ),
      ),
    );
    expect(find.textContaining('KB/s'), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    link.progress(2, total: 4);
    await h.flush(tester);
    expect(find.textContaining(appL10n.stateChatSyncReceiving(2, 4)), findsOneWidget);
    expect(find.textContaining('256 KB/s'), findsOneWidget);
    expect(find.textContaining(appL10n.stateChatSyncEta(formatSpan(const Duration(seconds: 4)))), findsOneWidget);
    await tester.pump(const Duration(seconds: 11));
    expect(await attempt, isFalse);
    expect(find.textContaining('KB/s'), findsNothing);
    expect(find.textContaining(appL10n.stateChatSyncRestartHint), findsOneWidget);
    await tester.tap(find.text(appL10n.stateChatSyncRetry));
    await h.flush(tester);
    link.progress(1, total: 4);
    await h.flush(tester);
    expect(find.textContaining('KB/s'), findsNothing);
    expect(find.textContaining(appL10n.stateChatSyncRestartHint), findsNothing);
    link.progress(4, total: 4);
    await h.flush(tester);
    expect(find.textContaining(appL10n.stateChatSyncPreparing), findsOneWidget);
    expect(find.textContaining('/s'), findsNothing);
    link.snapshot(link.follow);
    await h.flush(tester);
    expect(h.state.controlReady, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a chunked snapshot survives the UI deadline until explicitly cancelled', (tester) async {
    final h = await _Harness.start(tester);
    final link = h.host.links.single;
    final generation = h.clients.single.mux.generation;
    h.host.hold = true;
    final attempt = h.chat.resync();
    await h.flush(tester);
    final downloading = link.follow;
    link.progress(1);
    await h.flush(tester);
    final epoch = h.state.syncProgress!.epoch;
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: UncontrolledProviderScope(
            container: h.container,
            child: const SizedBox(width: 320, child: ChatSyncBanner(sessionId: 's')),
          ),
        ),
      ),
    );
    await h.flush(tester);
    expect(find.textContaining(appL10n.stateChatSyncReceiving(1, 2)), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, 0.5);
    expect(find.text(appL10n.stateChatSyncRetry), findsNothing);
    await tester.pump(const Duration(seconds: 11));
    expect(await attempt, isFalse);
    expect(find.textContaining(appL10n.stateChatSyncSlow), findsOneWidget);
    final stale = tester.widget<TextButton>(find.widgetWithText(TextButton, appL10n.stateChatSyncRetry)).onPressed!;
    final wait = h.chat.resync();
    await h.flush(tester);
    expect(h.host.follows, 2, reason: 'a retry must not discard the received chunks');
    link.progress(2);
    await h.flush(tester);
    stale();
    await h.flush(tester);
    expect(h.host.follows, 2, reason: 'a new chunk retires the old retry button');
    expect(find.text(appL10n.stateChatSyncRetry), findsNothing);
    expect(find.textContaining(appL10n.stateChatSyncPreparing), findsOneWidget);
    expect(find.textContaining(appL10n.stateChatSyncSlow), findsNothing);
    await tester.tap(find.text(appL10n.commonCancel));
    await h.flush(tester);
    expect(await wait, isFalse);
    expect(link.cancelled, contains(downloading));
    expect(h.state.syncProgress, isNull);
    expect(find.text(appL10n.stateChatSyncCancelled), findsOneWidget);
    expect(h.state.controlReady, isFalse);
    h.host.hold = false;
    await tester.tap(find.text(appL10n.stateChatSyncRetry));
    await h.flush(tester);
    h.chat.cancelSync(epoch);
    expect(h.host.follows, 3);
    expect(h.state.controlReady, isTrue);
    expect(h.clients.single.mux.generation, same(generation));
    expect(link.cancelled, isNot(contains(link.follow)));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final (remote, code, flag, retryable) in const [
    (true, 'RPC_TIMEOUT', true, true),
    (true, 'gateway/internal', null, true),
    (true, 'session/format-unsupported', false, false),
    (true, 'session/corrupt', null, false),
    (false, 'RPC_TIMEOUT', true, true),
    (false, 'gateway/internal', null, true),
    (false, 'session/format-unsupported', false, false),
    (false, 'session/corrupt', null, false),
  ]) {
    testWidgets('resume recovers only an exhausted transient follow (remote=$remote, $code)', (tester) async {
      final h = await _Harness.start(tester, remote: remote);
      final link = h.host.links.single;
      final client = h.clients.single;
      final foreground = h.container.read(appForegroundProvider.notifier);
      foreground.set(false);
      h.host.hold = true;
      if (remote && code == 'gateway/internal') {
        // The quiet follow takes over while the remote turn is running.
        link.item(link.follow, syncEvent('turn/start', 0, 1));
        await h.flush(tester);
        await tester.pump(ChatController.quietAfter);
        await h.flush(tester);
        expect(h.host.follows, 2);
      }
      final attempts = retryable ? 6 : 1;
      final exhausted = h.host.follows + attempts - 1;
      for (var i = 0; i < attempts; i++) {
        link.onFrame({
          'type': 'error',
          'streamId': link.follow,
          'error': {
            'code': code,
            'message': 'follow failed',
            if (flag != null) 'details': {'retryable': flag},
          },
        });
        await tester.pump();
        await tester.pump(client.mux.options.retryCaps.last);
      }
      expect(h.state.streamLost, isTrue);
      expect(h.host.follows, exhausted);
      expect(client.mux.state, DshConnectionState.connected);
      h.host.hold = false;
      foreground.set(true);
      await h.flush(tester);
      expect(h.host.follows, retryable ? exhausted + 1 : exhausted);
      expect(h.state.controlReady, retryable);
      expect(h.state.streamLost, !retryable);
      expect(h.host.links.single, same(link));
      foreground.set(false);
      foreground.set(true);
      await h.flush(tester);
      expect(h.host.follows, retryable ? exhausted + 1 : exhausted);
    });
  }

  for (final cancel in [false, true]) {
    testWidgets('backgrounding does not restart a download (cancelled=$cancel)', (tester) async {
      final h = await _Harness.start(tester, remote: true);
      final link = h.host.links.single;
      link.item(link.follow, syncEvent('turn/start', 0, 1));
      await h.flush(tester);
      expect(h.state.running, isTrue);
      h.host.hold = true;
      final attempt = h.chat.resync();
      await h.flush(tester);
      link.progress(1);
      await h.flush(tester);
      final epoch = h.state.syncProgress!.epoch;
      if (cancel) h.chat.cancelSync(epoch);
      h.container.read(appForegroundProvider.notifier).set(false);
      await tester.pump(ChatController.quietAfter);
      await h.flush(tester);
      h.container.read(appForegroundProvider.notifier).set(true);
      await h.flush(tester);
      expect(await attempt, isFalse);
      expect(h.host.follows, 2);
      expect(h.state.syncProgress?.epoch, cancel ? isNull : same(epoch));
      // Complete the original download after resuming. Its deadline must
      // retire, and a cancelled snapshot must not restore the controls.
      link.progress(2);
      link.snapshot(link.follow);
      await h.flush(tester);
      expect(h.state.syncProgress, isNull);
      expect(h.state.controlReady, !cancel);
      expect(h.host.follows, 2);
    });
  }

  for (final kind in ['question', 'approval']) {
    for (final alreadyReady in [false, true]) {
      testWidgets('replacement client drops settled $kind; already ready=$alreadyReady', (tester) async {
        final h = await _Harness.start(tester);
        h.host.ask(kind, 'old');
        await h.flush(tester);
        expect(kind == 'question' ? h.state.questions.single.eventId : h.state.approvals.single.eventId, 'old');
        await h.clients.single.close();
        h.host.settle('old'); // Resolved on the computer while this client was away.
        final next = await h.replace(tester, alreadyReady: alreadyReady);
        expect(next.mux.pendingRequests, isEmpty);
        expect(h.state.questions, isEmpty);
        expect(h.state.approvals, isEmpty);
        expect(h.host.answers, isEmpty, reason: 'retiring a local card must not answer the Host');
      });
    }
  }

  for (final alreadyReady in [true, false]) {
    testWidgets('chat follows the replacement local mux status (already ready: $alreadyReady)', (tester) async {
      final h = await _Harness.start(tester);
      expect(h.state.connection, DshConnectionState.connected);
      await h.clients.single.close();
      await h.flush(tester);
      expect(h.state.connection, DshConnectionState.closed);
      final next = await h.replace(tester, alreadyReady: alreadyReady);
      expect(next.mux.state, DshConnectionState.connected);
      expect(h.state.connection, DshConnectionState.connected);
      expect(h.state.streamLost, isFalse);
      await next.close();
      await h.flush(tester);
      expect(h.state.connection, DshConnectionState.closed);
      expect(h.state.controlReady, isFalse);
    });
  }

  testWidgets('replacement replays only its current pending requests', (tester) async {
    final h = await _Harness.start(tester);
    h.host.ask('question', 'settled');
    h.host.ask('question', 'still-open');
    await h.flush(tester);
    expect(h.state.questions, hasLength(2));
    final request = h.state.questions.last;
    await h.clients.single.close();
    h.host.settle('settled');
    final next = await h.replace(tester, alreadyReady: true);
    expect(next.mux.pendingRequests, hasLength(1));
    expect(h.state.questions.map((q) => q.eventId), ['still-open']);
    expect(h.host.answers, isEmpty);
    expect(await h.chat.answer(request, const [QuestionAnswer('choice', custom: 'yes')]), isTrue);
    expect(h.host.answers.single['clientId'], 'client-2');
    expect(h.host.answers.single['eventId'], 'still-open');
    await h.flush(tester);
    expect(h.state.questions, isEmpty);
  });

  testWidgets('same client follow replacement preserves a currently pending question', (tester) async {
    final h = await _Harness.start(tester);
    h.host.ask('question', 'still-open');
    await h.flush(tester);
    final resync = h.chat.resync();
    await h.flush(tester);
    expect(await resync, isTrue);
    expect(h.state.questions.single.eventId, 'still-open');
    expect(h.host.answers, isEmpty);
  });

  testWidgets('the same pending form keeps its draft across replacement clients and submits on the last', (
    tester,
  ) async {
    final h = await _Harness.start(tester);
    h.host.ask('question', 'pending');
    await h.flush(tester);
    final original = h.state.questions.single;
    Widget page() => testApp(
      Scaffold(
        body: QuestionCard(request: h.state.questions.single, onAnswer: h.chat.answer),
      ),
    );
    await tester.pumpWidget(page());
    await tester.enterText(find.byType(TextField), 'unfinished');
    for (final ready in [true, false]) {
      await h.clients.last.close();
      final next = await h.replace(tester, alreadyReady: ready);
      expect((next.mux.pendingRequests.single as UserQuestionRequestedEvent).request, isNot(same(original)));
      await tester.pumpWidget(page());
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'unfinished');
      expect(h.host.answers, isEmpty);
    }
    await tester.tap(find.widgetWithText(FilledButton, '提交'));
    await h.flush(tester);
    expect(h.host.answers.single['clientId'], 'client-3');
    expect(h.state.questions, isEmpty);
  });

  testWidgets('an explicit approval form does not carry its selection into a replacement client', (tester) async {
    final h = await _Harness.start(tester);
    h.host.ask('question', 'pending', consent: true);
    await h.flush(tester);
    final old = h.state.questions.single;
    await h.clients.single.close();
    final next = await h.replace(tester, alreadyReady: true);
    expect(h.state.questions.single, isNot(same(old)));
    expect(h.state.questions.single, same((next.mux.pendingRequests.single as UserQuestionRequestedEvent).request));
    // The old button can still fire before the replacement frame paints.
    const answer = QuestionAnswer('choice', selected: ['Allow']);
    expect(await h.chat.answer(old, const [answer]), isFalse);
    expect(await h.chat.rejectQuestion(old), isFalse);
    expect(h.host.answers, isEmpty);
    expect(await h.chat.answer(h.state.questions.single, const [answer]), isTrue);
    expect(h.host.answers.single['clientId'], 'client-2');
    await h.flush(tester);
    expect(h.state.questions, isEmpty);
  });

  for (final change in ['host', 'form', 'call', 'withdraw', 'redelivery']) {
    testWidgets('a replacement never reuses a prior answer after changing the $change', (tester) async {
      final h = await _Harness.start(tester);
      h.host.ask('question', 'reused');
      await h.flush(tester);
      final old = h.state.questions.single;
      await h.clients.single.close();
      if (change == 'host') {
        h.container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
      }
      if (change == 'form') h.host.ask('question', 'reused', question: 'Delete?');
      if (change == 'call') h.host.ask('question', 'reused', callId: 'other');
      await h.replace(tester, alreadyReady: true);
      if (change == 'withdraw' || change == 'redelivery') {
        if (change == 'withdraw') h.host.settle('reused');
        h.host.ask('question', 'reused');
        await h.flush(tester);
      }
      expect(h.state.questions.single.eventId, old.eventId);
      expect(h.state.questions.single, isNot(same(old)), reason: 'a different request must not inherit the form');
      expect(await h.chat.answer(old, const [QuestionAnswer('choice', custom: 'yes')]), isFalse);
      expect(h.host.answers, isEmpty);
    });
  }

  for (final flush in [false, true]) {
    testWidgets('a reused approval ID cannot redirect an old card to another session (flushed: $flush)', (
      tester,
    ) async {
      final h = await _Harness.start(tester);
      h.host.ask('approval', 'a');
      await h.flush(tester);
      final old = h.state.approvals.single;
      h.host.settle('a');
      h.host.ask('approval', 'a', sessionId: 'other');
      if (flush) await h.flush(tester);
      await h.chat.respond(old, ApprovalDecision.allowOnce);
      await h.chat.respond(old, ApprovalDecision.reject);
      await h.chat.allowAll(old);
      await h.flush(tester);
      expect(h.host.answers, isEmpty);
      expect(h.state.autoApprove, isFalse);
      expect(h.state.approvals, isEmpty);
      final pending = h.clients.single.mux.pendingRequest('a') as ApprovalRequestedEvent;
      expect(pending.request.sessionId, 'other');
    });
  }

  testWidgets('a detached approval cannot enable auto approval on reconnect', (tester) async {
    final h = await _Harness.start(tester);
    h.host.ask('approval', 'a');
    await h.flush(tester);
    final old = h.state.approvals.single;
    h.container.updateOverrides([activeConnectionProvider.overrideWithValue(const AsyncData(null))]);
    await h.flush(tester);
    await h.chat.allowAll(old);
    expect(h.state.autoApprove, isFalse);
    await h.replace(tester, alreadyReady: true);
    expect(h.host.answers, isEmpty);
    expect(h.state.approvals.single.eventId, 'a');
  });

  testWidgets('Bot chat asks first, shares consent only with its DSH session, and can turn it off', (tester) async {
    usePhoneView(tester);
    final host = _Host();
    final client = host.client();
    await client.mux.ready();
    addTearDown(client.close);
    final team = sampleTeam();
    ((team['bots'] as List)[1] as Map)['sessionId'] = 's';
    final connection = HostConnection(client: client, isLocal: true);
    await tester.pumpWidget(
      goldenApp(
        home: const BotChatPage(botId: 'b2'),
        brightness: Brightness.light,
        overrides: dsBotOverrides(FakeDsBotTransport(team: team), connection: connection),
      ),
    );
    Future<void> settle() async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await settle();
    expect(host.follows, 0, reason: 'opening a Bot alone does not follow its ordinary chat history');
    host.ask('approval', 'other', sessionId: 'other');
    host.ask('approval', 'first');
    await settle();
    expect(find.byType(ApprovalCard), findsOneWidget);
    await tester.tap(find.text('本对话都允许'));
    await settle();
    expect(host.answers, isEmpty);
    await tester.tap(find.byKey(const ValueKey('risk-confirm')));
    await settle();
    expect(find.byType(AutoApprovePill), findsOneWidget);
    host.ask('approval', 'second');
    await settle();
    expect(host.answers.map((a) => a['eventId']), ['first', 'second']);
    expect(host.pending.keys, ['other']);
    await tester.tap(find.byType(AutoApprovePill));
    await settle();
    host.ask('approval', 'third');
    await settle();
    expect(find.byType(AutoApprovePill), findsNothing);
    expect(find.byType(ApprovalCard), findsOneWidget);
    expect(host.answers, hasLength(2));
    await tester.tap(find.text('拒绝'));
    await settle();
    expect(host.answers.last['eventId'], 'third');
    expect(host.pending.keys, ['other']);
  });

  for (final external in [false, true]) {
    testWidgets('the approval risk confirmation belongs to the original card (external: $external)', (tester) async {
      final granted = <ApprovalRequest>[];
      Widget page(String call) => testApp(
        Scaffold(
          body: ApprovalCard(
            request: ApprovalRequest(eventId: 'a', sessionId: 's', callId: call, toolName: 'bash'),
            onRespond: (_, _) async {},
            onAllowAll: external ? null : (request) async => granted.add(request),
            onAllowForSession: !external
                ? null
                : (request) async {
                    granted.add(request);
                    return null;
                  },
          ),
        ),
      );
      await tester.pumpWidget(page('old'));
      await tester.tap(external ? find.byKey(const ValueKey('approval-allow-session')) : find.text('本对话都允许'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(page('new'));
      await tester.tap(find.byKey(const ValueKey('risk-confirm')));
      await tester.pumpAndSettle();
      expect(granted, isEmpty);
    });
  }

  testWidgets('a withdrawn question cannot consume an answer before its card repaints', (tester) async {
    final h = await _Harness.start(tester);
    h.host.ask('question', 'old');
    await h.flush(tester);
    final request = h.state.questions.single;
    h.host.settle('old');
    expect(await h.chat.answer(request, const [QuestionAnswer('choice', custom: 'keep me')]), isFalse);
    expect(h.host.answers, isEmpty);
    await h.flush(tester);
    expect(h.state.questions, isEmpty);
  });

  testWidgets('a reused event ID on another session cannot consume an old rejection', (tester) async {
    final h = await _Harness.start(tester);
    h.host.ask('question', 'reused');
    await h.flush(tester);
    final request = h.state.questions.single;
    await h.clients.single.close();
    h.host.ask('question', 'reused', sessionId: 'other');
    final next = await h.replace(tester, alreadyReady: true);
    expect(h.state.questions, isEmpty);
    expect(await h.chat.rejectQuestion(request), isFalse);
    expect(h.host.answers, isEmpty);
    final pending = next.mux.pendingRequests.single as UserQuestionRequestedEvent;
    expect(pending.request.sessionId, 'other');
  });

  testWidgets('a failed answer leaves the open question retryable', (tester) async {
    final h = await _Harness.start(tester);
    h.host.ask('question', 'open');
    await h.flush(tester);
    final request = h.state.questions.single;
    final gate = h.host.answerGate = Completer<void>();
    const answers = [QuestionAnswer('choice', custom: 'keep me')];
    final attempt = h.chat.answer(request, answers);
    await tester.pump();
    gate.completeError(StateError('offline'));
    expect(await attempt, isFalse);
    expect(h.state.questions.single.eventId, 'open');
    h.host.answerGate = null;
    expect(await h.chat.answer(request, answers), isTrue);
    expect(h.host.answers, hasLength(2));
    await h.flush(tester);
    expect(h.state.questions, isEmpty);
  });

  for (final scenario in [
    'result first',
    'reply lost first',
    'unsettled',
    'replaced',
    'other turn',
    'different answer',
  ]) {
    testWidgets('a lost question reply is reconciled only with its own logged result ($scenario)', (tester) async {
      final h = await _Harness.start(tester);
      final link = h.host.links.single;
      final mux = h.clients.single.mux;
      link.item(link.follow, syncEvent('turn/start', 0, 1));
      link.item(link.follow, {
        'type': 'event',
        'event': {
          'type': 'tool/call',
          'seq': 1,
          'time': 1792700000001,
          'data': {
            'turn': 1,
            'step': 1,
            'callId': 'c',
            'name': 'ask_user_question',
            'arguments': jsonEncode({
              'questions': [
                {'id': 'choice', 'question': 'Choose', 'options': <Object?>[]},
              ],
            }),
          },
        },
      });
      h.host.ask('question', 'mine', callId: 'c');
      await h.flush(tester);
      final request = h.state.questions.single;
      final gate = h.host.answerGate = Completer<void>();
      const answer = QuestionAnswer('choice', custom: 'my draft');
      final attempt = h.chat.answer(request, const [answer]);
      await tester.pump();
      // The gateway sends cancellation only to the other clients. This
      // client's HTTP receipt may be lost even with its mux still online.
      if (scenario != 'unsettled') h.host.pending.remove('mine');
      Future<void> loseReply() async {
        gate.completeError(const DshTransportException('lost receipt'));
        expect(await attempt, isFalse);
        await h.flush(tester);
      }

      if (scenario != 'result first') await loseReply();
      expect(h.state.questions.single, same(request));
      if (scenario == 'replaced') {
        h.host.settle('mine');
        h.host.ask('question', 'mine', callId: 'c');
      }
      if (scenario != 'unsettled') {
        final saved = scenario == 'different answer' ? const QuestionAnswer('choice', custom: 'from PC') : answer;
        link.item(link.follow, {
          'type': 'event',
          'event': {
            'type': 'tool/result',
            'seq': 2,
            'time': 1792700000002,
            'data': {
              'turn': scenario == 'other turn' ? 2 : 1,
              'step': 1,
              'message': {
                'role': 'tool',
                'toolCallId': 'c',
                'content': [
                  {
                    'type': 'text',
                    'text': jsonEncode({
                      'answers': [saved.toJson()],
                    }),
                  },
                ],
              },
            },
            'surfaceOp': 'append',
            'sourceEventSeqs': [1],
          },
        });
        await h.flush(tester);
      }
      if (scenario == 'result first') await loseReply();
      await h.flush(tester);
      if (const ['unsettled', 'replaced', 'other turn'].contains(scenario)) {
        expect(h.state.questions.single.eventId, 'mine');
        expect(h.state.questions.single, scenario == 'replaced' ? isNot(same(request)) : same(request));
        expect(mux.pendingRequests, hasLength(1));
      } else {
        expect(h.state.singleQuestion, isNull, reason: 'the next ordinary text must not be captured');
        expect(mux.pendingRequests, isEmpty, reason: 'reopening should not replay the settled request');
      }
      expect(h.state.pending.map((p) => p.text), [if (scenario == 'different answer') 'my draft']);
      expect(h.host.answers, hasLength(1));
    });
  }

  testWidgets('a card and composer cannot settle the same question twice', (tester) async {
    final h = await _Harness.start(tester);
    h.host.ask('question', 'choice');
    await h.flush(tester);
    final request = h.state.questions.single;
    final gate = h.host.answerGate = Completer<void>();
    final card = h.chat.answer(request, const [
      QuestionAnswer('choice', selected: ['blue']),
    ]);
    final typed = h.chat.answer(request, const [QuestionAnswer('choice', custom: 'keep me')]);
    final declined = h.chat.rejectQuestion(request);
    await tester.pump();
    gate.complete();
    expect(await card, isTrue);
    expect(await typed, isFalse);
    expect(await declined, isFalse);
    expect(h.host.answers, hasLength(1));
    expect(h.host.answers.single['outcome'], {
      'kind': 'result',
      'value': {
        'answers': [
          {
            'id': 'choice',
            'selected': ['blue'],
          },
        ],
      },
    });
    await h.flush(tester);
    expect(h.state.questions, isEmpty);
  });

  testWidgets('same Host replacement preserves explicit conversation auto approval', (tester) async {
    final h = await _Harness.start(tester);
    h.chat.setAutoApprove(true);
    await h.clients.single.close();
    await h.replace(tester, alreadyReady: true);
    expect(h.state.autoApprove, isTrue);
    h.host.ask('approval', 'current');
    await h.flush(tester);
    expect(h.host.answers.single['eventId'], 'current');
    expect(h.host.answers.single['outcome'], {'kind': 'result', 'value': 'allowed-once'});
  });
}

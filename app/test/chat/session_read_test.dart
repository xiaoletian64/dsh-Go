import 'dart:async';

import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/notify_state.dart';
import 'package:dsh_app/state/session_attention_state.dart';
import 'package:dsh_app/state/session_read_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart' show StateProvider;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';

class _ReadyMux extends Fake implements DshMux {
  @override
  MuxGeneration? generation = const MuxGeneration(1, 'test', '/work');
  final events = StreamController<DshConnectionState>.broadcast(sync: true);
  void setGeneration(int index) {
    generation = index == 0 ? null : MuxGeneration(index, 'test', '/work');
    events.add(state);
  }

  @override
  Stream<DshConnectionState> get states => events.stream;
  @override
  DshConnectionState get state => generation == null ? DshConnectionState.reconnecting : DshConnectionState.connected;
}

class _Local extends LocalConnectionController {
  _Local(this.client);
  final DshClient client;
  @override
  Future<HostConnection?> build() async => HostConnection(client: client, isLocal: true);
}

class _Reader extends Fake implements DshClient {
  _Reader() {
    addTearDown(feed.close);
    addTearDown(mux.events.close);
  }

  @override
  final _ReadyMux mux = _ReadyMux();
  final feed = StreamController<Map<String, SessionReadState>>.broadcast(sync: true);
  final marks = <(String, int, bool)>[];

  SessionReadingSource get source =>
      (client: this, generation: const MuxGeneration(1, 'test', '/work'), identity: null);

  @override
  Stream<Map<String, SessionReadState>> watchSessionReading() => feed.stream;

  @override
  Future<void> acknowledgeSession(String id, int throughTurn, {bool clearManual = false}) async {
    marks.add((id, throughTurn, clearManual));
  }
}

ChatState _body(int turn, {bool running = false}) => ChatState(
  loading: false,
  running: running,
  turns: [
    TurnTrace(
      turn: turn,
      startSeq: 1,
      start: DateTime(2026),
      end: running ? null : DateTime(2026, 1, 2),
      spans: const [],
    ),
  ],
);

SessionSummary _session(String id, {bool running = false}) => SessionSummary(
  sessionId: id,
  updatedAt: DateTime(2026),
  running: running,
  blank: false,
  agentAvailable: running,
  projections: SessionProjections(1, {'title': id}),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a drawer opened first waits for a connection without starting one', (tester) async {
    final reader = _Reader();
    final c = ProviderContainer(
      overrides: [
        localConnectionProvider.overrideWith(() => _Local(reader)),
        readListIdentityProvider.overrideWithValue(null),
      ],
    );
    addTearDown(c.dispose);
    c.listen(sessionReadingProvider, (_, _) {});
    await tester.pump(Duration.zero);
    expect(c.exists(activeConnectionProvider), isFalse);
    expect(reader.feed.hasListener, isFalse);
    c.listen(activeConnectionProvider, (_, _) {});
    await tester.pump(Duration.zero);
    await tester.pump(Duration.zero);
    expect(reader.feed.hasListener, isTrue);
    reader.feed.add({'a': const SessionReadState(completedTurn: 1, readTurn: 0)});
    await tester.pump(Duration.zero);
    expect(c.read(sessionReadingProvider)?['a']?.unread, isTrue);
  });

  testWidgets('Host marks override local timestamps, not running or current-session indicators', (tester) async {
    final reader = _Reader();
    final h = ChatHarness(session: 'open', extra: [sessionReadingSourceProvider.overrideWithValue(reader.source)]);
    h.sessions.listed = [_session('a'), _session('open'), _session('busy', running: true)];
    final c = ProviderContainer(overrides: h.overrides);
    addTearDown(c.dispose);
    c.listen(unreadSessionIdsProvider, (_, _) {});
    await c.read(sessionsProvider.future);
    await tester.pump(Duration.zero);
    c.read(drawerSeenProvider.notifier).markSeen('a');
    const unseen = SessionReadState(completedTurn: 3, readTurn: 2);
    reader.feed.add({'a': unseen, 'open': unseen, 'busy': unseen});
    await tester.pump(Duration.zero);
    expect(c.read(sessionReadingProvider)?['a']?.unread, isTrue);
    expect(c.read(sessionsProvider).requireValue, hasLength(3));
    expect(c.read(unreadSessionIdsProvider), {'a'});
    reader.feed.add({'a': const SessionReadState(completedTurn: 3, readTurn: 3)});
    await tester.pump(Duration.zero);
    expect(c.read(unreadSessionIdsProvider), isEmpty);
    reader.feed.add({'a': const SessionReadState(completedTurn: 3, readTurn: 3, manualUnread: true)});
    await tester.pump(Duration.zero);
    expect(c.read(unreadSessionIdsProvider), {'a'});
    expect(reader.marks, isEmpty);
    expect(h.controllers, isEmpty, reason: 'the drawer must not wake a chat');
  });

  testWidgets('only a visible, synced transcript acknowledges an observed completion', (tester) async {
    final reader = _Reader();
    final h = ChatHarness(
      session: 'a',
      states: {'a': _body(2)},
      extra: [sessionReadingSourceProvider.overrideWithValue(reader.source)],
    );
    final c = ProviderContainer(overrides: h.overrides);
    addTearDown(c.dispose);
    c.listen(sessionReadReceiptProvider('a'), (_, _) {});
    reader.feed.add({'a': const SessionReadState(completedTurn: 3, readTurn: 2)});
    await tester.pump(Duration.zero);
    expect(reader.marks, isEmpty, reason: 'the completion is ahead of the transcript');
    final chat = h.controllers['a']!;
    chat.emit(_body(3, running: true));
    await tester.pump(Duration.zero);
    expect(reader.marks, isEmpty);
    c.read(appForegroundProvider.notifier).set(false);
    chat.emit(_body(3));
    await tester.pump(Duration.zero);
    expect(reader.marks, isEmpty, reason: 'background completion');
    c.read(appForegroundProvider.notifier).set(true);
    await tester.pump(Duration.zero);
    await tester.pump(Duration.zero);
    expect(reader.marks, [('a', 3, false)]);
    reader.feed.add({'a': const SessionReadState(completedTurn: 3, readTurn: 3, manualUnread: true)});
    await tester.pump(Duration.zero);
    expect(reader.marks, hasLength(1), reason: 'a newer manual reminder stays intact');
    reader.feed.add({'a': const SessionReadState(completedTurn: 4, readTurn: 3, manualUnread: true)});
    chat.emit(_body(5, running: true));
    await tester.pump(Duration.zero);
    await tester.pump(Duration.zero);
    expect(reader.marks.last, ('a', 4, false), reason: 'a later start also proves the previous completion');
  });

  testWidgets('entry clears a manual reminder only after the page displays the right turn', (tester) async {
    final reader = _Reader();
    final h = ChatHarness(session: 'a', extra: [sessionReadingSourceProvider.overrideWithValue(reader.source)]);
    final c = ProviderContainer(overrides: h.overrides);
    addTearDown(c.dispose);
    c.listen(sessionReadReceiptProvider('a'), (_, _) {});
    reader.feed.add({'a': const SessionReadState(completedTurn: 1, readTurn: 1, manualUnread: true)});
    await tester.pump(Duration.zero);
    expect(reader.marks, isEmpty);
    h.controllers['a']!.emit(_body(1));
    await tester.pump(Duration.zero);
    await tester.pump(Duration.zero);
    expect(reader.marks, [('a', 1, true)]);
  });

  testWidgets('an empty baseline settles entry before a peer adds a turn-zero reminder', (tester) async {
    final reader = _Reader();
    final h = ChatHarness(session: 'a', extra: [sessionReadingSourceProvider.overrideWithValue(reader.source)]);
    final c = ProviderContainer(overrides: h.overrides);
    addTearDown(c.dispose);
    c.listen(sessionReadReceiptProvider('a'), (_, _) {});
    reader.feed.add({});
    // The second device acts before the next paint.
    reader.feed.add({'a': const SessionReadState(completedTurn: 0, readTurn: 0, manualUnread: true)});
    await tester.pump(Duration.zero);
    expect(reader.marks, isEmpty);
  });

  testWidgets('a host change before paint discards the old receipt and old baseline', (tester) async {
    final a = _Reader(), b = _Reader();
    final host = StateProvider<_Reader>((_) => a);
    final h = ChatHarness(
      session: 'a',
      states: {'a': _body(2)},
      extra: [sessionReadingSourceProvider.overrideWith((ref) => ref.watch(host).source)],
    );
    final c = ProviderContainer(overrides: h.overrides);
    addTearDown(c.dispose);
    c.listen(sessionReadReceiptProvider('a'), (_, _) {});
    a.feed.add({'a': const SessionReadState(completedTurn: 2, readTurn: 1)});
    c.read(host.notifier).state = b;
    await tester.pump(Duration.zero);
    expect(c.read(sessionReadingProvider), isNull);
    expect(a.marks, isEmpty);
    expect(b.marks, isEmpty);
    b.feed.add({'a': const SessionReadState(completedTurn: 2, readTurn: 2)});
    await tester.pump(Duration.zero);
    expect(b.marks, isEmpty);
  });

  testWidgets('reconnecting the open chat preserves manual unread from another device', (tester) async {
    final reader = _Reader();
    final h = ChatHarness(session: 'a', states: {'a': _body(2)});
    final c = ProviderContainer(
      overrides: [
        for (final override in h.overrides)
          if (override.origin != activeConnectionProvider) override,
        activeConnectionProvider.overrideWith((_) => AsyncData(HostConnection(client: reader, isLocal: true))),
        readListIdentityProvider.overrideWithValue(null),
      ],
    );
    addTearDown(c.dispose);
    c.listen(activeConnectionProvider, (_, _) {});
    c.listen(sessionReadReceiptProvider('a'), (_, _) {});
    await tester.pump(Duration.zero);
    expect(c.read(sessionReadingSourceProvider)?.generation.number, 1);
    const reminder = {'a': SessionReadState(completedTurn: 2, readTurn: 2, manualUnread: true)};
    reader.feed.add({'a': const SessionReadState(completedTurn: 2, readTurn: 2)});
    await tester.pump(Duration.zero);
    reader.feed.add(reminder);
    await tester.pump(Duration.zero);
    expect(reader.marks, isEmpty);
    reader.mux.setGeneration(0);
    await tester.pump(Duration.zero);
    await tester.pump(Duration.zero);
    expect(c.read(sessionReadingSourceProvider), isNull);
    reader.mux.setGeneration(2);
    await tester.pump(Duration.zero);
    await tester.pump(Duration.zero);
    expect(c.read(sessionReadingSourceProvider)?.generation.number, 2);
    reader.feed.add(reminder);
    await tester.pump(Duration.zero);
    await tester.pump(Duration.zero);
    expect(c.read(sessionReadingProvider)?['a']?.manualUnread, true);
    expect(reader.marks, isEmpty, reason: 'the user never left');
  });
}

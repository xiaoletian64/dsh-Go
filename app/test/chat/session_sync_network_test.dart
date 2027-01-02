import 'dart:async';
import 'dart:io';

import 'package:dsh_app/state/agent_backend_state.dart' show activeAgentBackendProvider;
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart' show currentSessionProvider;
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/session_sync_host.dart';

// Only the recovery deadline is controlled; socket I/O and all other timers
// remain real. Timer's factory supplies a callback bound to the creating Zone.
class _RecoveryDeadline implements Timer {
  _RecoveryDeadline(this.callback);
  final void Function() callback;
  bool _active = true;
  int _tick = 0;

  @override
  bool get isActive => _active;
  @override
  int get tick => _tick;
  @override
  void cancel() => _active = false;

  void fire() {
    if (!_active) throw StateError('recovery deadline was already cancelled');
    _active = false;
    _tick = 1;
    callback();
  }
}

class _SshHost extends ActiveHostController {
  @override
  HostRef build() => const HostRef.ssh('fixture');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Future<void> scenario(Future<void> Function(SyncHarness h) run, {ReplyHold? hold, bool initialSnapshot = true}) =>
      HttpOverrides.runWithHttpOverrides(() async {
        final h = await SyncHarness.start(hold: hold, initialSnapshot: initialSnapshot);
        try {
          await run(h);
        } finally {
          await h.close();
        }
      }, RealSyncHttp());

  test(
    'fresh snapshot permits stop and preserves inbox wake order',
    () => scenario((h) async {
      final stop = h.chat.cancel();
      await waitSync(() => h.methods.contains('session/cancel'), 'stop request');
      expect(h.methods, ['session/cancel']);
      final follow = h.follows.last;
      follow.socket.item(follow.id, syncEvent('turn/end', 1, 1));
      await stop;
      expect(h.methods, ['session/cancel', 'session/updateQueue', 'session/prompt']);
    }),
  );

  for (final phase in [
    'terminal-follow-error',
    'same-generation-follow-retry',
    'new-mux-ready-snapshot-held',
    'websocket-refused-http-live',
  ]) {
    for (final action in ['cancel', 'sendNow', 'interrupt', 'steer', 'withdraw']) {
      test(
        '$phase blocks new $action before any write RPC',
        () => scenario((h) async {
          await h.enter(phase);
          expect(h.state.controlReady, isFalse);
          final prompt = h.state.pending.single;
          switch (action) {
            case 'cancel':
              expect(await h.chat.cancel(), isEmpty);
            case 'sendNow':
              expect(await h.chat.sendNow(prompt), isEmpty);
            case 'interrupt':
              expect(await h.chat.send('interrupt', mode: SendMode.interrupt), isFalse);
            case 'steer':
              expect(await h.chat.steerQueued(prompt), isFalse);
            case 'withdraw':
              expect(await h.chat.withdrawQueued(prompt), isFalse);
          }
          expect(h.methods, isEmpty);
          syncTrace('$phase/$action', h.fact());
        }),
      );
    }
  }

  for (final phase in ['same-generation-follow-retry', 'terminal-follow-error']) {
    test('an SSH network switch replaces a silent $phase once without replaying commands', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final kicks = StreamController<void>.broadcast(sync: true);
        final h = await SyncHarness.start(
          overrides: [
            activeHostProvider.overrideWith(_SshHost.new),
            networkKicksProvider.overrideWithValue(kicks.stream),
          ],
        );
        try {
          h.container.read(currentSessionProvider.notifier).select('S');
          kicks.add(null);
          expect(h.client.mux.generation!.number, 1);
          await h.enter(phase);
          h.followMode = 'hold';
          final next = h.client.mux.generations.first;
          kicks.add(null);
          kicks.add(null);
          if (phase == 'terminal-follow-error') {
            await waitSync(() => h.follows.length == 7, 'reopened follow after exhausting retries');
          }
          h.followMode = 'snapshot';
          await next.timeout(const Duration(seconds: 10));
          await waitSync(() => h.state.controlReady, 'fresh follow after switching networks');
          expect(h.client.mux.generation!.number, 2);
          expect(h.observedTurns, [1, 2]);
          expect(h.methods, isEmpty);
        } finally {
          await h.close();
          await kicks.close();
        }
      }, RealSyncHttp());
    });
  }

  test('#4567 manual SSH retry can replace a half-open mux even without a network notification', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final h = await SyncHarness.start(
        initialSnapshot: false,
        overrides: [
          activeHostProvider.overrideWith(_SshHost.new),
          hostLinkProvider.overrideWith((_, _) => null),
          networkKicksProvider.overrideWithValue(const Stream<void>.empty()),
        ],
      );
      try {
        h.container.read(currentSessionProvider.notifier).select('S');
        final generation = h.client.mux.generation;
        final recovery = h.chat.resync();
        await waitSync(() => h.follows.length == 2, 'a fresh follow first tries the existing socket');
        expect(h.client.mux.generation, same(generation));
        h.followMode = 'snapshot';
        expect(await recovery, isTrue);
        expect(h.client.mux.generation!.number, 2);
        expect(h.follows, hasLength(3));
        expect(h.state.controlReady, isTrue);
        expect(h.methods, isEmpty);
      } finally {
        await h.close();
      }
    }, RealSyncHttp());
  });

  test('#4567 a smaller SSH follow gets a fresh deadline without incrementing retry', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final kicks = StreamController<void>.broadcast(sync: true);
      final deadlines = <_RecoveryDeadline>[];
      var capture = false;
      final h = await runZoned(
        () => SyncHarness.start(
          initialSnapshot: false,
          overrides: [
            activeHostProvider.overrideWith(_SshHost.new),
            networkKicksProvider.overrideWithValue(kicks.stream),
          ],
        ),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            if (capture && duration == const Duration(seconds: 5)) {
              final timer = _RecoveryDeadline(callback);
              deadlines.add(timer);
              return timer;
            }
            return parent.createTimer(zone, duration, callback);
          },
        ),
      );
      try {
        h.container.read(currentSessionProvider.notifier).select('S');
        final generation = h.client.mux.generation;
        final first = h.follows.single;
        final old = h.state.syncProgress!.epoch;
        capture = true;
        kicks.add(null);
        kicks.add(null);
        expect(deadlines.single.isActive, isTrue, reason: 'repeat connectivity events cannot postpone recovery');
        first.socket.send({
          'type': 'error',
          'streamId': first.id,
          'error': {'code': 'RESPONSE_TOO_LARGE', 'message': 'reduce the follow window'},
        });
        await waitSync(() => h.follows.length == 2, 'smaller follow opened');
        expect(h.state.syncProgress!.epoch, isNot(same(old)));
        expect(h.state.syncProgress!.retry, 0);
        expect(deadlines.first.isActive, isFalse, reason: 'the first deadline must not reset the new follow');
        expect(h.client.mux.generation, same(generation));
        expect(deadlines, hasLength(2));
        capture = false;
        final next = h.client.mux.generations.first;
        h.followMode = 'snapshot';
        deadlines.last.fire();
        await next.timeout(const Duration(seconds: 10));
        await waitSync(() => h.state.controlReady, 'a genuinely silent replacement must still recover');
        expect(h.client.mux.generation!.number, 2);
        expect(h.methods, isEmpty);
      } finally {
        capture = false;
        await h.close();
        await kicks.close();
      }
    }, RealSyncHttp());
  });

  test('#4567 an SSH follow behind an agent cannot reset their shared mux', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final kicks = StreamController<void>.broadcast(sync: true);
      final deadlines = <_RecoveryDeadline>[];
      var capture = false;
      final h = await runZoned(
        () => SyncHarness.start(
          initialSnapshot: false,
          overrides: [
            activeHostProvider.overrideWith(_SshHost.new),
            networkKicksProvider.overrideWithValue(kicks.stream),
            activeAgentBackendProvider.overrideWith((_) => 'codex'),
          ],
        ),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            if (capture && duration == const Duration(seconds: 5)) {
              final timer = _RecoveryDeadline(callback);
              deadlines.add(timer);
              return timer;
            }
            return parent.createTimer(zone, duration, callback);
          },
        ),
      );
      try {
        h.container.read(currentSessionProvider.notifier).select('S');
        final generation = h.client.mux.generation;
        capture = true;
        kicks.add(null);
        expect(h.container.exists(activeAgentBackendProvider), isFalse, reason: 'a kick must not start an agent');
        expect(h.container.read(activeAgentBackendProvider), 'codex');
        deadlines.single.fire();
        expect(h.client.mux.generation, same(generation));
        kicks.add(null);
        expect(deadlines, hasLength(1), reason: 'the hidden native session is no longer selected');
      } finally {
        capture = false;
        await h.close();
        await kicks.close();
      }
    }, RealSyncHttp());
  });

  test(
    'manual recovery joins a replacement socket already waiting for ready',
    () => scenario((h) async {
      final opened = Completer<void>();
      final ready = Completer<void>();
      h.host.beforeEventsReady = () {
        if (!opened.isCompleted) opened.complete();
        return ready.future;
      };
      h.backendRun = 2;
      h.client.mux.reconnect();
      await opened.future.timeout(const Duration(seconds: 3));
      expect(h.client.mux.state, DshConnectionState.reconnecting);
      expect(h.client.mux.waitingToRetry, isFalse);
      final recovery = h.chat.resync();
      ready.complete();
      expect(await recovery, isTrue);
      expect(h.host.sockets, hasLength(2));
      expect(h.observedTurns, [1, 2]);
      expect(h.state.controlReady, isTrue);
      expect(h.state.streamLost, isFalse);
    }),
  );

  test(
    'manual recovery actually reopens a failed follow without resetting the mux',
    () => scenario((h) async {
      await h.enter('terminal-follow-error');
      h.followMode = 'hold';
      final generation = h.client.mux.generation;
      final recovery = h.chat.resync();
      expect(h.state.resyncing, isTrue);
      expect(h.state.streamLost, isFalse);
      expect(h.state.syncError, isNull);
      expect(h.state.error, isNull);
      expect(identical(recovery, h.chat.resync()), isTrue, reason: 'one bounded recovery in flight');
      await waitSync(() => h.follows.length == 7, 'fresh follow');
      expect(h.state.controlReady, isFalse);
      expect(h.observedTurns, [1]);
      h.follows.last.socket.item(h.follows.last.id, syncSnapshot(2));
      expect(await recovery, isTrue);
      expect(h.state.controlReady, isTrue);
      expect(h.observedTurns, [1, 2]);
      expect(h.state.pending.single.inboxId, 'queue-run-2');
      expect(identical(generation, h.client.mux.generation), isTrue);
      final stop = h.chat.cancel();
      await waitSync(() => h.methods.contains('session/cancel'), 'stop after recovery');
      final follow = h.follows.last;
      follow.socket.item(follow.id, syncEvent('turn/end', 3, 2));
      await stop;
      expect((h.boundary[1]['request'] as Map)['itemId'], 'queue-run-2');
    }),
  );

  for (final defect in ['normal-end', 'revision-gap', 'durable-gap']) {
    test(
      '$defect revokes controls until a new complete snapshot',
      () => scenario((h) async {
        h.followMode = 'hold';
        final old = h.follows.last;
        switch (defect) {
          case 'normal-end':
            old.socket.send({'type': 'end', 'streamId': old.id});
          case 'revision-gap':
            old.socket.item(old.id, {
              'type': 'assistant-stream',
              'frame': {'type': 'start', 'attemptId': 'a', 'revision': 2, 'turn': 1, 'step': 1},
            });
          case 'durable-gap':
            old.socket.item(old.id, syncEvent('turn/start', 2, 2));
        }
        await waitSync(() => !h.state.controlReady, 'immediate revocation');
        await h.chat.cancel();
        expect(h.methods, isEmpty);
        await waitSync(() => h.follows.length == 2, 'reopened follow');
        expect(h.state.controlReady, isFalse);
        h.follows.last.socket.item(h.follows.last.id, syncSnapshot(2));
        await waitSync(() => h.state.controlReady, 'fresh applied snapshot');
        expect(h.observedTurns, [1, 2]);
      }),
    );
  }

  for (final action in ['cancel', 'sendNow', 'interrupt']) {
    test('same-mux follow retirement stops old $action continuation', () async {
      final hold = ReplyHold()..arm(action == 'sendNow' ? 'session/updateQueue' : 'session/cancel');
      await scenario((h) async {
        final Future<Object?> operation = switch (action) {
          'cancel' => h.chat.cancel(),
          'sendNow' => h.chat.sendNow(h.state.pending.single),
          _ => h.chat.send('interrupt', mode: SendMode.interrupt),
        };
        await hold.received!.future;
        await h.enter('same-generation-follow-retry', unchangedInbox: false);
        hold.finish();
        await operation;
        expect(h.methods, [action == 'sendNow' ? 'session/updateQueue' : 'session/cancel']);
        expect(h.state.controlReady, isFalse);
        expect(h.state.stopping, isFalse);
      }, hold: hold);
    });
  }

  for (final reconnect in [false, true]) {
    final recoveryMode = reconnect ? 'mux reconnect' : 'manual resync';
    test('history repair blocks controls but a held old page cannot block or overwrite $recoveryMode', () async {
      final hold = ReplyHold()..arm('session/page');
      await scenario((h) async {
        await h.enter('new-mux-ready-snapshot-held');
        h.host.handlers['session/page'] = (args) => {
          'ok': true,
          'value': {
            'records': [syncEvent('turn/end', 1, 1), syncEvent('turn/start', 2, 2)],
            'hasMore': false,
          },
        };
        final pending = h.follows.last;
        pending.socket.item(pending.id, {
          ...syncSnapshot(2),
          'cursor': 3,
          'records': [syncEvent('step/start', 3, 2)],
        });
        await hold.received!.future;
        expect(h.state.controlReady, isFalse);
        await h.chat.cancel();
        expect(h.methods, ['session/page']);
        final recovery = reconnect ? null : h.chat.resync();
        if (reconnect) await pending.socket.ws.close(1001, 'loss during history repair');
        await waitSync(() => h.follows.length == 3, 'replacement follow');
        h.follows.last.socket.item(h.follows.last.id, {
          ...syncSnapshot(2),
          'projections': {
            'asOfSeq': 2,
            'values': {
              'inbox': {
                'next-turn': [syncItem('replacement')],
                'next-step': <Object?>[],
              },
            },
          },
        });
        if (recovery != null) expect(await recovery, isTrue);
        await waitSync(() => h.state.controlReady, 'replacement applied before old page arrives');
        expect(h.state.pending.single.inboxId, 'replacement');
        hold.finish();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(h.state.controlReady, isTrue);
        expect(h.state.pending.single.inboxId, 'replacement');
      }, hold: hold);
    });
  }

  test(
    'first ordinary message waits for initial snapshot and uses its real running state',
    () => scenario((h) async {
      final sent = h.chat.send('first message');
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(h.methods, isEmpty);
      h.follows.last.socket.item(h.follows.last.id, {
        ...syncSnapshot(1),
        'cursor': -1,
        'records': <Object?>[],
        'projections': {
          'asOfSeq': -1,
          'values': {
            'inbox': {'next-turn': <Object?>[], 'next-step': <Object?>[]},
          },
        },
      });
      expect(await sent, isTrue);
      expect(h.methods, ['session/prompt']);
      expect((h.boundary.single['request'] as Map)['mode'], 'queue');
    }, initialSnapshot: false),
  );

  test(
    'manual recovery deadline releases the button while its follow can still recover',
    () => scenario((h) async {
      h.followMode = 'hold';
      final deadlines = <_RecoveryDeadline>[];
      var capturing = true;
      late final Future<bool> recovery;
      try {
        recovery = runZoned<Future<bool>>(
          h.chat.resync,
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              if (capturing && duration == const Duration(seconds: 10)) {
                final timer = _RecoveryDeadline(callback);
                deadlines.add(timer);
                return timer;
              }
              return parent.createTimer(zone, duration, callback);
            },
          ),
        );
      } finally {
        // Inherited async continuations must delegate every later timer.
        capturing = false;
      }
      expect(deadlines, hasLength(1), reason: 'only the synchronous recovery timeout');
      await waitSync(() => h.follows.length == 2, 'recovery follow');
      final pending = h.follows.last;
      expect(h.state.controlReady, isFalse);
      expect(deadlines.single.isActive, isTrue);
      deadlines.single.fire();
      expect(await recovery, isFalse);
      expect(h.state.controlReady, isFalse);
      expect(h.state.resyncing, isFalse);
      expect(h.state.syncing, isTrue);
      expect(h.state.streamLost, isFalse);
      expect(
        pending.socket.received.any((frame) => frame['type'] == 'cancel' && frame['streamId'] == pending.id),
        isFalse,
      );
      pending.socket.item(pending.id, syncSnapshot(2));
      await waitSync(() => h.state.controlReady, 'late recovery snapshot');
      expect(h.observedTurns, [1, 2]);
    }),
    timeout: const Timeout(Duration(seconds: 20)),
  );
  test('immediate epoch revocation blocks controls even before a UI sync event', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      SessionFollowEpoch? epoch;
      final h = await SyncHarness.start(
        observe: (event) {
          if (event is SessionSnapshotEvent) epoch = event.followEpoch;
        },
      );
      try {
        expect(h.state.controlReady, isTrue);
        epoch!.retire();
        expect(h.state.controlReady, isTrue, reason: 'The queued UI notification has not run');
        await h.chat.cancel();
        expect(h.methods, isEmpty);
      } finally {
        await h.close();
      }
    }, RealSyncHttp());
  });

  test(
    'first-message wait retires when its connection is removed',
    () => scenario((h) async {
      final sent = h.chat.send('keep the original draft');
      h.container.updateOverrides([activeConnectionProvider.overrideWithValue(const AsyncData(null))]);
      await h.container.pump();
      expect(await sent, isFalse);
      expect(h.methods, isEmpty);
    }, initialSnapshot: false),
  );
  test('snapshot queued before a reconnect cannot adopt its replacement mux', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      late SyncHarness h;
      var disconnectedAtDelivery = false;
      h = await SyncHarness.start(
        initialSnapshot: false,
        observe: (event) {
          if (event is SessionSnapshotEvent && !disconnectedAtDelivery) {
            disconnectedAtDelivery = true;
            // Deterministically lose the mux between watch emission and the
            // controller's delivery, while the old token's event is queued.
            h.client.mux.reconnect();
          }
        },
      );
      final readyStates = <bool>[];
      final subscription = h.container.listen(chatProvider('S'), (_, next) {
        readyStates.add(next.controlReady);
      });
      try {
        h.follows.last.socket.item(h.follows.last.id, syncSnapshot(1));
        await waitSync(
          () => h.client.mux.generation?.number == 2 && h.follows.length == 2,
          'new mux with held snapshot',
        );
        expect(readyStates, isNot(contains(true)));
        expect(h.observedTurns, isEmpty);
        expect(h.state.controlReady, isFalse);
        await h.chat.cancel();
        expect(h.methods, isEmpty);
        h.follows.last.socket.item(h.follows.last.id, syncSnapshot(2));
        await waitSync(() => h.state.controlReady, 'replacement baseline');
        expect(h.observedTurns, [1, 2]);
      } finally {
        subscription.close();
        await h.close();
      }
    }, RealSyncHttp());
  });
}

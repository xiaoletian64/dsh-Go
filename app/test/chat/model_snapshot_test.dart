import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/pending_notice_harness.dart';

const _low = {'provider': 'desktop', 'model': 'flash', 'reasoningEffort': 'low'};
const _high = {'provider': 'desktop', 'model': 'flash', 'reasoningEffort': 'high'};
const _off = {'provider': 'other', 'model': 'pro', 'reasoningEffort': 'off'};

SessionSnapshotEvent _snapshot({
  required int cursor,
  bool resync = false,
  int? asOfSeq,
  Map<String, String>? next,
  Map<String, String>? lastUsed,
  Map<String, String>? recorded,
}) => SessionSnapshotEvent.fromJson('s', {
  'cursor': cursor,
  'header': {'id': 's', 'createdAt': 1792700000000},
  'records': [
    if (recorded != null)
      {
        'event': {'seq': cursor, 'type': 'model/selection', 'time': 1792700000000, 'data': recorded},
      },
  ],
  'projections': {
    'asOfSeq': asOfSeq ?? cursor,
    'values': {
      if (next != null || lastUsed != null) 'modelSelection': {'next': next, 'lastUsed': lastUsed},
    },
  },
}, isResync: resync);

void main() {
  for (final resync in [true, false]) {
    testWidgets('failed choice restores a concurrent desktop update (resync=$resync)', (tester) async {
      final h = PendingNoticeHarness();
      addTearDown(h.dispose);
      h.client.events.add(_snapshot(cursor: 1, next: _low));
      await h.settle(tester);
      final changing = h.chat.setModel(ModelSelection.fromJson(_off)!);
      if (resync) {
        h.client.events.add(_snapshot(cursor: 2, resync: true, next: _high));
      } else {
        h.seq = 1;
        h.log('model/selection', _high);
      }
      await h.settle(tester);
      expect(h.state.model?.toJson(), _off);
      h.client.modelChange.completeError(const DshRemoteException('session/agent-busy', 'busy'));
      expect(await changing, isFalse);
      expect(h.state.model?.toJson(), _high);
    });
  }

  testWidgets('replayed older model events cannot replace a newer snapshot', (tester) async {
    final h = PendingNoticeHarness();
    addTearDown(h.dispose);
    h.client.events.add(_snapshot(cursor: 3, next: _high));
    h.log('model/selection', _low);
    await h.settle(tester);
    expect(h.state.model?.toJson(), _high);
  });

  testWidgets('opening a conversation uses the next request settings over historical choices', (tester) async {
    final h = PendingNoticeHarness();
    addTearDown(h.dispose);
    h.client.events.add(_snapshot(cursor: 4, recorded: _low, next: _high, lastUsed: _low));
    await h.settle(tester);
    expect(h.state.model?.toJson(), _high);
  });

  testWidgets('reconnect picks up desktop effort, route and last-used fallback without a new selection event', (
    tester,
  ) async {
    final h = PendingNoticeHarness();
    addTearDown(h.dispose);
    h.client.events.add(_snapshot(cursor: 1, next: _low));
    await h.settle(tester);
    expect(h.state.model?.toJson(), _low);

    h.client.events.add(_snapshot(cursor: 2, resync: true, next: _high, lastUsed: _low));
    await h.settle(tester);
    expect(h.state.model?.toJson(), _high);
    h.client.events.add(_snapshot(cursor: 3, resync: true, lastUsed: _off));
    await h.settle(tester);
    expect(h.state.model?.toJson(), _off);

    h.client.events.add(_snapshot(cursor: 4, resync: true));
    await h.settle(tester);
    expect(h.state.model?.toJson(), _off);
  });

  testWidgets('a newer log selection still wins over a lagging projection and live changes still apply', (
    tester,
  ) async {
    final h = PendingNoticeHarness();
    addTearDown(h.dispose);
    h.client.events.add(_snapshot(cursor: 4, asOfSeq: 3, recorded: _high, next: _low));
    await h.settle(tester);
    expect(h.state.model?.toJson(), _high);
    h.seq = 4;
    h.log('model/selection', _off);
    await h.settle(tester);
    expect(h.state.model?.toJson(), _off);
    h.client.events.add(_snapshot(cursor: 6, resync: true, asOfSeq: 4, next: _low));
    await h.settle(tester);
    expect(h.state.model?.toJson(), _off);
  });
}

import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:test/test.dart';

class _Rpc implements RemoteRpcClient {
  final controller = StreamController<RemoteEvent>.broadcast(sync: true);
  final first = Completer<Object?>();
  final calls = <(String, Object?)>[];

  @override
  Stream<RemoteEvent> get events => controller.stream;

  @override
  bool get isClosed => controller.isClosed;

  @override
  Future<Object?> call(String method, Object? params, {Duration? timeout}) async {
    calls.add((method, params));
    return method == 'attention.follow' ? await first.future : {'ok': true};
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, Object?> _item(String id, String status, {String backend = 'harness', int time = 1}) => {
  'id': id,
  'backend': backend,
  'mode': 'agent',
  'sessionId': 'session-$id',
  'sessionTitle': 'Title $id',
  'updatedAt': time,
  'status': status,
};

void main() {
  late _Rpc rpc;
  late RemoteHostSession host;
  void push(int revision, Map<String, Object?> data) =>
      rpc.controller.add(RemoteEvent('attention.follow.event', {'revision': revision, ...data}));
  setUp(() {
    rpc = _Rpc();
    host = RemoteHostSession(rpc: rpc, capabilities: ['attention.inbox.v1']);
    addTearDown(rpc.controller.close);
  });

  test('a legacy Host is never asked for attention', () async {
    final old = RemoteHostSession(rpc: rpc, capabilities: []);
    expect(await old.followAttention().toList(), isEmpty);
    expect(rpc.calls, isEmpty);
  });

  test('snapshot may arrive before RPC reply, stale replies and unrelated events cannot displace live work', () async {
    final rows = <List<String>>[];
    final sub = host.followAttention().listen((items) => rows.add([for (final item in items) item.id]));
    push(8, {
      'type': 'snapshot',
      'items': [_item('a', 'running'), _item('b', 'waiting_approval', backend: 'codex')],
    });
    push(9, {'type': 'upsert', 'item': _item('c', 'waiting_question', backend: 'acp')});
    rpc.first.complete({'revision': 8, 'items': []});
    rpc.controller.add(const RemoteEvent('other.event', {'revision': 10}));
    push(7, {'type': 'remove', 'itemId': 'b'});
    await Future<void>.delayed(Duration.zero);
    expect(rows, [
      ['b', 'a'],
      ['c', 'b', 'a'],
    ]);
    await sub.cancel();
    expect(rpc.calls.map((c) => c.$1), ['attention.follow', 'attention.unfollow']);
    expect(rpc.controller.hasListener, isFalse);
  });

  test('deltas before the first snapshot keep unrelated requests and do not resurrect removed ones', () async {
    final rows = <List<String>>[];
    final sub = host.followAttention().listen((items) => rows.add([for (final item in items) item.id]));
    push(3, {'type': 'remove', 'itemId': 'ask'});
    push(4, {'type': 'remove', 'itemId': 'obsolete'});
    push(4, {'type': 'upsert', 'item': _item('new', 'waiting_approval')});
    await Future<void>.delayed(Duration.zero);
    expect(rows, isEmpty, reason: 'a delta alone is not a complete inbox');
    rpc.first.complete({
      'revision': 3,
      'items': [_item('ask', 'waiting_question'), _item('obsolete', 'running')],
    });
    await Future<void>.delayed(Duration.zero);
    expect(rows.single, ['ask', 'new']);
    await sub.cancel();
  });

  test('same revision can remove and upsert, including multiple read receipts', () async {
    final rows = <List<RemoteAttentionItem>>[];
    final sub = host.followAttention().listen(rows.add);
    final first = [
      _item('c', 'running'),
      _item('a', 'running'),
      _item('b', 'running', time: 2),
      _item('d', 'failed_unread'),
      _item('e', 'completed_unread'),
    ];
    rpc.first.complete({'revision': 1, 'items': first});
    await Future<void>.delayed(Duration.zero);
    push(1, {'type': 'snapshot', 'items': first});
    expect(rows.single.map((i) => i.id), ['b', 'a', 'c', 'd', 'e']);
    await host.markAttentionRead(rows.single.first);
    expect(rpc.calls, hasLength(1));
    await host.markAttentionRead(rows.single.last);
    expect(rpc.calls.last.$1, 'attention.ackUnread');
    expect(rpc.calls.last.$2, {
      'itemIds': ['e'],
    });
    push(2, {'type': 'remove', 'itemId': 'e'});
    push(2, {'type': 'remove', 'itemId': 'd'});
    push(2, {'type': 'upsert', 'item': _item('a', 'waiting_approval')});
    await Future<void>.delayed(Duration.zero);
    expect(rows.last.map((i) => i.id), ['a', 'b', 'c']);
    expect(rows.first, hasLength(5));
    await sub.cancel();
  });

  test('malformed item is never displayed and never echoed into an error', () async {
    final result = host.followAttention().first;
    rpc.first.complete({
      'revision': 1,
      'items': [
        {'summary': 'private content'},
      ],
    });
    await expectLater(
      result,
      throwsA(isA<FormatException>().having((e) => e.toString(), 'message', isNot(contains('private')))),
    );
  });

  test('closing the connection drops the subscription without an extra RPC', () async {
    final result = host.followAttention().toList();
    rpc.first.complete({'revision': 1, 'items': []});
    await Future<void>.delayed(Duration.zero);
    await rpc.controller.close();
    expect(await result, [[]]);
    expect(rpc.calls, hasLength(1));
  });
}

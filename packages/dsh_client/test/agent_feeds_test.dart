// AgentChannel reading sessions as feeds, against a Host made of the same node.
// dart test test/agent_feeds_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_client/src/hive/node.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

const key = 'claude/s1';

class _Socket extends StreamView<dynamic> implements WebSocket {
  _Socket(_Host host) : this._(host, StreamController<dynamic>());
  _Socket._(this.host, this.incoming) : super(incoming.stream);

  final _Host host;
  final StreamController<dynamic> incoming;
  HiveLink? link;

  void send(Object? message) {
    if (incoming.isClosed) return;
    final text = jsonEncode(message);
    host.bytes += text.length;
    incoming.add(text);
  }

  @override
  void add(dynamic data) {
    final message = jsonDecode(data as String);
    if (message is List<Object?>) {
      if (host.ignoreOpen && message.first == 'open') return;
      return link!.receive(message);
    }
    final request = message as Map<String, Object?>, op = request['op'];
    host.ops.add(op);
    host.requests.add(request);
    void answer(Object? result) => send({'id': request['id'], 'ok': true, 'result': result});
    switch (op) {
      case 'link' when host.links:
        answer({'v': 1, 'node': host.node.id});
        link = host.node.link(request['node']! as String, send);
      case 'attach':
        final requested = request['key']! as String;
        final reply = {
          'key': requested,
          'sessionId': requested.split('/').last,
          'backendId': 'claude',
          ...?host.attachFields,
          if (request['feed'] == true) 'feed': '${host.node.id}/s/$requested' else 'events': host.events,
        };
        if (host.attachGate case final gate?) {
          unawaited(gate.future.then((_) => answer(reply)));
        } else {
          answer(reply);
        }
      case 'session-earlier':
        if (host.earlier case final page?) {
          unawaited(page.future.then(answer));
        } else {
          send({
            'id': request['id'],
            'ok': false,
            'error': {'code': 'history-expired'},
          });
        }
      case 'permission':
        answer(host.already == null ? {} : {'already': host.already});
      case 'detach':
        answer({});
      default:
        send({
          'id': request['id'],
          'ok': false,
          'error': {'code': 'unknown-op', 'message': 'unknown op $op'},
        });
    }
  }

  void drop() {
    link?.down();
    unawaited(incoming.close());
  }

  @override
  Future<void> close([int? code, String? reason]) async => drop();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Host {
  _Host({this.links = true});

  final bool links;
  final node = HiveNode('host');
  final ops = <Object?>[];
  final requests = <Map<String, Object?>>[];
  Completer<Object?>? earlier;
  final events = <Object?>[];
  var bytes = 0;
  var ignoreOpen = false;
  String? already;
  Completer<void>? attachGate;
  Map<String, Object?>? attachFields;
  late _Socket socket;

  AgentChannel channel() {
    final channel = AgentChannel(() async => socket = _Socket(this));
    addTearDown(channel.dispose);
    return channel;
  }

  void say(Object? text, [Map<String, Object?>? notes]) {
    final event = {'type': 'notice', 'text': text};
    events.add(event);
    node.feed('s/$key').append(event, notes);
  }

  void tell(Map<String, Object?> event) => node.feed('s/$key').append(event);
}

Iterable<Object?> texts(List<Map<String, Object?>> events) => events.map((event) => event['text']);
Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  _Host paged() {
    final host = _Host();
    for (var i = 1; i <= 65; i++) {
      host.tell({'type': 'turn.start', 'turn': i, 'text': 'start $i'});
      host.tell({'type': 'turn.end', 'turn': i, 'text': 'end $i'});
    }
    host.attachFields = {
      'instanceId': 'current',
      'activeTurn': null,
      'cost': {'amount': 17, 'currency': 'USD', 'source': 'reported'},
      'history': {
        'epoch': host.node.feed('s/$key').epoch,
        'before': 71,
        'seed': [
          {'type': 'session.ready', 'text': 'seed'},
        ],
      },
    };
    return host;
  }

  test('a retained task and the first whole turn load without an empty earlier page', () async {
    final host = _Host(), channel = host.channel();
    final feed = host.node.feed('s/$key', maxEntries: 4);
    final task = {'type': 'task.start', 'taskId': 'active', 'text': 'work'};
    host.tell({'type': 'turn.start', 'turn': 1});
    host.say('prompt');
    host.tell(task);
    host.say('orphan reply');
    host.tell({'type': 'turn.start', 'turn': 2, 'text': 'start 2'});
    host.tell({'type': 'turn.end', 'turn': 2, 'text': 'end 2'});
    expect(feed.floor, 2);
    host.attachFields = {
      'instanceId': 'current',
      'history': {
        'epoch': feed.epoch,
        'before': 5,
        'hasEarlier': false,
        'seed': [task],
      },
    };
    final first = await channel.attach(key);
    expect(texts(first.events), ['work', 'start 2', 'end 2']);
    expect(first.history, isNull);
    host.tell({'type': 'turn.start', 'turn': 3, 'text': 'start 3'});
    await settle();
    final again = await channel.attach(key);
    expect(texts(again.events), ['work', 'start 2', 'end 2', 'start 3']);
    expect(again.history, isNull);
  });

  test('windowed first attach keeps the tail live and a reconnect keeps the older pages too', () async {
    final host = paged(), channel = host.channel(), pushed = <Object?>[];
    channel.pushes.listen((push) {
      if (push is AgentEventsPush) pushed.addAll(texts(push.events));
    });
    final attachment = await channel.attach(key);
    expect(host.requests.last['historyTurns'], 30);
    expect(attachment.events, hasLength(61));
    expect(texts(attachment.events).take(3), ['seed', 'start 36', 'end 36']);
    expect(attachment.session.cost?.amount, 17);
    final cursor = attachment.history!;
    expect(cursor.before, 71);
    host.earlier = Completer();
    final pending = channel.earlier(attachment.session, cursor);
    host.say('new');
    await settle();
    expect(pushed, ['new']);
    expect(host.requests.last['before'], 71);
    expect(host.requests.last['instanceId'], 'current');
    expect(host.requests.last['epoch'], cursor.epoch);
    host.earlier!.complete({
      'history': {
        'epoch': cursor.epoch,
        'before': 11,
        'seed': [
          {'type': 'session.ready', 'text': 'earlier seed'},
        ],
      },
      'events': host.node.feed('s/$key').after(10).take(60).map((e) => e[1]).toList(),
    });
    final page = await pending;
    expect(page.history?.before, 11);
    final merged = page.prepend(cursor, attachment.events);
    expect(merged, hasLength(121));
    expect(texts(merged).take(2), ['earlier seed', 'start 6']);
    expect(texts(merged), isNot(contains('seed')));
    expect(texts(merged).last, 'end 65');
    host.socket.drop();
    await settle();
    host.say('missed');
    final again = await channel.attach(key);
    expect(again.history?.before, 11);
    expect(texts(again.events), [...texts(merged), 'new', 'missed']);
    expect(pushed, ['new']);
    host.earlier = Completer()
      ..complete({'events': host.node.feed('s/$key').after(0).take(10).map((e) => e[1]).toList()});
    final last = await channel.earlier(again.session, again.history!);
    expect(last.history, isNull);
    await channel.detach(key);
    final detached = await channel.attach(key);
    expect(detached.history, isNull);
    expect(detached.events, hasLength(132));
    expect(texts(detached.events).first, 'start 1');
  });

  test('resetting a session fences a pending older page, a child reset leaves it alone', () async {
    final host = paged()..earlier = Completer(), channel = host.channel();
    final first = await channel.attach(key);
    final page = channel.earlier(first.session, first.history!);
    host.tell({'type': 'session.reset', 'parentCallId': 'child'});
    await settle();
    expect((await channel.attach(key)).history, same(first.history));
    host.tell({'type': 'session.reset'});
    await settle();
    host.earlier!.complete({'events': []});
    await expectLater(page, throwsA(isA<DshClosedException>()));
    expect((await channel.attach(key)).history, isNull);
  });

  for (final first in [1, 69]) {
    test('a streamed page from $first stops at the boundary while the original tail stays subscribed', () async {
      final host = paged()..earlier = Completer(), channel = host.channel();
      final view = await channel.attach(key);
      await settle();
      final cursor = view.history!;
      final pending = channel.earlier(view.session, cursor);
      final updates = <Object?>[];
      channel.pushes.listen((push) {
        if (push is AgentEventsPush) updates.addAll(texts(push.events));
      });
      host.say('during');
      host.earlier!.complete({
        'events': [],
        'streamFrom': first,
        if (first > 1) 'history': {'epoch': cursor.epoch, 'before': first},
      });
      final older = await pending;
      expect(host.requests.last['feed'], isTrue);
      expect(texts(older.events), [
        for (var i = (first + 1) ~/ 2; i <= 35; i++) ...['start $i', 'end $i'],
      ]);
      host.say('after');
      await settle();
      expect(updates, ['during', 'after']);
      expect(host.node.feed('s/$key').readers, hasLength(1));
      await channel.detach(key);
      final again = await channel.attach(key);
      expect(again.history?.before, first > 1 ? first : null);
      expect(texts(again.events), [...texts(older.events), ...texts(view.events).skip(1), 'during', 'after']);
    });
  }

  for (final action in ['detach', 'session.reset', 'host.closed', 'drop']) {
    test('a paused history stream is cancelled immediately on $action', () async {
      final host = paged()..earlier = Completer(), channel = host.channel();
      final view = await channel.attach(key);
      await settle();
      final cursor = view.history!;
      host.ignoreOpen = true;
      final stale = channel.earlier(view.session, cursor);
      host.earlier!.complete({
        'events': [],
        'streamFrom': 69,
        'history': {'epoch': cursor.epoch, 'before': 69},
      });
      final discarded = expectLater(stale, throwsA(isA<DshClosedException>()));
      await settle();
      host.ignoreOpen = false;
      switch (action) {
        case 'detach':
          await channel.detach(key);
        case 'drop':
          host.socket.drop();
        default:
          host.tell({'type': action});
      }
      await discarded.timeout(const Duration(seconds: 1));
      if (action == 'detach' || action == 'drop') {
        final again = await channel.attach(key);
        expect(again.history, same(cursor));
        expect(texts(again.events), texts(view.events));
      }
    });
  }

  void appendTurns(_Host host, int first, int last) {
    final feed = host.node.feed('s/$key');
    var pos = feed.head;
    feed.accept([
      for (var i = first; i <= last; i++) ...[
        [
          ++pos,
          {'type': 'turn.start', 'turn': i},
        ],
        [
          ++pos,
          {'type': 'turn.end', 'turn': i},
        ],
      ],
    ]);
  }

  test('a once short conversation uses the new window if retention cut through its first turn', () async {
    final host = _Host(), channel = host.channel();
    final feed = host.node.feed('s/$key', maxEntries: 20001);
    host.attachFields = {'instanceId': 'current'};
    host.tell({'type': 'turn.start', 'turn': 1});
    host.tell({'type': 'user.message', 'text': 'old question'});
    host.tell({'type': 'assistant.message', 'text': 'old answer'});
    host.tell({'type': 'turn.end', 'turn': 1});
    expect((await channel.attach(key)).history, isNull);
    await channel.detach(key);
    appendTurns(host, 2, 10000);
    host.tell({'type': 'host.state'});
    final before = feed.head - 60;
    host.attachFields = {
      'instanceId': 'current',
      'history': {'epoch': feed.epoch, 'before': before},
    };
    final again = await channel.attach(key);
    expect(again.events.first['turn'], 9971);
    expect(again.history?.before, before);
    expect(texts(again.events), isNot(contains('old answer')));
  });

  for (final reading in [true, false]) {
    test('a clipped live copy cannot revive a completed task after attach (reading: $reading)', () async {
      final host = _Host(), channel = host.channel();
      final feed = host.node.feed('s/$key', maxEntries: 20001);
      final task = {'type': 'task.start', 'taskId': 'job'};
      host.tell({'type': 'turn.start', 'turn': 1});
      host.tell(task);
      host.tell({'type': 'turn.end', 'turn': 1});
      for (var i = 2; i <= 31; i++) {
        host.tell({'type': 'turn.start', 'turn': i});
        if (i == 2) host.tell({'type': 'task.end', 'taskId': 'job'});
        host.tell({'type': 'turn.end', 'turn': i});
      }
      host.attachFields = {
        'instanceId': 'current',
        'history': {
          'epoch': feed.epoch,
          'before': 4,
          'seed': [task],
        },
      };
      final first = await channel.attach(key);
      expect((AgentTranscript()..reset(first.events)).tasks.single.status, 'completed');
      host.earlier = Completer();
      final pending = channel.earlier(first.session, first.history!);
      await settle();
      if (!reading) await channel.detach(key);
      // The reader's cursor remains valid, but its retained copy evicts the
      // task.end between the prefix and the new tail, possibly during attach.
      appendTurns(host, 32, 10031);
      if (reading) await settle();
      final before = feed.head - 59;
      host.attachFields = {
        'instanceId': 'current',
        'history': {'epoch': feed.epoch, 'before': before},
      };
      final again = await channel.attach(key);
      expect((AgentTranscript()..reset(again.events)).tasks, isEmpty);
      expect(again.history?.before, before);
      expect(again.events.first['turn'], 10002);
      expect(again.events.last['turn'], 10031);
      host.earlier!.complete({
        'events': [task],
      });
      await expectLater(pending, throwsA(isA<DshClosedException>()));
      expect((await channel.attach(key)).history, same(again.history));
      expect(feed.readers, hasLength(1));
    });
  }

  test('a late page cannot move the cached cursor after leaving and returning to the same session', () async {
    final host = paged()..earlier = Completer(), channel = host.channel();
    final first = await channel.attach(key);
    final stale = channel.earlier(first.session, first.history!);
    await settle();
    await channel.detach(key);
    final next = await channel.attach(key);
    host.earlier!.complete({
      'events': [
        {'type': 'notice', 'text': 'stale'},
      ],
    });
    await expectLater(stale, throwsA(isA<DshClosedException>()));
    final check = await channel.attach(key);
    expect(check.history, same(next.history));
    expect(texts(check.events), isNot(contains('stale')));
  });

  test('a short display reset keeps the current settings without exposing a page before the reset', () async {
    final host = _Host()..say('discarded');
    host.tell({'type': 'session.reset'});
    host.tell({'type': 'user.message', 'id': 'fresh', 'text': 'visible', 'seq': 1});
    host.attachFields = {
      'instanceId': 'current',
      'history': {
        'epoch': host.node.feed('s/$key').epoch,
        'before': 2,
        'seed': [
          {'type': 'session.ready', 'mode': 'plan'},
        ],
      },
    };
    final view = await host.channel().attach(key);
    expect(view.history, isNull);
    expect(texts(view.events), isNot(contains('discarded')));
    final transcript = AgentTranscript()..reset(view.events);
    expect(transcript.mode, 'plan');
    expect(transcript.items.whereType<UserChatItem>().single.text, 'visible');
  });

  for (final stage in ['request', 'stream']) {
    test('an expired cursor during $stage discards the old subscription before reattaching', () async {
      final host = paged(), channel = host.channel();
      final first = await channel.attach(key);
      if (stage == 'stream') {
        // The RPC still knew this turn but its start was evicted before the second reader arrived.
        host.earlier = Completer()..complete({'events': [], 'streamFrom': 69});
        host.node.feed('s/$key').trim(69);
      }
      await expectLater(
        channel.earlier(first.session, first.history!),
        throwsA(isA<DshRemoteException>().having((error) => error.code, 'code', 'agent-backends/history-expired')),
      );
      host.attachFields = {
        'instanceId': 'current',
        'history': {'epoch': first.history!.epoch, 'before': 101},
      };
      final again = await channel.attach(key);
      expect(again.history?.before, 101);
      expect(texts(again.events).first, 'start 51');
      expect(host.node.feed('s/$key').readers, hasLength(1));
    });
  }

  test('attaching brings the log, then what follows, each once', () async {
    final host = _Host()
          ..say('one')
          ..say('two'),
        channel = host.channel(),
        pushed = <Object?>[];
    channel.pushes.listen((push) => pushed.addAll(texts((push as AgentEventsPush).events)));
    final attachment = await channel.attach(key);
    host.say('three'); // before anybody could have taken the attachment in
    expect(texts(attachment.events), ['one', 'two']);
    await settle();
    host.say('four');
    await settle();
    expect(pushed, ['three', 'four']);
  });

  test('after a dropped socket only what was missed is sent', () async {
    final host = _Host();
    for (var i = 0; i < 400; i++) {
      host.say('event $i, long enough to be worth not sending twice');
    }
    final channel = host.channel(), downs = <AgentChannelPush>[];
    channel.pushes.listen((push) => push is AgentChannelDown ? downs.add(push) : null);
    await channel.attach(key);
    await settle();
    final whole = host.bytes;
    host.socket.drop();
    await settle();
    expect(downs, hasLength(1));
    host.say('missed');
    host.bytes = 0;
    final again = await channel.attach(key);
    expect(texts(again.events).last, 'missed');
    expect(again.events, hasLength(401));
    expect(host.bytes, lessThan(whole ~/ 50));
  });

  test('the running turn and the end of the session come along the feed', () async {
    final host = _Host()..say('one');
    host.tell({
      'type': 'host.state',
      'instanceId': 'i1',
      'activeTurn': {'turn': 1, 'turnToken': 4},
    });
    final channel = host.channel(), pushed = <AgentChannelPush>[];
    channel.pushes.listen(pushed.add);
    final attachment = await channel.attach(key);
    expect(attachment.session.turn, (instanceId: 'i1', turnToken: 4));
    expect(attachment.events, hasLength(1));
    await settle();
    host.tell({'type': 'host.state', 'instanceId': 'i1', 'activeTurn': null});
    host.tell({'type': 'host.closed', 'reason': 'ended'});
    await settle();
    expect((pushed.whereType<AgentEventsPush>().last).turn, isNull);
    expect((pushed.last as AgentClosedPush).reason, 'ended');
  });

  test('#4009 a turn starting after the view outranks its idle snapshot, including a feed reset', () async {
    final host = _Host()..attachFields = {'instanceId': 'i1', 'activeTurn': null, 'status': 'idle'};
    const idle = {'type': 'host.state', 'instanceId': 'i1', 'activeTurn': null, 'lastTurnToken': 2};
    host.tell(idle);
    host.tell({'type': 'turn.start', 'turn': 3});
    final channel = host.channel(), pushed = <AgentEventsPush>[];
    channel.pushes.listen((push) => pushed.add(push as AgentEventsPush));
    final live = await channel.attach(key);
    expect(live.idle, isFalse);
    await settle();
    host.node.feed('s/$key').restart('new', 50);
    host.tell(idle);
    host.tell({'type': 'turn.start', 'turn': 4});
    await settle();
    expect(pushed.last.events.last['turn'], 4);
    expect(pushed.last.endedTurn, isNull);
  });

  test('#4009 a newer feed ending outranks an active snapshot', () async {
    final host = _Host()..attachFields = {'instanceId': 'i1', 'activeTurn': {'turnToken': 2}, 'status': 'running'};
    host.tell({'type': 'turn.start', 'turn': 3});
    host.tell({'type': 'host.state', 'instanceId': 'i1', 'activeTurn': null, 'lastTurnToken': 3});
    final channel = host.channel();
    final idle = await channel.attach(key);
    expect(idle.idle, isTrue);
    expect(idle.session.turn, isNull);
  });

  test('#4009 feed idle belongs only to its turn, not subsequent deltas', () async {
    final host = _Host()..say('ready');
    final channel = host.channel(), pushed = <AgentEventsPush>[];
    channel.pushes.listen((push) => pushed.add(push as AgentEventsPush));
    await channel.attach(key);
    await settle();
    host.tell({'type': 'host.state', 'instanceId': 'i1', 'activeTurn': null, 'lastTurnToken': 4});
    await settle();
    expect(pushed.last.endedTurn, (instanceId: 'i1', turnToken: 4));
    host.say('between');
    await settle();
    expect(pushed.last.endedTurn, isNull);
    host.tell({'type': 'turn.start', 'turn': 5});
    await settle();
    expect(pushed.last.endedTurn, isNull);
    host.tell({'type': 'host.state', 'instanceId': 'i1', 'activeTurn': {'turn': 5, 'turnToken': 5}});
    await settle();
    expect(pushed.last.turn, (instanceId: 'i1', turnToken: 5));
    host.tell({'type': 'turn.start', 'turn': 6});
    await settle();
    expect(pushed.last.turn, isNull);
  });

  test('a session that is gone when it is read says so', () async {
    final host = _Host(), channel = host.channel();
    await expectLater(
      channel.attach(key),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'agent-backends/not-live')),
    );
    // The same session may have been resumed on another device.
    host.say('resumed');
    expect(texts((await channel.attach(key)).events), ['resumed']);
  });

  test('a replacement with the same key and feed has its own history and turn', () async {
    final host = _Host()
      ..attachFields = {
        'instanceId': 'first',
        'activeTurn': {'turnToken': 5},
      }
      ..say('old');
    final channel = host.channel();
    await channel.attach(key);
    await settle();
    host.node.feeds.remove('s/$key');
    host.attachFields = {'instanceId': 'second', 'activeTurn': null};
    host.say('replacement');
    final fresh = await channel.attach(key);
    expect(texts(fresh.events), ['replacement']);
    expect(fresh.session.instanceId, 'second');
    expect(fresh.session.turn, isNull);
  });

  test('a replacement can attach while the previous instance is still waiting for history', () async {
    final host = _Host()
      ..attachFields = {'instanceId': 'first'}
      ..ignoreOpen = true;
    final channel = host.channel();
    final previous = expectLater(channel.attach(key), throwsA(isA<DshClosedException>()));
    await settle();
    expect(host.ops, ['link', 'attach']);
    host
      ..ignoreOpen = false
      ..attachFields = {'instanceId': 'second'}
      ..say('fresh history');
    final fresh = await channel.attach(key);
    await previous;
    expect(texts(fresh.events), ['fresh history']);
    expect(host.node.feeds['s/$key']!.readers, hasLength(1));
  });

  test('a session closing immediately after attach delivers the final event and close only once', () async {
    final host = _Host()..say('history');
    final channel = host.channel(), pushed = <AgentChannelPush>[];
    channel.pushes.listen(pushed.add);
    expect(texts((await channel.attach(key)).events), ['history']);
    host
      ..say('final')
      ..tell({'type': 'host.closed', 'reason': 'parked'});
    await settle();
    expect(texts(pushed.whereType<AgentEventsPush>().expand((p) => p.events).toList()), ['final']);
    expect(pushed.whereType<AgentClosedPush>().single.reason, 'parked');
    expect(host.node.feeds['s/$key']!.readers, isEmpty);
  });

  test('a terminal entry in the first history chunk cannot produce a live attachment', () async {
    final host = _Host()
      ..say('old')
      ..tell({'type': 'host.closed', 'reason': 'ended'});
    final channel = host.channel();
    await expectLater(
      channel.attach(key),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'agent-backends/not-live')),
    );
    host.node.feeds.remove('s/$key');
    host.say('resumed');
    expect(texts((await channel.attach(key)).events), ['resumed']);
  });

  test('detaching before an attach reply cannot start a late subscription', () async {
    final gate = Completer<void>();
    final host = _Host()
      ..attachGate = gate
      ..say('old');
    final channel = host.channel();
    final pending = channel.attach(key);
    await settle();
    expect(host.ops, ['link', 'attach']);
    await channel.detach(key);
    gate.complete();
    await expectLater(pending, throwsA(isA<DshClosedException>()));
    expect(host.node.feeds['s/$key']!.readers, isEmpty);
  });

  test('leaving simultaneous sessions releases the least recently detached history', () async {
    final host = _Host(), channel = host.channel();
    final payload = 'x' * 8192;
    for (var i = 0; i < 5; ++i) {
      host.node.feed('s/claude/s$i').append({'type': 'notice', 'text': payload});
      await channel.attach('claude/s$i');
    }
    for (var i = 4; i >= 0; --i) {
      await channel.detach('claude/s$i');
    }
    host.bytes = 0;
    await channel.attach('claude/s4');
    expect(host.bytes, greaterThan(payload.length), reason: 'the oldest idle history was released');
    host.bytes = 0;
    await channel.attach('claude/s0');
    expect(host.bytes, lessThan(payload.length), reason: 'the latest history is still resumable');
  });

  test('retaining four idle histories never loses a fifth live subscription', () async {
    final host = _Host(), channel = host.channel();
    for (var i = 0; i < 5; ++i) {
      final current = 'claude/s$i';
      host.node.feed('s/$current').append({'type': 'notice', 'text': '$i'});
      await channel.attach(current);
    }
    await settle();
    await channel.detach('claude/s4');
    await settle();
    expect(host.node.feeds['s/claude/s4']!.readers, isEmpty);
    expect(host.node.feeds['s/claude/s0']!.readers, isNotEmpty);
  });

  test('a stalled history subscription times out and can be retried on the same link', () {
    fakeAsync((clock) {
      final host = _Host()
        ..ignoreOpen = true
        ..say('history');
      final channel = AgentChannel(() async => host.socket = _Socket(host));
      final errors = <Object>[];
      for (var i = 0; i < 2; i++) {
        unawaited(channel.attach(key).then<void>((_) => fail('unexpected feed'), onError: errors.add));
      }
      clock.elapse(const Duration(seconds: 91));
      expect(errors, hasLength(2));
      expect(
        errors,
        everyElement(isA<DshTransportException>().having((e) => e.message, 'message', contains('timed out'))),
      );
      host.ignoreOpen = false;
      AgentAttachment? attachment;
      channel.attach(key).then((a) => attachment = a);
      clock.elapse(Duration.zero);
      expect(texts(attachment!.events), ['history']);
      expect(host.ops, ['link', 'attach', 'attach', 'attach']);
      unawaited(channel.dispose());
      clock.flushMicrotasks();
    });
  });

  test('an older Host is read as before, and asked about links once', () async {
    final host = _Host(links: false)..say('one'), channel = host.channel();
    expect(texts((await channel.attach(key)).events), ['one']);
    await channel.attach(key);
    expect(host.ops, ['link', 'attach', 'attach']);
  });

  test('an approval another client answered first says how', () async {
    final host = _Host(), channel = host.channel();
    expect(await channel.respondPermission(key, 'r1', 'allow-once'), isNull);
    host.already = 'rejected';
    expect(await channel.respondPermission(key, 'r1', 'allow-once'), 'rejected');
  });

  test('attaching to a feed without host.state preserves attach turn target across subsequent pushes', () async {
    final host = _Host()
      ..attachFields = {
        'instanceId': 'i-trimmed',
        'activeTurn': {'turn': 2, 'turnToken': 9},
      }
      ..say('mid-turn');
    final channel = host.channel(), pushed = <AgentEventsPush>[];
    channel.pushes.listen((push) {
      if (push is AgentEventsPush) pushed.add(push);
    });
    final attachment = await channel.attach(key);
    expect(attachment.session.turn, (instanceId: 'i-trimmed', turnToken: 9));
    await settle();
    host.say('next delta');
    await settle();
    expect(pushed, hasLength(1));
    expect(pushed.single.turn, (instanceId: 'i-trimmed', turnToken: 9));
  });
}

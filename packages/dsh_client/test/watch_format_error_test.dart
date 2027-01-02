import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

import 'support/fake_dsh.dart';

void main() {
  for (final (code, retryable, attempts) in const [
    ('session/format-unsupported', null, 1),
    ('gateway/method-unavailable', null, 1),
    ('gateway/internal', null, 6),
    ('gateway/service-unavailable', null, 6),
    ('gateway/service-unavailable', false, 1),
  ]) {
    test('$code uses $attempts follow attempts (retryable=$retryable)', () async {
      final host = await FakeDsh.start();
      addTearDown(host.close);
      var follows = 0;
      host.onOpen = (socket, streamId, endpoint, payload) {
        expect(endpoint, 'session/follow');
        follows++;
        socket.send({
          'type': 'error',
          'streamId': streamId,
          'error': {
            'code': code,
            'message': 'Synthetic retained history cannot be read',
            'details': {'sessionId': 'synthetic-unreadable', 'retryable': ?retryable},
          },
        });
      };
      final client = await DshClient.connect(
        baseUri: host.baseUri,
        token: FakeDsh.token,
        muxOptions: const MuxOptions(retryCaps: [Duration.zero]),
      );
      addTearDown(client.close);
      await expectLater(
        client.watch('synthetic-unreadable').drain<void>(),
        throwsA(isA<DshRemoteException>().having((error) => error.code, 'code', code)),
      );
      expect(follows, attempts);
      expect(client.mux.state, DshConnectionState.connected, reason: 'the Host connection remains usable');
      expect(host.rpcCalls, isEmpty, reason: 'an unreadable opening does not activate or mutate the session');
    });
  }

  test('a temporary service gap reopens follow without reconnecting or sending a prompt', () async {
    final host = await FakeDsh.start();
    addTearDown(host.close);
    var follows = 0;
    host.onOpen = (socket, streamId, endpoint, payload) {
      expect(endpoint, 'session/follow');
      if (++follows == 1) {
        socket.send({
          'type': 'error',
          'streamId': streamId,
          'error': {'code': 'gateway/service-unavailable', 'message': 'loading'},
        });
        return;
      }
      socket.item(streamId, {
        'type': 'snapshot',
        'header': {'version': 4, 'id': 's', 'createdAt': 0, 'isSeeded': false},
        'cursor': 0,
        'records': [],
        'hasMore': false,
        'projections': {'asOfSeq': 0, 'values': {}},
      });
    };
    final client = await DshClient.connect(
      baseUri: host.baseUri,
      token: FakeDsh.token,
      muxOptions: const MuxOptions(retryCaps: [Duration.zero]),
    );
    addTearDown(client.close);
    final snapshot = await client.watch('s').firstWhere((event) => event is SessionSnapshotEvent);
    expect(snapshot, isA<SessionSnapshotEvent>());
    expect(follows, 2);
    expect(client.mux.generation!.number, 1);
    expect(host.rpcCalls, isEmpty);
  });
}

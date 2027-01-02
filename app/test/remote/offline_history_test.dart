import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/remote/session_backup/backup_store.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/direct_hosts_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/session_backup_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show SessionTransferCancelledException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, Object?> _entry(int seq, String type, Map<String, Object?> data) => {
  'event': {'seq': seq, 'time': 1792700000000 + seq, 'type': type, 'data': data},
};

Map<String, Object?> _reply(int seq, String text) => _entry(seq, 'assistant/message', {
  'message': {
    'role': 'assistant',
    'content': [
      {'type': 'reasoning', 'text': 'hidden'},
      {'type': 'text', 'text': text},
      {'type': 'image', 'attachment': {'attachmentId': 'secret-image'}},
    ],
  },
});

class _History extends DshCarrier {
  final events = [
    _entry(0, 'user/message', {
      'source': {'kind': 'system'},
      'content': [{'type': 'text', 'text': 'injected'}],
    }),
    _entry(1, 'user/message', {
      'source': {'kind': 'user'},
      'content': [
        {'type': 'text', 'text': 'Private question'},
        {'type': 'file', 'attachment': {'name': 'private-file'}},
      ],
    }),
    _entry(2, 'tool/result', {
      'message': {'content': [{'type': 'text', 'text': 'terminal output'}]},
    }),
    _reply(3, 'Private answer'),
    _entry(4, 'turn/end', {'turn': 1}),
  ];
  final reads = <(String, int, int?, int)>[];
  int projections = 0;
  int pageCap = 2;
  void Function()? onPage;

  @override
  String get hostVersion => '0.4.0-rc.1';

  @override
  String get kind => 'test';

  @override
  DshTracer? get tracer => null;

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => throw StateError('must not activate this chat');

  @override
  Future<void> close() async {}

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    final request = args['request'] as Map;
    if (endpoint == 'session/projections') {
      projections++;
      return RpcOk({'asOfSeq': events.length - 1, 'values': {'title': 'Private lesson'}});
    }
    expect(endpoint, 'session/events');
    final id = (request['address'] as Map)['sessionId'] as String;
    final through = request['throughSeq'] as int;
    final before = request['beforeSeq'] as int?;
    final limit = request['maxMessages'] as int;
    reads.add((id, through, before, limit));
    onPage?.call();
    final end = before ?? through + 1;
    final start = (end - limit.clamp(1, pageCap)).clamp(0, end);
    return RpcOk({'records': events.sublist(start, end), 'hasMore': start > 0});
  }
}

void main() {
  late _History host;
  late DshClient client;
  late Directory root;
  late MemorySecretStore secrets;
  late SessionBackupStore store;

  Future<SessionBackupStore> reopen() => SessionBackupStore.open(root, secrets);
  Future<OfflineChat?> sync({
    String owner = 'host-A',
    String workspace = 'workspace-A',
    String session = 'lesson-1',
    bool Function()? current,
  }) => store.syncOffline(
    client,
    owner: owner,
    hostName: 'Same name',
    workspaceId: workspace,
    sessionId: session,
    title: 'Fallback',
    current: current ?? () => true,
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('offline-chat-');
    secrets = MemorySecretStore();
    store = await reopen();
    host = _History();
    client = DshClient.withCarrier(host);
  });

  tearDown(() async {
    await client.close();
    await root.delete(recursive: true);
  });

  ProviderContainer connect(HostRef target) => ProviderContainer.test(
    overrides: [
      activeHostProvider.overrideWithBuild((_, _) => target),
      activeConnectionProvider.overrideWithValue(
        AsyncData(HostConnection(client: client, isLocal: false, kind: target.kind, hostId: target.id)),
      ),
      secretStoreProvider.overrideWithValue(secrets),
    ],
  );

  test('a newly saved SSH chat updates after restart, but never under a different SSH account', () async {
    SharedPreferences.setMockInitialValues({});
    const ssh = SshHostConfig(
      id: 'pc',
      name: 'Computer',
      host: 'example.invalid',
      user: 'me',
      hostKeyType: 'ssh-ed25519',
      hostKeyFingerprint: 'fixture',
    );
    const target = HostRef.ssh('pc');
    final first = connect(target);
    expect(await first.read(hostsProvider.notifier).saveSsh(ssh), isTrue);
    final original = first.read(offlineSourceProvider)!.owner;
    await sync(owner: original);
    final restart = connect(target);
    await restart.read(hostsProvider.notifier).ready;
    store = await reopen();
    host.reads.clear();
    host.events.add(_reply(5, 'New lesson'));
    await sync(owner: restart.read(offlineSourceProvider)!.owner);
    expect(store.offlineChats.single.count, 3);
    expect(host.reads, [('lesson-1', 5, null, 1)]);
    expect(await restart.read(hostsProvider.notifier).saveSsh(ssh.copyWith(user: 'other')), isTrue);
    expect(restart.read(offlineSourceProvider)!.owner, isNot(original));
  });

  test('a replacement direct login stays separate from the previous owner across cold starts', () async {
    SharedPreferences.setMockInitialValues({});
    final url = Uri.parse('https://example.invalid/dsh');
    const session = DshCookie(name: 'fixture', value: 'test', authority: 'example.invalid');
    final editor = connect(HostRef.local).read(directHostsProvider.notifier);
    final direct = await editor.saveSession(name: 'Computer', url: url, session: session);
    final target = HostRef.direct(direct.id);
    final first = connect(target);
    final saved = (await first.read(directHostsProvider.future)).single;
    final oldOwner = first.read(offlineSourceProvider)!.owner;
    await first.read(directHostsProvider.notifier).saveSession(
      name: 'Computer',
      url: url,
      session: session,
      existing: saved,
    );
    final newOwner = first.read(offlineSourceProvider)!.owner;
    expect(newOwner, isNot(oldOwner));
    final restart = connect(target);
    await restart.read(directHostsProvider.future);
    expect(restart.read(offlineSourceProvider)!.owner, newOwner);
  });

  test('only the selected durable text survives a restart and unchanged updates read no pages', () async {
    final original = (await sync())!;
    expect(original.title, 'Private lesson');
    expect(original.count, 2);
    expect(host.reads, [('lesson-1', 4, null, 5), ('lesson-1', 4, 3, 5), ('lesson-1', 4, 1, 5)]);
    for (final file in root.listSync().whereType<File>()) {
      final data = utf8.decode(await file.readAsBytes(), allowMalformed: true);
      for (final secret in ['Private question', 'Private answer', 'Private lesson', 'Same name', 'lesson-1']) {
        expect(data, isNot(contains(secret)));
      }
    }
    store = await reopen();
    final copy = store.offlineChats.single;
    expect(copy.owner, 'host-A');
    expect(copy.workspaceId, 'workspace-A');
    expect(copy.sessionId, 'lesson-1');
    expect(store.backups, isEmpty);
    final messages = (await store.readOffline(copy))!;
    expect(messages.map((m) => (m.user, m.text)), [(true, 'Private question'), (false, 'Private answer')]);
    host.reads.clear();
    expect((await sync())!.id, original.id);
    expect(host.reads, isEmpty);
    expect(host.projections, 2);

    host.events.add(_reply(5, 'Follow-up'));
    final updated = (await sync())!;
    expect(host.reads, [('lesson-1', 5, null, 1)]);
    expect(updated.count, 3);
    store = await reopen();
    expect(store.offlineChats.single.id, updated.id);
    expect((await store.readOffline(updated))!.map((m) => m.text), ['Private question', 'Private answer', 'Follow-up']);
    expect(root.listSync(), hasLength(2), reason: 'only the catalog and current encrypted copy remain');
    await store.deleteOffline(updated);
    expect((await reopen()).offlineChats, isEmpty);
    expect(root.listSync().single.uri.pathSegments.last, 'catalog.enc');
  });

  test('a long conversation stays ordered across pages and refresh reads only the two new events', () async {
    host.pageCap = 500;
    host.events
      ..clear()
      ..addAll([for (var i = 0; i < 1203; i++) _reply(i, 'Line $i')]);
    final first = (await sync())!;
    expect(first.count, 1203);
    expect(host.reads.map((r) => (r.$2, r.$3, r.$4)), [(1202, null, 500), (1202, 703, 500), (1202, 203, 500)]);
    host.reads.clear();
    host.events.addAll([_reply(1203, 'Line 1203'), _reply(1204, 'Line 1204')]);
    final next = (await sync())!;
    expect(host.reads, [('lesson-1', 1204, null, 2)]);
    final reopened = await reopen();
    expect(reopened.offlineChats.single.id, next.id);
    final copy = (await reopened.readOffline(next))!;
    expect(copy.map((m) => m.text), [for (var i = 0; i < 1205; i++) 'Line $i']);
  });

  test('same display names and cursors cannot mix hosts, workspaces or chats', () async {
    final first = (await sync())!;
    host.events[3] = _reply(3, 'Other host');
    final other = (await sync(owner: 'host-B'))!;
    host.events[3] = _reply(3, 'Other workspace');
    final workspace = (await sync(workspace: 'workspace-B'))!;
    host.events[3] = _reply(3, 'Other session');
    final session = (await sync(session: 'lesson-2'))!;
    store = await reopen();
    expect(store.offlineChats, hasLength(4));
    for (final (entry, text) in [
      (first, 'Private answer'),
      (other, 'Other host'),
      (workspace, 'Other workspace'),
      (session, 'Other session'),
    ]) {
      expect((await store.readOffline(entry))!.last.text, text);
    }
    final firstFile = File('${root.path}/${first.id}.enc');
    await File('${root.path}/${other.id}.enc').copy(firstFile.path);
    expect(await store.readOffline(first), isNull, reason: 'an authentic blob from a different host must not match');
  });

  test('missing or damaged data is re-read even when the cursor did not advance', () async {
    for (final missing in [true, false]) {
      final first = (await sync())!;
      final file = File('${root.path}/${first.id}.enc');
      if (missing) {
        await file.delete();
      } else {
        await file.writeAsBytes([1, 2]);
      }
      expect(await store.readOffline(first), isNull);
      host.reads.clear();
      final next = (await sync())!;
      expect(host.reads, hasLength(3));
      expect((await store.readOffline(next))!.last.text, 'Private answer');
      expect(store.offlineChats.single.id, next.id);
    }
  });

  test('a cancelled page, gap, old cursor or failed catalog write preserves the prior copy', () async {
    final first = (await sync())!;
    host.events.add(_reply(5, 'Not committed'));
    var current = true;
    host.onPage = () => current = false;
    await expectLater(sync(current: () => current), throwsA(isA<SessionTransferCancelledException>()));
    host.onPage = null;
    host.events[5] = _reply(4, 'Repeated cursor');
    await expectLater(sync(), throwsStateError);
    host.events.removeRange(4, 6);
    await expectLater(sync(), throwsStateError);
    host.events.addAll([_reply(4, 'Reply'), _reply(5, 'Another reply')]);
    await Directory('${root.path}/catalog.enc.tmp').create();
    await expectLater(sync(), throwsA(isA<FileSystemException>()));
    store = await reopen();
    expect(store.offlineChats.single.id, first.id);
    expect((await store.readOffline(first))!.last.text, 'Private answer');
    expect(root.listSync().whereType<File>(), hasLength(2));
  });
}

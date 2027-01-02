import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/remote/relay/dsh_remote_backend.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/remote/session_backup/backup_store.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/session_backup_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/common/confirm_dialog.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_app/ui/remote/offline_chat_page.dart';
import 'package:dsh_app/ui/remote/session_backup_page.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart' show SettingsTile;
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' as remote;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData, AsyncLoading, ProviderScope;
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart' show goldenApp, loadGoldenFonts;

const _server = 'https://backup.example.invalid';
const _deviceId = 'original-device';
const _restoredId = 'known-restored-session';
const _backupTitle = 'Backup snapshot';
const _commitMethods = [
  'session.transfer.import.open',
  'session.transfer.import.chunk',
  'session.transfer.import.commit',
];
const _host = RelayHost(id: 'host-one', name: 'Backup Host', online: true, fingerprint: 'HOST FINGERPRINT');
const _peer = BackupPeer(
  server: _server,
  hostId: 'host-one',
  hostName: 'Backup Host',
  fingerprint: 'HOST FINGERPRINT',
  deviceId: _deviceId,
);
const _workspace = Workspace(
  workspaceId: 'target-workspace',
  path: '/workspace',
  title: 'Target workspace',
  sessionIds: ['selected-chat'],
);

class _Active extends ActiveHostController {
  @override
  HostRef build() => const HostRef.relay('host-one');
}

class _Account extends remote.RemoteAccount {
  _Account() : super(secrets: remote.MemorySecretStore(), serverUrl: _server);

  String deviceId = _deviceId;

  @override
  Future<remote.RemoteUser?> currentUser() async =>
      remote.RemoteUser(account: 'backup-fixture', deviceId: deviceId, serverUrl: serverUrl);
}

class _RelayAccount extends RelayAccountController {
  _RelayAccount(this.deviceId);
  final String deviceId;

  @override
  Future<RelayAccountState> build() async => RelayAccountState(
    available: true,
    user: RelayUser(id: deviceId, displayName: 'Backup fixture'),
    hosts: const [_host],
  );
}

class _Workspaces extends WorkspacesController {
  void publish(List<Workspace> workspaces) => state = state.copyWith(workspaces: workspaces);

  @override
  WorkspacesState build() => const WorkspacesState(status: WorkspacesStatus.ready, workspaces: [_workspace]);
}

class _Sessions extends SessionsController {
  void publish(List<SessionSummary> sessions) => state = AsyncData(sessions);
  void loading() => state = const AsyncLoading();

  @override
  Future<List<SessionSummary>> build() async => const [];

  @override
  Future<void> refresh() async {}
}

class _CheckingStore extends Fake implements SessionBackupStore {
  _CheckingStore(this.backups);

  @override
  final List<SessionBackup> backups;

  @override
  List<BackupRestore> get restores => const [];

  @override
  List<OfflineChat> get offlineChats => const [];

  final verdict = Completer<bool>();

  @override
  Future<bool> hasVerifiedData(SessionBackup backup) => verdict.future;
}

class _Rpc implements remote.RemoteRpcClient {
  final calls = <(String, Map<String, Object?>)>[];
  Future<void> Function()? beforeResult;
  bool statusUnknown = false;
  int? throughSeq;
  bool _closed = false;

  List<String> get methods => calls.map((entry) => entry.$1).toList();

  @override
  bool get isClosed => _closed;

  @override
  Future<Object?> call(String method, Object? params, {Duration? timeout}) async {
    final args = Map<String, Object?>.from(params! as Map);
    calls.add((method, args));
    switch (method) {
      case 'session.transfer.export.open':
        return {
          'handle': 'export-handle',
          'chunkBytes': 256 * 1024,
          'sessions': [
            if (throughSeq != null) {'sessionId': 'selected-chat', 'throughSeq': throughSeq},
          ],
        };
      case 'session.transfer.export.read':
        final bytes = gzip.encode(utf8.encode('messages through $throughSeq'));
        return {
          'offset': 0,
          'data': base64Encode(bytes),
          'totalBytes': bytes.length,
          'sha256': crypto.sha256.convert(bytes).toString(),
        };
      case 'session.transfer.export.close':
        return {};
      case 'session.transfer.import.open':
        return {'handle': 'import-handle', 'chunkBytes': 256 * 1024, 'maxBytes': 8 * 1024 * 1024};
      case 'session.transfer.import.chunk':
        return {'receivedBytes': (args['offset']! as int) + base64Decode(args['data']! as String).length};
      case 'session.transfer.import.commit':
      case 'session.transfer.import.status':
        await beforeResult?.call();
        if (method.endsWith('.status') && statusUnknown) return {'status': 'unknown'};
        return {
          if (method.endsWith('.status')) 'status': 'completed',
          'sessionId': _restoredId,
          'workspaceAttached': false,
        };
      default:
        throw StateError('Unexpected RPC $method');
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Carrier implements remote.RemoteTunnelCarrier {
  _Carrier(this.session);

  final reads = <String>[];
  int through = 1;
  Completer<void>? holdPage;

  @override
  String get hostVersion => '0.3.0-rc.2';

  @override
  bool allowsEndpoint(String endpoint) => true;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    reads.add(endpoint);
    final request = args['request'] as Map;
    if (endpoint == 'session/projections') {
      expect(request['sessionId'], 'selected-chat');
      return RpcOk({'asOfSeq': through, 'values': {'title': 'Offline lesson'}});
    }
    expect(endpoint, 'session/page');
    expect(request['address'], {'kind': 'session', 'sessionId': 'selected-chat'});
    expect(request['throughSeq'], through);
    await holdPage?.future;
    return RpcOk({
      'records': [
        for (var i = 0; i <= through; i++)
          {
            'event': {
              'seq': i,
              'time': 1792700000000 + i,
              'type': i == 0 ? 'user/message' : 'assistant/message',
              'data': {
                if (i == 0) ...{
                  'source': {'kind': 'user'},
                  'content': [{'type': 'text', 'text': 'Question about arithmetic'}],
                } else
                  'message': {
                    'content': [{'type': 'text', 'text': 'Worked example $i'}],
                  },
              },
            },
          },
      ],
    });
  }

  @override
  remote.RemoteHostSession? session;

  @override
  Stream<remote.RemoteHostSession> get sessions => const Stream.empty();

  @override
  Stream<remote.RemoteConnectionState> get states => const Stream.empty();

  @override
  Future<void> close() async {
    await session?.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _workspacePicker = find.byKey(const ValueKey('backup-workspace'));
final _chatPicker = find.byKey(const ValueKey('backup-chat'));
final _options = find.descendant(of: find.byType(ListView), matching: find.byType(ListPageRow));
Finder _option(String label) => find.descendant(of: _options, matching: find.text(label));

/// What a picker row says is chosen.
String _chosen(WidgetTester tester, Finder picker) =>
    tester.widget<ListPageRow>(find.descendant(of: picker, matching: find.byType(ListPageRow))).value!;

Future<void> _choose(WidgetTester tester, Finder picker, String label) async {
  await tester.tap(picker);
  await tester.pumpAndSettle();
  await tester.tap(_option(label));
  await tester.pumpAndSettle();
}

Finder _messageContaining(String text) =>
    find.byWidgetPredicate((widget) => widget is SelectableText && (widget.data?.contains(text) ?? false));

Future<void> _until(WidgetTester tester, bool Function() done, String reason) async {
  for (var i = 0; i < 300; i++) {
    if (done()) return;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 5));
  }
  fail('Did not settle: $reason');
}

void main() {
  setUpAll(loadGoldenFonts);

  late Directory root;
  late MemorySecretStore secrets;
  late SessionBackupStore store;
  late SessionBackup backup;
  late BackupRestore pending;
  late _Account account;
  late _Rpc rpc;
  late _Carrier carrier;
  late DshClient client;
  late String owner;
  late Locale previousLocale;

  setUp(() async {
    previousLocale = AppLocale.current;
    AppLocale.use(AppLocale.en);
    root = await Directory.systemTemp.createTemp('session-backup-page-');
    secrets = MemorySecretStore();
    store = await SessionBackupStore.open(root, secrets);
    final bytes = Uint8List.fromList(gzip.encode(utf8.encode('private snapshot')));
    final data = remote.SessionTransferData(
      gzipBytes: bytes,
      totalBytes: bytes.length,
      sha256: crypto.sha256.convert(bytes).toString(),
    );
    backup = SessionBackup(
      id: '00000000000000000000000000000001',
      source: _peer,
      workspaceId: 'source-workspace',
      sessionId: 'source-session',
      title: _backupTitle,
      throughSeq: 42,
      createdAt: DateTime.utc(2026, 11, 19),
      totalBytes: data.totalBytes,
      sha256: data.sha256,
    );
    await store.add(backup, data);
    pending = BackupRestore(
      backupId: backup.id,
      target: _peer,
      workspaceId: _workspace.workspaceId,
      batchId: 'original-batch',
      requestId: 'original-request',
    );
    account = _Account();
    rpc = _Rpc();
    carrier = _Carrier(remote.RemoteHostSession(rpc: rpc, capabilities: const ['session.transfer.import.v1']));
    client = DshClient.withCarrier(carrier);
    owner = 'verified-host';
  });

  tearDown(() async {
    await client.close();
    await rpc.close();
    await account.close();
    await root.delete(recursive: true);
    AppLocale.use(previousLocale);
  });

  Future<void> pump(WidgetTester tester, {String deviceId = _deviceId, bool offline = false}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 1800);
    addTearDown(tester.view.reset);
    account.deviceId = deviceId;
    final connection = HostConnection(client: client, isLocal: false, kind: HostKind.relay, hostId: _host.id);
    await tester.pumpWidget(
      goldenApp(
        home: const SessionBackupPage(),
        brightness: Brightness.light,
        overrides: [
          activeHostProvider.overrideWith(_Active.new),
          readListLiveConnectionProvider.overrideWithValue(offline ? null : connection),
          readListIdentityProvider.overrideWith((ref) => ReadListIdentity(owner)),
          relayBackendProvider.overrideWithValue(DshRemoteRelayBackend(secrets: secrets, account: account)),
          relayAccountProvider.overrideWith(() => _RelayAccount(deviceId)),
          sessionsProvider.overrideWith(_Sessions.new),
          workspacesProvider.overrideWith(_Workspaces.new),
          sessionBackupStoreProvider.overrideWith((ref) async => store),
        ],
      ),
    );
    await _until(tester, () {
      final row = find.widgetWithText(BackupRow, _backupTitle);
      return row.evaluate().isNotEmpty && (offline || tester.widget<BackupRow>(row).onTap != null);
    }, 'live import session and local backup');
  }

  Future<void> openRestore(WidgetTester tester) async {
    await tester.tap(find.text(_backupTitle));
    await _until(tester, () => find.byType(ConfirmDialog).evaluate().isNotEmpty, 'restore confirmation');
  }

  Future<void> submit(WidgetTester tester) async {
    await openRestore(tester);
    await tester.tap(find.widgetWithText(FilledButton, appL10n.backupRestoreAction));
  }

  Future<void> check(WidgetTester tester) => tester.tap(find.widgetWithText(TextButton, appL10n.backupCheck));

  Future<SessionBackupStore> reopen(WidgetTester tester) async =>
      (await tester.runAsync(() => SessionBackupStore.open(root, secrets)))!;

  testWidgets('save one chat without export support, refresh it and search after an offline restart', (tester) async {
    await pump(tester);
    final scope = ProviderScope.containerOf(tester.element(find.byType(SessionBackupPage)));
    (scope.read(sessionsProvider.notifier) as _Sessions).publish([
      SessionSummary.fromJson({'sessionId': 'selected-chat', 'updatedAt': 1}),
    ]);
    await tester.pumpAndSettle();
    final save = find.widgetWithText(SettingsTile, appL10n.backupOfflineSave);
    expect(tester.widget<SettingsTile>(save).onTap, isNull);
    expect(carrier.reads, isEmpty);
    await tester.tap(_chatPicker);
    await tester.pumpAndSettle();
    expect(_options, findsOneWidget, reason: 'the whole workspace needs export support');
    await tester.tap(_option('selected-chat'));
    await tester.pumpAndSettle();
    await tester.tap(save);
    await _until(tester, () => find.byType(OfflineChatRow).evaluate().isNotEmpty, 'one local copy');
    expect(store.offlineChats.single.count, 2);
    carrier.through = 2;
    await tester.tap(find.byTooltip(appL10n.commonUpdate));
    await _until(tester, () => store.offlineChats.single.count == 3, 'manual update');
    expect(store.backups.single.id, backup.id);
    expect(rpc.calls, isEmpty);
    expect(carrier.reads, ['session/projections', 'session/page', 'session/projections', 'session/page']);

    await tester.pumpWidget(const SizedBox());
    store = await reopen(tester);
    carrier.reads.clear();
    await pump(tester, offline: true);
    expect(find.byTooltip(appL10n.commonUpdate), findsNothing);
    await tester.tap(find.text('Offline lesson'));
    await _until(tester, () => find.text('Worked example 2').evaluate().isNotEmpty, 'read without connection');
    await tester.pumpAndSettle();
    expect(find.text('Question about arithmetic'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'EXAMPLE');
    await tester.pumpAndSettle();
    expect(find.text('Question about arithmetic'), findsNothing);
    expect(find.text('Worked example 1'), findsOneWidget);
    expect(find.text('Worked example 2'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'unrelated');
    await tester.pumpAndSettle();
    expect(find.text(appL10n.backupOfflineNoMatch), findsOneWidget);
    Navigator.of(tester.element(find.byType(TextField))).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(appL10n.commonDelete));
    await tester.pumpAndSettle();
    expect(find.text(appL10n.backupOfflineDelete), findsOneWidget);
    expect(store.offlineChats, hasLength(1));
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, appL10n.commonDelete));
    await _until(tester, () => find.byType(OfflineChatRow).evaluate().isEmpty, 'local removal');
    expect((await reopen(tester)).backups.single.id, backup.id);
    expect(carrier.reads, isEmpty);
    expect(rpc.calls, isEmpty);
  });

  testWidgets('changing accounts during a refresh keeps the copy and drops the stale selection', (tester) async {
    await pump(tester);
    final scope = ProviderScope.containerOf(tester.element(find.byType(SessionBackupPage)));
    (scope.read(sessionsProvider.notifier) as _Sessions).publish([
      SessionSummary.fromJson({'sessionId': 'selected-chat', 'updatedAt': 1}),
    ]);
    await tester.pumpAndSettle();
    final save = find.widgetWithText(SettingsTile, appL10n.backupOfflineSave);
    await _choose(tester, _chatPicker, 'selected-chat');
    await tester.tap(save);
    await _until(tester, () => find.byType(OfflineChatRow).evaluate().isNotEmpty, 'first copy');
    final first = store.offlineChats.single;
    carrier.through = 2;
    carrier.holdPage = Completer<void>();
    await tester.tap(find.byTooltip(appL10n.commonUpdate));
    await _until(tester, () => carrier.reads.length == 4, 'waiting for the next page');
    owner = 'another-account';
    scope.invalidate(readListIdentityProvider);
    await tester.pump();
    carrier.holdPage!.complete();
    await _until(tester, () => find.text(appL10n.backupCancelled).evaluate().isNotEmpty, 'outdated source');
    expect(find.byTooltip(appL10n.commonUpdate), findsNothing);
    expect(tester.widget<SettingsTile>(save).onTap, isNull);
    expect((await reopen(tester)).offlineChats.single.id, first.id);
    await tester.tap(find.text('Offline lesson'));
    await _until(tester, () => find.text('Worked example 1').evaluate().isNotEmpty, 'intact previous copy');
    expect(find.text('Worked example 2'), findsNothing);
    expect(carrier.reads, hasLength(4));
  });

  testWidgets('#4473 manual sync skips unchanged chats and downloads a new snapshot after a message', (tester) async {
    carrier.session = remote.RemoteHostSession(
      rpc: rpc,
      capabilities: const ['session.transfer.import.v1', 'session.transfer.export.v1'],
    );
    await pump(tester);
    final save = find.widgetWithText(SettingsTile, appL10n.backupToPhone);
    Future<void> sync(int throughSeq) async {
      rpc.calls.clear();
      rpc.throughSeq = throughSeq;
      await tester.tap(save);
      await _until(tester, () => rpc.methods.contains('session.transfer.export.close'), 'export closed');
      await tester.pumpAndSettle();
    }

    await sync(42);
    expect(rpc.methods, contains('session.transfer.export.read'));
    expect(store.backups.length, 2);
    await tester.tap(find.text(appL10n.backupOnlyNew));
    await tester.pumpAndSettle();
    await sync(42);
    expect(rpc.methods, ['session.transfer.export.open', 'session.transfer.export.close']);
    expect(store.backups.length, 2);
    expect(_messageContaining(appL10n.backupNoNewMessages), findsOneWidget);
    await sync(43);
    expect(rpc.methods, contains('session.transfer.export.read'));
    expect(store.backups.first.throughSeq, 43);
    expect(store.backups.length, 3);
  });

  testWidgets('#4473 cancelling while checking the last backup still reports cancellation', (tester) async {
    carrier.session = remote.RemoteHostSession(
      rpc: rpc,
      capabilities: const ['session.transfer.import.v1', 'session.transfer.export.v1'],
    );
    final checking = _CheckingStore([
      SessionBackup.fromJson({...backup.toJson(), 'workspaceId': _workspace.workspaceId, 'sessionId': 'selected-chat'}),
    ]);
    store = checking;
    rpc.throughSeq = backup.throughSeq;
    await pump(tester);
    await tester.tap(find.text(appL10n.backupOnlyNew));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(SettingsTile, appL10n.backupToPhone));
    await tester.pump();
    expect(rpc.methods, ['session.transfer.export.open']);
    await tester.tap(find.widgetWithText(TextButton, appL10n.commonCancel));
    checking.verdict.complete(true);
    await tester.pumpAndSettle();
    expect(rpc.methods, ['session.transfer.export.open', 'session.transfer.export.close']);
    expect(_messageContaining(appL10n.backupCancelled), findsOneWidget);
    expect(_messageContaining(appL10n.backupNoNewMessages), findsNothing);
  });

  testWidgets('#1143 a workspace refresh cannot retarget an export or a restore', (tester) async {
    carrier.session = remote.RemoteHostSession(
      rpc: rpc,
      capabilities: const ['session.transfer.import.v1', 'session.transfer.export.v1'],
    );
    await pump(tester);
    final scope = ProviderScope.containerOf(tester.element(find.byType(SessionBackupPage)));
    final workspaces = scope.read(workspacesProvider.notifier) as _Workspaces;
    const other = Workspace(workspaceId: 'other', path: '/other', title: 'Other', sessionIds: []);
    final restore = find.widgetWithText(BackupRow, _backupTitle);
    final save = find.widgetWithText(SettingsTile, appL10n.backupToPhone);
    expect(_chosen(tester, _workspacePicker), _workspace.title);

    workspaces.publish([other, _workspace]);
    await tester.pumpAndSettle();
    expect(_chosen(tester, _workspacePicker), _workspace.title);
    workspaces.publish([other]);
    await tester.pumpAndSettle();
    expect(_chosen(tester, _workspacePicker), appL10n.commonNotSet);
    expect(save, findsNothing);
    expect(tester.widget<BackupRow>(restore).onTap, isNull);
    expect(rpc.calls, isEmpty);

    await _choose(tester, _workspacePicker, other.title);
    expect(tester.widget<BackupRow>(restore).onTap, isNotNull);
    await tester.tap(save);
    await _until(tester, () => rpc.calls.length == 2, 'replacement workspace explicitly selected');
    expect(rpc.calls.first.$2['scope'], {'kind': 'workspace', 'workspaceId': other.workspaceId});
  });

  testWidgets('#1143 a temporarily missing selection never expands into a workspace export', (tester) async {
    carrier.session = remote.RemoteHostSession(
      rpc: rpc,
      capabilities: const ['session.transfer.import.v1', 'session.transfer.export.v1'],
    );
    await pump(tester);
    final scope = ProviderScope.containerOf(tester.element(find.byType(SessionBackupPage)));
    final sessions = scope.read(sessionsProvider.notifier) as _Sessions;
    final chat = SessionSummary.fromJson({'sessionId': 'selected-chat', 'updatedAt': 1});
    final save = find.widgetWithText(SettingsTile, appL10n.backupToPhone);

    sessions.publish([chat]);
    await tester.pumpAndSettle();
    await _choose(tester, _chatPicker, chat.sessionId);
    expect(_chosen(tester, _chatPicker), chat.sessionId);
    sessions.loading();
    await tester.pumpAndSettle();
    expect(scope.read(sessionsProvider).value?.single, chat);
    expect(_chosen(tester, _chatPicker), appL10n.commonNotSet);
    expect(tester.widget<SettingsTile>(find.widgetWithText(SettingsTile, appL10n.backupOfflineSave)).onTap, isNull);
    expect(tester.widget<SettingsTile>(save).onTap, isNull);
    sessions.publish([]);
    await tester.pumpAndSettle();
    expect(_chosen(tester, _chatPicker), appL10n.commonNotSet);
    expect(tester.widget<SettingsTile>(save).onTap, isNull);
    expect(rpc.calls, isEmpty);

    sessions.publish([chat]);
    await tester.pumpAndSettle();
    await _choose(tester, _workspacePicker, _workspace.title);
    expect(_chosen(tester, _chatPicker), chat.sessionId);
    await tester.tap(save);
    await _until(tester, () => rpc.calls.length == 2, 'single session exported');
    expect(rpc.calls.first.$2['scope'], {'kind': 'session', 'sessionId': chat.sessionId});
    await tester.pumpAndSettle();

    sessions.publish([]);
    await tester.pumpAndSettle();
    await _choose(tester, _chatPicker, appL10n.backupWorkspace);
    await tester.tap(save);
    await _until(tester, () => rpc.calls.length == 4, 'workspace explicitly selected');
    expect(rpc.calls[2].$2['scope'], {'kind': 'workspace', 'workspaceId': _workspace.workspaceId});
  });

  for (final operation in ['commit', 'status']) {
    Future<void> invoke(WidgetTester tester) async {
      if (operation == 'status') await tester.runAsync(() => store.saveRestore(pending));
      await pump(tester);
      if (operation == 'commit') {
        await submit(tester);
      } else {
        await check(tester);
      }
    }

    testWidgets('$operation retains a partial session across restart and manual checks', (tester) async {
      const id = 'incomplete-session';
      const failure = remote.RemoteRpcException('SESSION_TRANSFER_WRITE_FAILED', 'write failed', details: {
        'sessionId': id,
      });
      rpc.beforeResult = () async => throw failure;
      await invoke(tester);
      final partial = _messageContaining(appL10n.backupPartial(id));
      await _until(tester, () => partial.evaluate().isNotEmpty, 'partial session in pending restores');
      expect(_messageContaining(appL10n.backupRestored(id)), findsNothing);
      expect(_messageContaining(appL10n.backupRestoredDetached(id)), findsNothing);
      expect(rpc.methods, operation == 'commit' ? _commitMethods : ['session.transfer.import.status']);

      await tester.pumpWidget(const SizedBox());
      store = await reopen(tester);
      final saved = store.restores.single;
      expect(saved.pending, isTrue);
      expect(saved.partialSessionId, id);
      expect(saved.sessionId, isNull);
      expect(saved.workspaceAttached, isNull);
      expect(saved.target.identity, _peer.identity);
      expect(saved.workspaceId, _workspace.workspaceId);
      expect(saved.batchId, rpc.calls.first.$2['batchId']);
      expect(saved.requestId, rpc.calls.last.$2['requestId']);
      await pump(tester);
      expect(partial, findsOneWidget);
      rpc.calls.clear();
      await tester.tap(find.text(_backupTitle));
      await tester.pump();
      expect(find.byType(ConfirmDialog), findsNothing);
      expect(rpc.calls, isEmpty);

      rpc.beforeResult = null;
      rpc.statusUnknown = true;
      await check(tester);
      await tester.pump();
      expect(rpc.calls.single.$1, 'session.transfer.import.status');
      expect(rpc.calls.single.$2, {'batchId': saved.batchId, 'requestId': saved.requestId});
      expect((await reopen(tester)).restores.single.toJson(), saved.toJson());
      expect(_messageContaining(appL10n.backupUnknown), findsOneWidget);
      expect(partial, findsOneWidget);
      await tester.tap(find.byTooltip(appL10n.backupAcknowledge));
      await _until(tester, () => find.byType(ConfirmDialog).evaluate().isNotEmpty, 'acknowledgement confirmation');
      await tester.tap(find.widgetWithText(FilledButton, appL10n.commonClear));
      await _until(tester, () => store.restores.isEmpty, 'manual acknowledgement');
      expect((await reopen(tester)).restores, isEmpty);
      expect(rpc.methods, ['session.transfer.import.status']);
    });

    testWidgets('$operation from a legacy Host without a session ID stays a plain error', (tester) async {
      const code = 'SESSION_TRANSFER_WRITE_FAILED';
      rpc.beforeResult = () async => throw const remote.RemoteRpcException(code, 'write failed');
      await invoke(tester);
      await _until(tester, () => _messageContaining(appL10n.backupFailed(code)).evaluate().isNotEmpty, 'Host error');
      final disk = await reopen(tester);
      if (operation == 'commit') {
        expect(disk.restores, isEmpty);
      } else {
        expect(disk.restores.single.toJson(), pending.toJson());
      }
      expect(rpc.methods, operation == 'commit' ? _commitMethods : ['session.transfer.import.status']);
    });

    testWidgets('$operation success keeps the detached session ID when the catalog write fails', (tester) async {
      Uint8List? catalogBeforeFailure;
      rpc.beforeResult = () async {
        catalogBeforeFailure = await File('${root.path}/catalog.enc').readAsBytes();
        // A directory at the temporary-file path fails writes even as root.
        await Directory('${root.path}/catalog.enc.tmp').create();
      };
      await invoke(tester);
      await _until(
        tester,
        () => _messageContaining(appL10n.backupRecordFailed).evaluate().isNotEmpty,
        'known result and local write failure',
      );

      expect(_messageContaining(_restoredId), findsOneWidget);
      expect(_messageContaining(appL10n.backupRestoredDetached(_restoredId)), findsOneWidget);
      expect(_messageContaining(appL10n.backupFailed('BACKUP_STORAGE_ERROR')), findsNothing);
      expect(find.widgetWithText(TextButton, appL10n.commonCancel), findsNothing);
      expect(rpc.methods, operation == 'commit' ? _commitMethods : ['session.transfer.import.status']);
      expect(store.restores, hasLength(1));
      expect(store.restores.single.pending, isTrue);
      expect(store.restores.single.target.identity, _peer.identity);
      final disk = (await tester.runAsync(() => SessionBackupStore.open(root, secrets)))!;
      expect(disk.restores.single.toJson(), store.restores.single.toJson());
      expect(disk.restores.single.sessionId, isNull);
      expect(
        await tester.runAsync(() => File('${root.path}/catalog.enc').readAsBytes()),
        orderedEquals(catalogBeforeFailure!),
      );
      if (operation == 'commit') {
        expect(rpc.calls.first.$2['batchId'], disk.restores.single.batchId);
        expect(rpc.calls.last.$2['requestId'], disk.restores.single.requestId);
      } else {
        expect(rpc.calls.single.$2, {'batchId': pending.batchId, 'requestId': pending.requestId});
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('lost commit and unknown status never reimport; a later detached success is final', (tester) async {
    rpc.beforeResult = () async => throw const remote.RemoteRpcException('RPC_TIMEOUT', 'lost', isLocal: true);
    await pump(tester);
    await submit(tester);
    final unknown = _messageContaining(appL10n.backupUnknown);
    await _until(
      tester,
      () => find.byType(ConfirmDialog).evaluate().isEmpty && unknown.evaluate().isNotEmpty,
      'missing reply after confirmation closes',
    );
    final saved = (await reopen(tester)).restores.single;
    expect(saved.pending, isTrue);
    expect(saved.partialSessionId, isNull);
    expect(saved.batchId, rpc.calls.first.$2['batchId']);
    expect(saved.requestId, rpc.calls.last.$2['requestId']);
    rpc.beforeResult = null;
    rpc.statusUnknown = true;
    await check(tester);
    await tester.pump();
    expect((await reopen(tester)).restores.single.toJson(), saved.toJson());
    rpc.statusUnknown = false;
    await check(tester);
    final detached = _messageContaining(appL10n.backupRestoredDetached(_restoredId));
    await _until(tester, () => detached.evaluate().isNotEmpty, 'detached success');
    expect(find.text(appL10n.backupPending), findsNothing);
    final completed = (await reopen(tester)).restores.single;
    expect(completed.pending, isFalse);
    expect(completed.sessionId, _restoredId);
    expect(completed.workspaceAttached, isFalse);
    expect(rpc.methods, [..._commitMethods, 'session.transfer.import.status', 'session.transfer.import.status']);
    for (final call in rpc.calls.skip(_commitMethods.length)) {
      expect(call.$2, {'batchId': saved.batchId, 'requestId': saved.requestId});
    }
  });

  testWidgets('another device cannot query the original pending request', (tester) async {
    await tester.runAsync(() => store.saveRestore(pending));
    await pump(tester, deviceId: 'replacement-device');
    await tester.tap(find.widgetWithText(TextButton, appL10n.backupCheck));
    await _until(
      tester,
      () => _messageContaining(appL10n.backupOriginalDevice).evaluate().isNotEmpty,
      'original device identity refusal',
    );

    expect(rpc.calls, isEmpty);
    expect(store.restores.single.toJson(), pending.toJson());
    final disk = (await tester.runAsync(() => SessionBackupStore.open(root, secrets)))!;
    expect(disk.restores.single.toJson(), pending.toJson());
  });

  testWidgets('another device on the same Host cannot bypass an unresolved restore', (tester) async {
    await tester.runAsync(() => store.saveRestore(pending));
    await pump(tester, deviceId: 'replacement-device');
    await tester.tap(find.text(_backupTitle));
    await _until(
      tester,
      () => _messageContaining(appL10n.backupUnknown).evaluate().isNotEmpty,
      'pending restore still blocks the same Host',
    );

    expect(find.byType(ConfirmDialog), findsNothing);
    expect(rpc.calls, isEmpty);
    expect(store.restores.single.toJson(), pending.toJson());
    final disk = (await tester.runAsync(() => SessionBackupStore.open(root, secrets)))!;
    expect(disk.restores.single.toJson(), pending.toJson());
  });

  testWidgets('a retired live carrier cancels before import even if its stream still has the old session', (
    tester,
  ) async {
    await pump(tester);
    await openRestore(tester);
    // Deliberately emit no stream event: _stopped must sample the carrier.
    carrier.session = null;
    await tester.tap(find.widgetWithText(FilledButton, appL10n.backupRestoreAction));
    await _until(
      tester,
      () => _messageContaining(appL10n.backupCancelled).evaluate().isNotEmpty,
      'retired carrier cancels the old session',
    );

    expect(rpc.calls, isEmpty);
    expect(store.restores, isEmpty);
    final disk = (await tester.runAsync(() => SessionBackupStore.open(root, secrets)))!;
    expect(disk.restores, isEmpty);
    expect(disk.backups.single.toJson(), backup.toJson());
  });
}

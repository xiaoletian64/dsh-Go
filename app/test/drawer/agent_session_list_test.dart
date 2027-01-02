import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/desktop/ui/right_click.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/features/feature_format.dart' show formatWhen;
import 'package:dsh_app/ui/chat/agent/agent_history_sheet.dart';
import 'package:dsh_app/ui/common/confirm_dialog.dart';
import 'package:dsh_app/ui/shell/drawer/agent_session_list.dart';
import 'package:dsh_app/ui/shell/drawer/session_tile.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_app/ui/workspace/workspace_switcher.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SessionsCarrier extends DshCarrier {
  _SessionsCarrier(this.sessions);

  final List<Map<String, Object?>> sessions;
  final archives = <Map>[];
  int lists = 0;
  bool reject = false;
  Completer<void>? archiveGate;
  Completer<void>? listGate;

  @override
  String get kind => 'remote-test';

  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == agentBackendsCallEndpoint) {
      final request = args['request'] as Map? ?? args;
      if (request['op'] == 'sessions') {
        lists++;
        if (listGate != null) await listGate!.future;
      }
      if (request['op'] == 'session-archive' || request['op'] == 'session-delete') {
        archives.add(request);
        await archiveGate?.future;
        if (reject) throw const DshTransportException('busy');
        sessions.removeWhere((item) => item['id'] == request['sessionId']);
        return const RpcOk({'ok': true, 'result': {}});
      }
      return RpcOk({
        'ok': true,
        'result': {'sessions': sessions},
      });
    }
    return const RpcOk({});
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => Future.error(const DshTransportException('no mux'));

  @override
  Future<void> close() async {}
}

class _FixedHost extends ActiveHostController {
  _FixedHost(this._host);
  final HostRef _host;
  @override
  HostRef build() => _host;
}

class _FixedAgentChat extends AgentChatController {
  _FixedAgentChat(this._view);
  final AgentChatView _view;
  @override
  AgentChatView build() => _view;

  final renames = <String>[];

  @override
  Future<void> renameSession(String title) async => renames.add(title);
}

class _NoRegistry extends WorkspacesController {
  @override
  WorkspacesState build() => const WorkspacesState();
}

class _EditableHost extends HostsController {
  static const ssh = SshHostConfig(id: 'same-id', name: 'Project', host: 'one.invalid', user: 'alice');
  @override
  HostsState build() => const HostsState(loaded: true, ssh: [ssh]);
  void edit(SshHostConfig next) => state = HostsState(loaded: true, ssh: [next]);
}

Widget _tileHost(AgentSessionRow row, {bool folder = true, Locale locale = AppLocale.zhCN}) => MaterialApp(
  theme: buildLightTheme(),
  locale: locale,
  supportedLocales: AppLocale.supported,
  localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
  home: Scaffold(
    body: Center(
      child: SizedBox(
        width: 300,
        child: AgentSessionTile(row: row, folder: folder, onTap: () {}),
      ),
    ),
  ),
);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AppLocale.use(AppLocale.zhCN);
  });
  tearDown(() => AppLocale.use(AppLocale.zhCN));

  group('agentSessionTitle & agentSessionDetail', () {
    final validTime = DateTime(2025, 3, 5, 9, 15);
    final epochZero = DateTime.fromMillisecondsSinceEpoch(0);
    final beforeEpoch = DateTime.fromMillisecondsSinceEpoch(-1000);

    test('localizes default-workspace in title and folder and deduplicates matching subtitle', () {
      const bare = AgentSessionSummary(id: 's1', title: 'default-workspace', cwd: '/home/dev/.dsh/default-workspace');
      expect(agentSessionTitle(bare), '默认工作区');
      expect(agentSessionDetail(bare), '');

      final withTime = AgentSessionSummary(
        id: 's2',
        title: 'default-workspace',
        cwd: '/home/dev/.dsh/default-workspace/',
        updatedAt: validTime,
      );
      expect(agentSessionTitle(withTime), '默认工作区');
      expect(agentSessionDetail(withTime), formatWhen(validTime));

      final namedInDefault = AgentSessionSummary(
        id: 's3',
        title: '排查登录问题',
        cwd: '/home/dev/.dsh/default-workspace',
        updatedAt: validTime,
      );
      expect(agentSessionTitle(namedInDefault), '排查登录问题');
      expect(agentSessionDetail(namedInDefault), '${formatWhen(validTime)} · 默认工作区');
      expect(agentSessionDetail(namedInDefault, folder: false), formatWhen(validTime));

      const emptyTitle = AgentSessionSummary(id: 's4', title: '', cwd: '/home/dev/.dsh/default-workspace');
      expect(agentSessionTitle(emptyTitle), appL10n.commonNewChat);
      expect(agentSessionDetail(emptyTitle), '默认工作区');

      AppLocale.use(AppLocale.en);
      expect(agentSessionTitle(bare), 'Default workspace');
      expect(agentSessionDetail(bare), '');
      expect(agentSessionDetail(namedInDefault), '${formatWhen(validTime)} · Default workspace');
    });

    test('suppresses non-positive timestamps and deduplicates basename titles', () {
      final zeroDup = AgentSessionSummary(id: 's1', title: 'my-repo', cwd: '/work/my-repo', updatedAt: epochZero);
      expect(agentSessionDetail(zeroDup), '');

      final timedDup = AgentSessionSummary(id: 's2', title: 'my-repo', cwd: '/work/my-repo', updatedAt: validTime);
      expect(agentSessionDetail(timedDup), formatWhen(validTime));

      final negativeTime = AgentSessionSummary(id: 's3', title: '修复构建', cwd: '/work/my-repo', updatedAt: beforeEpoch);
      expect(agentSessionDetail(negativeTime), 'my-repo');
      expect(agentSessionDetail(negativeTime, folder: false), '');

      final fullPath = AgentSessionSummary(id: 's4', title: 'my-repo', cwd: '/work/my-repo', updatedAt: epochZero);
      expect(agentSessionDetail(fullPath, path: true), '/work/my-repo');
    });
  });

  testWidgets('a desktop right click on a native session invokes its actions once without selecting', (tester) async {
    var actions = 0;
    var opens = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildLightTheme(),
        locale: AppLocale.zhCN,
        supportedLocales: AppLocale.supported,
        localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
        home: Scaffold(
          body: RightClickAsLongPress(
            child: SessionTile(
              title: 'Native',
              running: false,
              current: false,
              onTap: () => opens++,
              onLongPress: () => actions++,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Native'), kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect((actions, opens), (1, 0));
  });

  group('Codex history archive', () {
    Future<_SessionsCarrier> drawer(
      WidgetTester tester,
      String host, {
      bool supported = true,
      String backendId = 'codex',
      bool projects = false,
      bool canRename = false,
      HostConnection? Function()? replacement,
    }) async {
      final carrier = _SessionsCarrier([
        {'id': 'past', 'title': 'Earlier', 'cwd': '/work'},
        {'id': 'live', 'title': 'Mounted', 'cwd': '/work'},
        if (projects) ...[
          {'id': 'win', 'title': 'Windows project', 'cwd': r'D:\Some App\repo'},
          {'id': 'same', 'title': 'Shared folder', 'cwd': 'd:/some app/repo/'},
          {'id': 'unknown', 'title': 'No directory', 'cwd': ''},
        ],
      ]);
      final client = DshClient.withCarrier(carrier);
      addTearDown(client.close);
      final conn = HostConnection(
        client: client,
        isLocal: false,
        kind: HostKind.computer,
        hostId: host,
        hasDsh: !projects,
      );
      final backend = AgentBackendInfo.fromJson({
        'id': backendId,
        'label': backendId == 'codex' ? 'Codex' : 'Claude',
        'installed': true,
        if (supported && backendId == 'codex') 'canArchiveSessions': true,
        if (supported && backendId == 'claude') 'canDeleteSessions': true,
      });
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeHostProvider.overrideWith(() => _FixedHost(HostRef.computer(host))),
            agentBackendsConnectionProvider.overrideWith((_) => replacement?.call() ?? conn),
            if (projects) ...[
              workspacesProvider.overrideWith(_NoRegistry.new),
              activeConnectionProvider.overrideWithValue(AsyncData(conn)),
            ],
            activeAgentBackendProvider.overrideWithValue(backendId),
            drawerProjectsProvider.overrideWithValue(const []),
            selectedWorkspaceProvider.overrideWithValue(null),
            agentBackendsProvider.overrideWith(
              (ref) async => AgentBackendsSnapshot(
                backends: [backend],
                live: [
                  AgentLiveSession(
                    key: '$backendId/live',
                    backendId: backendId,
                    sessionId: 'live',
                    cwd: '/work',
                    status: 'idle',
                  ),
                ],
              ),
            ),
            agentChatProvider.overrideWith(
              () => _FixedAgentChat(
                canRename
                    ? AgentChatView(
                        backendId: backendId,
                        session: AgentLiveSession(
                          key: '$backendId/now',
                          backendId: backendId,
                          sessionId: 'now',
                          cwd: '/work',
                          status: 'idle',
                          title: 'Current',
                        ),
                        capabilities: const AgentSessionCapabilities(rename: true),
                      )
                    : AgentChatView(backendId: backendId, saved: (sessionId: 'now', cwd: '/work', title: 'Current')),
              ),
            ),
          ],
          child: MaterialApp(
            theme: buildLightTheme(),
            locale: AppLocale.zhCN,
            supportedLocales: AppLocale.supported,
            localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
            home: Scaffold(
              body: projects
                  ? Column(
                      children: [
                        WorkspaceSwitcher(onManage: () {}),
                        Expanded(child: AgentSessionDrawerList(onClose: () {})),
                      ],
                    )
                  : RightClickAsLongPress(child: AgentSessionDrawerList(onClose: () {})),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return carrier;
    }

    testWidgets('#4082 an agents-only host can select a history directory without scanning', (tester) async {
      final carrier = await drawer(tester, 'history-dirs', projects: true);
      final app = ProviderScope.containerOf(tester.element(find.byType(AgentSessionDrawerList)));
      expect(carrier.lists, 1);
      await tester.tap(find.text(appL10n.remoteWorkspaceAllChats));
      await tester.pumpAndSettle();
      expect(find.text(appL10n.remoteWorkspaceAdd), findsNothing);
      expect(find.text(r'D:\Some App\repo'), findsOneWidget);
      expect(find.text('d:/some app/repo/'), findsNothing);
      await tester.tap(find.text(r'D:\Some App\repo'));
      await tester.pumpAndSettle();
      expect(find.text('Windows project'), findsOneWidget);
      expect(find.text('Shared folder'), findsOneWidget);
      expect(find.text('Earlier'), findsNothing);
      expect(find.text('No directory'), findsNothing);
      expect(app.read(agentChatCwdProvider), r'D:\Some App\repo');
      expect(app.read(selectedWorkspaceProvider), isNull);
      expect(carrier.lists, 1);
      await tester.tap(find.descendant(of: find.byType(WorkspaceSwitcher), matching: find.text('repo')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(appL10n.remoteWorkspaceAllChats));
      await tester.pumpAndSettle();
      expect(find.text('Earlier'), findsOneWidget);
      expect(app.read(agentChatCwdProvider), isNull);
      expect(carrier.lists, 1);
    });

    test('#4082 editing the target clears the folder even with an unchanged SSH id and client', () async {
      final hosts = _EditableHost();
      final carrier = _SessionsCarrier([
        {'id': 'old', 'title': 'Only Alice', 'cwd': '/alice'},
      ]);
      final client = DshClient.withCarrier(carrier);
      addTearDown(client.close);
      final conn = HostConnection(client: client, kind: HostKind.ssh, hostId: 'same-id', isLocal: false);
      final app = ProviderContainer(
        overrides: [
          hostsProvider.overrideWith(() => hosts),
          activeHostProvider.overrideWith(() => _FixedHost(const HostRef.ssh('same-id'))),
          activeAgentBackendProvider.overrideWithValue('codex'),
          activeConnectionProvider.overrideWithValue(AsyncData(conn)),
          agentBackendsConnectionProvider.overrideWithValue(conn),
          selectedWorkspaceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(app.dispose);
      app.listen(agentSessionsProvider(null), (_, _) {});
      await app.read(agentSessionsProvider(null).notifier).refresh();
      expect(app.read(agentHistoryFoldersProvider).counts, {'/alice': 1});
      app.read(agentHistoryFoldersProvider.notifier).select('/alice');
      hosts.edit(_EditableHost.ssh.copyWith(name: 'Renamed'));
      expect(app.read(agentChatCwdProvider), '/alice');
      hosts.edit(_EditableHost.ssh.copyWith(user: 'bob'));
      expect(app.read(agentChatCwdProvider), isNull);
      expect(app.read(agentHistoryFoldersProvider).counts, isEmpty);
      expect(app.read(agentSessionsProvider(null)).sessions, isEmpty);
      carrier.sessions
        ..clear()
        ..add({'id': 'new', 'title': 'Only Bob', 'cwd': '/bob'});
      app.read(agentSessionsProvider(null).notifier).refreshIfStale();
      expect(carrier.lists, 2);
      await app.read(agentSessionsProvider(null).notifier).refresh();
      expect(app.read(agentHistoryFoldersProvider).counts, {'/bob': 1});
      final delayed = carrier.listGate = Completer<void>();
      final pending = app.read(agentSessionsProvider(null).notifier).refresh();
      hosts.edit(_EditableHost.ssh);
      expect(app.read(agentSessionsProvider(null)).sessions.single.title, 'Only Alice');
      app.read(agentSessionsProvider(null).notifier).refreshIfStale();
      delayed.complete();
      await pending;
      expect(carrier.lists, 3);
      expect(app.read(agentHistoryFoldersProvider).counts, {'/alice': 1});
      expect(app.read(agentChatCwdProvider), isNull);
      app.read(agentHistoryFoldersProvider.notifier).select('/alice');
      await app.read(workspacePrefsProvider.notifier).select('registered');
      expect(app.read(agentHistoryFoldersProvider).selected, isNull);
    });

    Future<void> chooseArchive(WidgetTester tester) async {
      await tester.longPress(find.text('Earlier'));
      await tester.pumpAndSettle();
      expect(find.text(appL10n.shellCopySessionId), findsOneWidget);
      await tester.tap(find.text(appL10n.shellArchive));
      await tester.pumpAndSettle();
      expect(find.text(appL10n.shellCodexArchiveConfirm), findsOneWidget);
    }

    testWidgets('a desktop right click offers the same archive confirmation exactly once', (tester) async {
      final carrier = await drawer(tester, 'archive-desktop');
      await tester.tap(find.text('Earlier'), kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text(appL10n.shellCopySessionId), findsOneWidget);
      await tester.tap(find.text(appL10n.shellArchive));
      await tester.pumpAndSettle();
      expect(find.text(appL10n.shellCodexArchiveConfirm), findsOneWidget);
      await tester.tap(find.text(appL10n.commonCancel));
      await tester.pumpAndSettle();
      expect(find.byType(ConfirmDialog), findsNothing);
      expect(carrier.archives, isEmpty);
    });

    testWidgets('only confirmation archives and removes the row from all lists on this host', (tester) async {
      final carrier = await drawer(tester, 'archive-success');
      final app = ProviderScope.containerOf(tester.element(find.byType(AgentSessionDrawerList)));
      final folder = agentSessionsProvider('/work');
      final sub = app.listen(folder, (_, _) {});
      await app.read(folder.notifier).refresh();
      await chooseArchive(tester);
      await tester.tap(find.text(appL10n.commonCancel));
      await tester.pumpAndSettle();
      expect(carrier.archives, isEmpty);
      await chooseArchive(tester);
      await tester.tap(find.text(appL10n.shellArchive));
      await tester.pumpAndSettle();
      expect(carrier.archives.single, containsPair('sessionId', 'past'));
      expect(carrier.archives.single, containsPair('backend', 'codex'));
      expect(carrier.archives.single, containsPair('cwd', '/work'));
      expect(find.text('Earlier'), findsNothing);
      expect(sub.read().sessions.map((s) => s.id), ['live']);
      final cache = (await SharedPreferences.getInstance()).getString(
        'agent_sessions_v1.computer.archive-success.codex',
      );
      expect(cache, isNot(contains('past')));
      expect(cache, contains('live'));
    });

    testWidgets('#3802 a private ACP title survives reopen, stays on this host and can be cleared', (tester) async {
      Future<void> open(String host, {String backend = 'acp:agy'}) async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await drawer(tester, host, backendId: backend);
      }

      Future<void> alias(String title, String name) async {
        await tester.longPress(find.text(title));
        await tester.pumpAndSettle();
        await tester.tap(find.text(appL10n.commonRename));
        await tester.pumpAndSettle();
        expect(find.text(appL10n.remoteHostAliasHint), findsOneWidget);
        await tester.enterText(find.byType(TextField), name);
        await tester.tap(find.text(appL10n.commonSave));
        await tester.pumpAndSettle();
      }

      await open('one');
      await alias('Earlier', '  Review notes  ');
      expect(find.text('Review notes'), findsOneWidget);
      await alias('Current', 'My project');
      expect(find.text('My project'), findsOneWidget);
      await open('other');
      expect(find.text('Earlier'), findsOneWidget);
      expect(find.text('Current'), findsOneWidget);
      await open('one', backend: 'acp:gemini');
      expect(find.text('Earlier'), findsOneWidget);
      await open('one');
      expect(find.text('My project'), findsOneWidget);
      final navigator = Navigator.of(tester.element(find.byType(AgentSessionDrawerList)));
      AgentSessionSummary? selected;
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => Scaffold(
              body: AgentHistorySheet(label: 'Agent', onPick: (value) => selected = value),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Review notes'));
      expect(selected?.title, 'Earlier');
      navigator.pop();
      await tester.pumpAndSettle();

      await alias('Review notes', '');
      expect(find.text('Earlier'), findsOneWidget);
      await open('one');
      expect(find.text('Earlier'), findsOneWidget);
    });

    testWidgets('#3802 only the current, rename-capable session can be edited on the same client', (tester) async {
      const host = 'rename-reconnect';
      HostConnection? replacement;
      await drawer(tester, host, canRename: true, replacement: () => replacement);
      final app = ProviderScope.containerOf(tester.element(find.byType(AgentSessionDrawerList)));
      final chat = app.read(agentChatProvider.notifier) as _FixedAgentChat;
      await tester.longPress(find.text('Mounted'));
      await tester.pumpAndSettle();
      expect(find.text(appL10n.commonRename), findsNothing);
      await tester.tapAt(const Offset(200, 20));
      await tester.pumpAndSettle();

      Future<void> edit() async {
        await tester.longPress(find.text('Current'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(appL10n.commonRename));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '   Project A   ');
      }

      await edit();
      final client = DshClient.withCarrier(_SessionsCarrier([]));
      addTearDown(client.close);
      replacement = HostConnection(client: client, isLocal: false, kind: HostKind.computer, hostId: host);
      app.invalidate(agentBackendsConnectionProvider);
      await tester.pumpAndSettle();
      await tester.tap(find.text(appL10n.commonSave));
      await tester.pumpAndSettle();
      expect(chat.renames, isEmpty);

      await edit();
      await tester.tap(find.text(appL10n.commonSave));
      await tester.pumpAndSettle();
      expect(chat.renames, ['Project A']);
    });

    testWidgets('live and current rows keep copy only, a failed archive keeps the row', (tester) async {
      final carrier = await drawer(tester, 'archive-failed');
      for (final title in ['Mounted', 'Current']) {
        await tester.longPress(find.text(title));
        await tester.pumpAndSettle();
        expect(find.text(appL10n.shellArchive), findsNothing);
        expect(find.text(appL10n.commonRename), findsNothing);
        await tester.tapAt(const Offset(200, 20));
        await tester.pumpAndSettle();
      }
      carrier.reject = true;
      await chooseArchive(tester);
      await tester.tap(find.text(appL10n.shellArchive));
      await tester.pumpAndSettle();
      expect(find.text('Earlier'), findsOneWidget);
      expect(find.text(appL10n.shellArchiveFailed), findsOneWidget);
    });

    testWidgets('switching hosts while confirming never archives a same-id row on another host', (tester) async {
      final carrier = await drawer(tester, 'archive-switch');
      final app = ProviderScope.containerOf(tester.element(find.byType(AgentSessionDrawerList)));
      await chooseArchive(tester);
      app.read(activeHostProvider.notifier).select(const HostRef.computer('other'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(appL10n.shellArchive));
      await tester.pumpAndSettle();
      expect(carrier.archives, isEmpty);
    });

    testWidgets('a replacement client needs a new confirmation for the same host and session', (tester) async {
      const host = 'archive-reconnect';
      HostConnection? replacement;
      final original = await drawer(tester, host, replacement: () => replacement);
      final app = ProviderScope.containerOf(tester.element(find.byType(AgentSessionDrawerList)));
      await chooseArchive(tester);

      final next = _SessionsCarrier([
        {'id': 'past', 'title': 'Earlier', 'cwd': '/work'},
      ]);
      final client = DshClient.withCarrier(next);
      addTearDown(client.close);
      replacement = HostConnection(client: client, isLocal: false, kind: HostKind.computer, hostId: host);
      app.invalidate(agentBackendsConnectionProvider);
      await tester.pumpAndSettle();
      await tester.tap(find.text(appL10n.shellArchive));
      await tester.pumpAndSettle();
      expect(original.archives, isEmpty);
      expect(next.archives, isEmpty);
      expect(find.text('Earlier'), findsOneWidget);

      await chooseArchive(tester);
      await tester.tap(find.text(appL10n.shellArchive));
      await tester.pumpAndSettle();
      expect(original.archives, isEmpty);
      expect(next.archives.single, containsPair('sessionId', 'past'));
      expect(find.text('Earlier'), findsNothing);
    });

    testWidgets('a late archive cannot erase the replacement client’s fresh inventory', (tester) async {
      const host = 'archive-late';
      HostConnection? replacement;
      final original = await drawer(tester, host, replacement: () => replacement);
      final app = ProviderScope.containerOf(tester.element(find.byType(AgentSessionDrawerList)));
      original.archiveGate = Completer<void>();
      await chooseArchive(tester);
      await tester.tap(find.text(appL10n.shellArchive));
      await tester.pumpAndSettle();
      expect(original.archives.single, containsPair('sessionId', 'past'));

      final next = _SessionsCarrier([
        {'id': 'past', 'title': 'New host title', 'cwd': '/work'},
      ]);
      final client = DshClient.withCarrier(next);
      addTearDown(client.close);
      replacement = HostConnection(client: client, isLocal: false, kind: HostKind.computer, hostId: host);
      app.invalidate(agentBackendsConnectionProvider);
      await tester.pumpAndSettle();
      await app.read(agentSessionsProvider(null).notifier).refresh();
      await tester.pumpAndSettle();
      expect(find.text('New host title'), findsOneWidget);
      original.archiveGate!.complete();
      await tester.pumpAndSettle();

      expect(next.archives, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('agent_sessions_v1.computer.$host.codex'), contains('New host title'));
      app.invalidate(agentSessionsProvider(null));
      expect(app.read(agentSessionsProvider(null)).sessions.single.title, 'New host title');
    });

    testWidgets('#4077 only a confirmed saved Claude row issues a deletion on its own host', (tester) async {
      final carrier = await drawer(tester, 'delete-claude', backendId: 'claude');
      for (final title in ['Current', 'Mounted']) {
        await tester.longPress(find.text(title));
        await tester.pumpAndSettle();
        expect(find.text(appL10n.shellDeletePermanently), findsNothing);
        await tester.tapAt(const Offset(200, 20));
        await tester.pumpAndSettle();
      }
      Future<void> confirm() async {
        await tester.longPress(find.text('Earlier'));
        await tester.pumpAndSettle();
        expect(find.text(appL10n.shellArchive), findsNothing);
        await tester.tap(find.text(appL10n.shellDeletePermanently));
        await tester.pumpAndSettle();
        expect(find.text(appL10n.shellAgentDeleteConfirm), findsOneWidget);
      }

      await confirm();
      await tester.tap(find.text(appL10n.commonCancel));
      await tester.pumpAndSettle();
      expect(carrier.archives, isEmpty);
      await confirm();
      await tester.tap(find.text(appL10n.commonDelete));
      await tester.pumpAndSettle();
      final action = carrier.archives.single;
      expect(action['op'], 'session-delete');
      expect(action['backend'], 'claude');
      expect(action['sessionId'], 'past');
      expect(action['cwd'], '/work');
      expect(find.text('Earlier'), findsNothing);
    });

    testWidgets('#4077 a switch while the delete dialog is open invalidates the selection', (tester) async {
      final carrier = await drawer(tester, 'delete-owner', backendId: 'claude');
      final app = ProviderScope.containerOf(tester.element(find.byType(AgentSessionDrawerList)));
      await tester.longPress(find.text('Earlier'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(appL10n.shellDeletePermanently));
      await tester.pumpAndSettle();
      app.read(activeHostProvider.notifier).select(const HostRef.computer('replacement'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(appL10n.commonDelete));
      await tester.pumpAndSettle();
      expect(carrier.archives, isEmpty);
    });

    testWidgets('#4077 hide on this device survives a refresh and restart without an archive', (tester) async {
      const host = 'local-hide';
      final carrier = await drawer(tester, host, supported: false);
      final app = ProviderScope.containerOf(tester.element(find.byType(AgentSessionDrawerList)));
      await tester.longPress(find.text('Earlier'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅在本机隐藏'));
      await tester.pumpAndSettle();
      expect(carrier.archives, isEmpty);
      expect(find.text('Earlier'), findsNothing);
      await app.read(agentSessionsProvider(null).notifier).refresh();
      await tester.pumpAndSettle();
      expect(app.read(agentSessionRowsProvider(null)).map((row) => row.session.id), isNot(contains('past')));
      expect(app.read(agentSessionsProvider(null)).sessions.map((s) => s.id), contains('past'));
      await tester.pumpWidget(const SizedBox.shrink());
      await drawer(tester, 'other-hidden', supported: false);
      expect(find.text('Earlier'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      final after = await drawer(tester, host, supported: false);
      expect(find.text('Earlier'), findsNothing);
      await tester.tap(find.text('本机已隐藏'));
      await tester.pumpAndSettle();
      expect(find.text('Earlier'), findsOneWidget);
      await tester.tap(find.text('恢复显示'));
      await tester.pumpAndSettle();
      expect(find.text('本机已隐藏'), findsNothing);
      expect(find.text('Earlier'), findsOneWidget);
      expect(after.archives, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await drawer(tester, host, supported: false);
      expect(find.text('Earlier'), findsOneWidget);
    });

    testWidgets('#4077 no local hiding for a current or mounted session', (tester) async {
      await drawer(tester, 'hide-live', supported: false);
      for (final title in ['Current', 'Mounted']) {
        await tester.longPress(find.text(title));
        await tester.pumpAndSettle();
        expect(find.text('仅在本机隐藏'), findsNothing);
        expect(
          find.text(title == 'Current' ? appL10n.shellAgentCurrentHint : appL10n.shellAgentInUseHint),
          findsOneWidget,
        );
        await tester.tapAt(const Offset(200, 20));
        await tester.pumpAndSettle();
      }
    });

    testWidgets('an older host offers local hiding, never archive', (tester) async {
      await drawer(tester, 'archive-old', supported: false);
      await tester.longPress(find.text('Earlier'));
      await tester.pumpAndSettle();
      expect(find.text(appL10n.shellAgentLocalOnlyHint), findsOneWidget);
      expect(find.text(appL10n.shellCopySessionId), findsOneWidget);
      expect(find.text(appL10n.shellArchive), findsNothing);
    });
  });

  group('AgentSessionTile', () {
    testWidgets('long press previews an external session ID and copies it only on request', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      const session = AgentSessionSummary(id: 'external-123', title: 'Build', cwd: '/project');
      await tester.pumpWidget(_tileHost((session: session, running: false, current: false)));
      await tester.pumpAndSettle();
      await tester.longPress(find.byType(AgentSessionTile));
      await tester.pumpAndSettle();
      expect(find.text(session.id), findsOneWidget);
      expect(copied, isNull);
      await tester.tap(find.text('复制对话 ID'));
      await tester.pumpAndSettle();
      expect(copied, session.id);
    });

    testWidgets('hides 1970 timestamp, localizes default-workspace, and compacts to single-line height', (
      tester,
    ) async {
      final row = (
        session: AgentSessionSummary(
          id: 's1',
          title: 'default-workspace',
          cwd: '/home/dev/.dsh/default-workspace',
          updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
        ),
        running: false,
        current: false,
      );

      await tester.pumpWidget(_tileHost(row));
      await tester.pumpAndSettle();

      expect(find.text('默认工作区'), findsOneWidget);
      expect(find.textContaining('default-workspace'), findsNothing);
      expect(find.textContaining('1970'), findsNothing);
      expect(tester.getSize(find.byType(AgentSessionTile)).height, closeTo(SessionTile.height, 0.01));
    });

    testWidgets('keeps time-only subtitle when default-workspace title matches folder', (tester) async {
      final validTime = DateTime(2025, 3, 5, 9, 15);
      final row = (
        session: AgentSessionSummary(
          id: 's2',
          title: 'default-workspace',
          cwd: '/home/dev/.dsh/default-workspace',
          updatedAt: validTime,
        ),
        running: false,
        current: false,
      );

      await tester.pumpWidget(_tileHost(row));
      await tester.pumpAndSettle();

      expect(find.text('默认工作区'), findsOneWidget);
      expect(find.text(formatWhen(validTime)), findsOneWidget);
      expect(tester.getSize(find.byType(AgentSessionTile)).height, closeTo(AgentSessionTile.height, 0.01));
    });

    testWidgets('localizes default-workspace in English and compacts duplicate folder row', (tester) async {
      AppLocale.use(AppLocale.en);
      final row = (
        session: const AgentSessionSummary(
          id: 's3',
          title: 'default-workspace',
          cwd: '/home/dev/.dsh/default-workspace',
        ),
        running: false,
        current: false,
      );

      await tester.pumpWidget(_tileHost(row, locale: AppLocale.en));
      await tester.pumpAndSettle();

      expect(find.text('Default workspace'), findsOneWidget);
      expect(find.textContaining('default-workspace'), findsNothing);
      expect(tester.getSize(find.byType(AgentSessionTile)).height, closeTo(SessionTile.height, 0.01));
    });
  });

  group('sorting with null and non-positive timestamps', () {
    test('#3853 the current session joins its Windows folder without folding POSIX case', () {
      for (final (cwd, selected, visible) in [
        (r'D:\Projects\Work', 'd:/projects/work/', true),
        (r'D:\Projects\Work', 'd:/projects/work2', false),
        (r'\\Server\Team\Work', '//server/team/work', true),
        ('/home/Team', '/home/team', false),
        ('/home/Team', '/home/Team/', true),
      ]) {
        final container = ProviderContainer(
          overrides: [
            activeHostProvider.overrideWith(() => _FixedHost(const HostRef.computer('folders'))),
            activeAgentBackendProvider.overrideWithValue('codex'),
            agentBackendsConnectionProvider.overrideWithValue(null),
            agentBackendsProvider.overrideWith((ref) async => null),
            agentChatProvider.overrideWith(
              () => _FixedAgentChat(
                AgentChatView(backendId: 'codex', saved: (sessionId: 'now', cwd: cwd, title: 'In progress')),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        final rows = container.read(agentSessionRowsProvider(selected));
        expect(rows.any((row) => row.current), visible, reason: '$cwd in $selected');
      }
    });

    test('unrelated CLI probes do not rebuild history but live transitions do', () async {
      final client = DshClient.withCarrier(
        _SessionsCarrier([
          for (var i = 0; i < 300; i++) {'id': 's$i', 'title': 'Chat $i', 'cwd': '/work'},
        ]),
      );
      addTearDown(client.close);
      const host = HostRef.computer('probes');
      final conn = HostConnection(client: client, isLocal: false, kind: host.kind, hostId: host.id);
      var pass = 0;
      var status = 'idle';
      final c = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(host)),
          agentBackendsConnectionProvider.overrideWithValue(conn),
          activeAgentBackendProvider.overrideWithValue('codex'),
          agentBackendsProvider.overrideWith(
            (ref) => AgentBackendsSnapshot(
              backends: [
                AgentBackendInfo.fromJson({'id': 'other-$pass', 'label': 'Other'}),
              ],
              live: [
                AgentLiveSession(key: 'codex/s1', backendId: 'codex', sessionId: 's1', cwd: '/work', status: status),
                AgentLiveSession(
                  key: 'other/$pass',
                  backendId: 'other',
                  sessionId: '$pass',
                  cwd: '/',
                  status: 'running',
                ),
              ],
            ),
          ),
          agentChatProvider.overrideWith(
            () => _FixedAgentChat(
              AgentChatView(backendId: 'codex', saved: (sessionId: 's0', cwd: '/work', title: 'Current')),
            ),
          ),
        ],
      );
      addTearDown(c.dispose);
      final rows = agentSessionRowsProvider(null);
      var changes = 0;
      c.listen(rows, (_, _) => changes++);
      await c.read(agentSessionsProvider(null).notifier).refresh();
      await c.pump();
      expect(c.read(rows), hasLength(300));
      changes = 0;
      for (pass = 1; pass <= 16; pass++) {
        c.invalidate(agentBackendsProvider);
        await c.pump();
      }
      expect(changes, 0);
      status = 'requires-action';
      c.invalidate(agentBackendsProvider);
      await c.pump();
      expect(c.read(rows).singleWhere((row) => row.session.id == 's1').running, isTrue);
      expect(changes, 1);
    });

    test('AgentSessionsController and agentSessionRowsProvider sort cleanly without 1970 persistence', () async {
      final tOld = DateTime(2025, 1, 10, 8, 0).millisecondsSinceEpoch;
      final tNew = DateTime(2025, 6, 20, 12, 0).millisecondsSinceEpoch;
      final carrier = _SessionsCarrier([
        {'id': 'zero', 'title': 'default-workspace', 'cwd': '/w/default-workspace', 'updatedAt': 0},
        {'id': 'older', 'title': 'Old', 'cwd': '/w/proj', 'updatedAt': tOld},
        {'id': 'missing', 'title': 'None', 'cwd': '/w/proj'},
        {'id': 'newer', 'title': 'New', 'cwd': '/w/proj', 'updatedAt': tNew},
      ]);
      final client = DshClient.withCarrier(carrier);
      addTearDown(client.close);
      final conn = HostConnection(client: client, isLocal: false, kind: HostKind.computer, hostId: 'sort-test-host');
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(const HostRef.computer('sort-test-host'))),
          activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(conn)),
          activeAgentBackendProvider.overrideWithValue('acp:dsh'),
          agentBackendsProvider.overrideWith((ref) async => const AgentBackendsSnapshot(backends: [], live: [])),
          agentChatProvider.overrideWith(
            () => _FixedAgentChat(
              AgentChatView(
                backendId: 'acp:dsh',
                saved: (sessionId: 'zero', cwd: '/w/default-workspace', title: 'default-workspace'),
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.listen(agentSessionsProvider(null), (_, _) {});
      await container.read(agentSessionsProvider(null).notifier).refresh();

      final storedList = container.read(agentSessionsProvider(null)).sessions;
      expect(storedList.take(2).map((s) => s.id), ['newer', 'older']);
      expect(storedList.skip(2).map((s) => s.updatedAt), [null, null]);

      // Untimestamped current session sorts first; valid timestamps follow newest-first; others last.
      final rows = container.read(agentSessionRowsProvider(null));
      expect(rows.map((r) => r.session.id), ['zero', 'newer', 'older', 'missing']);
      expect(rows.first.current, isTrue);
      expect(rows.first.session.updatedAt, isNull);

      // Persisted cache must not store updatedAt: 0.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('agent_sessions_v1.computer.sort-test-host.acp:dsh');
      expect(raw, isNotNull);
      final cachedRows = ((jsonDecode(raw!) as Map)[''] as Map)['rows'] as List;
      final zeroRow = cachedRows.cast<Map>().singleWhere((r) => r['id'] == 'zero');
      expect(zeroRow.containsKey('updatedAt'), isFalse);
    });
  });
}

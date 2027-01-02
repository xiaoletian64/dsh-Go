import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/shell/home_shell.dart';
import 'package:dsh_app/ui/shell/sessions_drawer.dart';
import 'package:dsh_app/ui/workspace/workspace_switcher.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import 'support.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a workspace filter does not strand unassigned chats, including empty ones', (tester) async {
    usePhoneSurface(tester);
    final host = FakeWorkspaceHost();
    final time = DateTime.utc(2026, 12, 25);
    host.seedSession('empty', 'Started on desktop', time);
    host.sessions.last['blank'] = true;
    host.seedSession('old', 'Unassigned', time);
    host.seedSession('member', 'In workspace', time);
    host.seedSession('hidden', 'Archive', time);
    host.archived.add('hidden');
    // Every session even has this cwd. Only explicit membership counts.
    final workspace = host.seedWorkspace('/root/workspace', sessionIds: ['member']);
    final id = workspace['workspaceId'] as String;
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        overrides: workspaceOverrides(host, current: null, prefs: WorkspacePrefs(loaded: true, selected: id)),
        home: HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
      ),
    );
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
    }

    await settle();
    final container = ProviderScope.containerOf(tester.element(find.byType(SessionsDrawer)));
    expect(container.read(sessionsProvider).requireValue.map((s) => s.sessionId), unorderedEquals(['old', 'member']));
    expect(find.text('Started on desktop'), findsNothing);
    await tester.tap(find.descendant(of: find.byType(WorkspaceSwitcher), matching: find.byType(InkWell)));
    await settle();
    await tester.tap(find.text(appL10n.remoteWorkspaceUngrouped));
    await settle();
    final sheet = find.byType(BottomSheet);
    expect(find.descendant(of: sheet, matching: find.text('Unassigned')), findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.text('Archive')), findsNothing);
    expect(find.descendant(of: sheet, matching: find.text('In workspace')), findsNothing);
    await tester.tap(find.text('Started on desktop'));
    await settle();
    expect(container.read(currentSessionProvider), 'empty');
    expect(container.read(workspacePrefsProvider).selected, id);
    expect(find.byType(WorkspaceSheet), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('filter by id, update membership live and keep empty chats out of All', (tester) async {
    usePhoneSurface(tester);
    final host = FakeWorkspaceHost();
    final w = host.seedWorkspace('/root/workspace');
    for (var i = 0; i < 10; ++i) {
      host.seedSession('external-$i', '', DateTime.utc(2026, 12, 25, i));
      host.sessions.last['blank'] = true;
    }
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        overrides: workspaceOverrides(host, current: null, prefs: const WorkspacePrefs(loaded: true)),
        home: HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
      ),
    );
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
    }

    await settle();
    final container = ProviderScope.containerOf(tester.element(find.byType(SessionsDrawer)));
    expect(container.read(sessionsProvider).requireValue, isEmpty);
    await tester.tap(find.descendant(of: find.byType(WorkspaceSwitcher), matching: find.byType(InkWell)));
    await settle();
    await tester.tap(find.text(appL10n.remoteWorkspaceUngrouped));
    await settle();
    final input = find.descendant(of: find.byType(BottomSheet), matching: find.byType(EditableText));
    await tester.enterText(input, 'EXTERNAL-2');
    await tester.pump();
    expect(find.text(appL10n.commonUntitledChat), findsOneWidget);
    expect(find.textContaining('external-2'), findsOneWidget);
    host.push({
      'type': 'upsert',
      'workspace': {
        ...w,
        'sessionIds': ['external-2'],
      },
    });
    await settle();
    expect(find.textContaining('external-2'), findsNothing);
    expect(find.text(appL10n.botsNoResults), findsOneWidget);
    expect(container.read(currentSessionProvider), isNull);
  });

  testWidgets('the external agent picker never lists unassigned DSH sessions', (tester) async {
    usePhoneSurface(tester);
    final host = FakeWorkspaceHost()
      ..seedWorkspace('/root/workspace')
      ..seedSession('dsh', 'DSH only', DateTime.utc(2026));
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        overrides: [
          ...workspaceOverrides(host, prefs: const WorkspacePrefs(loaded: true)),
          activeAgentBackendProvider.overrideWithValue('test-backend'),
        ],
        home: Scaffold(
          body: WorkspaceSwitcher(onManage: () {}, onChatShown: () {}),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    final reads = host.argsOf('session/list').length;
    await tester.tap(find.descendant(of: find.byType(WorkspaceSwitcher), matching: find.byType(InkWell)));
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceSheet), findsOneWidget);
    expect(find.text(appL10n.remoteWorkspaceUngrouped), findsNothing);
    expect(host.argsOf('session/list'), hasLength(reads));
  });
}

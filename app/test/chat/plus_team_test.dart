import 'dart:async';

import 'package:dsh_app/plugins/seams/seat_state.dart' show webBootProvider;
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/agents/team_page.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/chat/widgets/plus_panel.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../agents/support.dart';
import 'support/harness.dart';

class _Host extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;

  @override
  void select(HostRef host) => state = host;
}

class _FreshRuntime extends StaticRuntime {
  @override
  LocalRuntimeState build() => const LocalRuntimeState(
    loaded: true,
    status: RuntimeStatus(phase: RuntimePhase.running, dshVersion: '0.3.0-rc.2'),
  );
}

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));
  final entry = find.byKey(const ValueKey('plus-team'));

  testWidgets('a fresh SSH host can advertise built-in teams before any lead is listed', (t) async {
    usePhoneView(t);
    final chat = ChatHarness(extra: agentsOverrides({}));
    final connection = HostConnection(client: fakeConnection.client, isLocal: false, kind: HostKind.ssh, hostId: 'pc');
    await t.pumpWidget(
      testApp(
        const Scaffold(body: Text('open')),
        overrides: [
          activeConnectionProvider.overrideWithValue(AsyncData(connection)),
          ...chat.overrides.skip(1),
          webBootProvider.overrideWith(
            (_) async => const WebBootGraph(
              rev: 'one',
              release: WebBootRelease(version: '0.3.0-rc.2'),
            ),
          ),
        ],
      ),
    );
    await pumpFrames(t);
    final result = showPlusPanel(t.element(find.text('open')));
    await pumpFrames(t, 8);
    expect(entry, findsOneWidget);
    await t.binding.handlePopRoute();
    await pumpFrames(t, 8);
    expect(await result, isNull);
    expect(chat.sessions.creates, 0);
  });

  testWidgets('first team on a fresh 0.3 host never opens on another host after a delayed create', (t) async {
    usePhoneView(t);
    final host = _Host();
    final chat = ChatHarness(
      runtime: _FreshRuntime.new,
      extra: [...agentsOverrides({}), activeHostProvider.overrideWith(() => host)],
    );
    final gate = chat.sessions.gate = Completer<void>();
    await t.pumpWidget(testApp(const ChatScreen(), overrides: chat.overrides));
    await pumpFrames(t);
    await t.tap(find.byType(AttachButton));
    await pumpFrames(t, 8);
    await t.ensureVisible(entry);
    await t.tap(entry);
    await pumpFrames(t, 8);
    expect(chat.sessions.creates, 1);
    host.select(const HostRef.ssh('other'));
    host.select(HostRef.local);
    gate.complete();
    await pumpFrames(t, 8);
    expect(find.byType(TeamPage), findsNothing);
    expect(chat.controllers, isEmpty);
  });

  testWidgets('a new chat can set up a team before sending and keeps its draft', (t) async {
    usePhoneView(t);
    t.view.physicalSize = const Size(640, 1440);
    final chat = ChatHarness(
      extra: agentsOverrides(sampleAgentSessions(withTeam: true), team: const TeamSnapshot(enabled: false)),
    );
    await t.pumpWidget(testApp(const ChatScreen(), overrides: chat.overrides));
    await pumpFrames(t);
    await t.enterText(find.byType(TextField), 'my first task');
    await t.tap(find.byType(AttachButton));
    await pumpFrames(t, 8);
    expect(chat.sessions.creates, 0);
    expect(entry, findsOneWidget);
    await t.ensureVisible(entry);
    await t.tap(entry);
    await pumpFrames(t, 12);
    expect(chat.sessions.creates, 1);
    expect(t.widget<TeamPage>(find.byType(TeamPage)).sessionId, chat.sessions.created);
    expect(find.text('开启团队模式'), findsOneWidget);
    await t.binding.handlePopRoute();
    await pumpFrames(t, 10);
    expect(find.text('my first task'), findsOneWidget);
    expect(chat.controllers[chat.sessions.created]!.sent, isEmpty);
    expect(chat.controllers[chat.sessions.created]!.commandLines, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('a disabled 0.3 team opens its existing switch on a narrow phone, without sending or switching', (
    t,
  ) async {
    usePhoneView(t);
    t.view.physicalSize = const Size(640, 1440);
    final chat = ChatHarness(
      session: parentId,
      extra: agentsOverrides({
        parentId: SessionSummary(
          sessionId: parentId,
          updatedAt: agentsNow,
          running: false,
          blank: false,
          agentAvailable: false,
          projections: const SessionProjections(1, {
            'agentTeam': {'enabled': false},
          }),
        ),
      }, team: const TeamSnapshot(enabled: false)),
    );
    await t.pumpWidget(testApp(const ChatScreen(), overrides: chat.overrides));
    await pumpFrames(t);
    await t.tap(find.byType(AttachButton));
    await pumpFrames(t, 8);
    await t.ensureVisible(entry);
    await t.tap(entry);
    await pumpFrames(t, 12);
    expect(t.widget<TeamPage>(find.byType(TeamPage)).sessionId, parentId);
    expect(find.text('开启团队模式'), findsOneWidget);
    expect(chat.controllers[parentId]!.sent, isEmpty);
    expect(chat.controllers[parentId]!.commandLines, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('a team shortcut opened on the old host does not navigate after switching away and back', (t) async {
    usePhoneView(t);
    final host = _Host();
    final chat = ChatHarness(
      session: parentId,
      extra: [
        ...agentsOverrides(sampleAgentSessions(withTeam: true), team: sampleTeam()),
        activeHostProvider.overrideWith(() => host),
      ],
    );
    await t.pumpWidget(testApp(const ChatScreen(), overrides: chat.overrides));
    await pumpFrames(t);
    await t.tap(find.byType(AttachButton));
    await pumpFrames(t, 8);
    host.select(const HostRef.ssh('other'));
    host.select(HostRef.local);
    await t.tap(entry);
    await pumpFrames(t, 12);
    expect(find.byType(TeamPage), findsNothing);
    expect(entry, findsNothing);
    expect(chat.controllers[parentId]!.sent, isEmpty);
  });

  for (final (name, session, dsh, offered, shown) in [
    ('0.2 with a disabled bundle', parentId, true, true, true),
    ('no team support', parentId, true, false, false),
    ('new chat with the team bundle', null, true, true, true),
    ('new chat without team support', null, true, false, false),
    ('external agent', null, false, true, false),
  ]) {
    testWidgets('plus panel: $name', (t) async {
      usePhoneView(t);
      final installed = FakeInstalled([if (offered) teamBundleOff]);
      final chat = ChatHarness(
        session: session,
        extra: agentsOverrides(sampleAgentSessions(), installed: installed),
      );
      await t.pumpWidget(testApp(const Scaffold(body: Text('open')), overrides: chat.overrides));
      await pumpFrames(t);
      final result = showPlusPanel(t.element(find.text('open')), sessionId: session, dsh: dsh);
      await pumpFrames(t, 8);
      expect(entry, shown ? findsOneWidget : findsNothing);
      if (shown) {
        await t.tap(entry);
        await pumpFrames(t, 8);
        expect(await result, isA<TeamChoice>());
      } else {
        await t.binding.handlePopRoute();
        await pumpFrames(t, 8);
      }
      expect(installed.switched, isEmpty);
    });
  }
}

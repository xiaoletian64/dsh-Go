import 'dart:async';

import 'package:dsh_app/companion/companion_moves.dart';
import 'package:dsh_app/companion/companion_state.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/session_detail_state.dart';
import 'package:dsh_app/state/voice_state.dart';
import 'package:dsh_app/ui/companion/companion_composer.dart';
import 'package:dsh_app/ui/companion/companion_host_chat.dart';
import 'package:dsh_app/ui/companion/companion_log.dart';
import 'package:dsh_app/ui/companion/companion_session_bind_sheet.dart';
import 'package:dsh_app/ui/companion/companion_stage.dart';
import 'package:dsh_app/ui/theme/app_theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/companion_session_peer.dart';
import '../support/test_fonts.dart';
import 'companion_test_settle.dart';

const _host = HostRef.relay('test-host');
const _id = 'qq-session';

class _Peer extends CompanionSessionPeer {
  _Peer() : super(DshConnection(Uri.parse('http://127.0.0.1:9')));
  String preset = 'aurabot-social';

  @override
  Stream<DshEvent> watch(String sessionId, {WatchOptions options = const WatchOptions()}) =>
      super.watch(sessionId, options: options).map((event) {
        if (event is! SessionSnapshotEvent) return event;
        return SessionSnapshotEvent(
          sessionId: sessionId,
          header: event.header,
          cursor: event.cursor,
          events: event.events,
          hasMore: event.hasMore,
          assistantRevision: event.assistantRevision,
          projections: SessionProjections(event.cursor, {'agentPreset': preset}),
          isResync: event.isResync,
        );
      });
}

class _NoPanels extends SessionPanelsController {
  _NoPanels(super.sessionId);

  @override
  SessionPanels build() => SessionPanels.empty;
}

class _Host extends ActiveHostController {
  @override
  HostRef build() => _host;
  void switchHost() => state = const HostRef.relay('other');
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final retire in ['switch', 'reconnect', 'preset change']) {
    testWidgets('original Host chat keeps its preset and history, and retires on $retire', (tester) async {
      final peer = _Peer();
      await peer.completeOriginal(_id, '之前从 QQ 说的话', 'from-qq');
      const text = '  保持原样  ';
      peer.scriptedWords[text] = '[表情:开心][动作:点头]接得上。';
      final host = _Host();
      var reconnecting = false;
      final connection = FutureProvider<HostConnection?>((ref) {
        if (reconnecting) return Completer<HostConnection?>().future;
        return HostConnection(client: peer, isLocal: false, kind: HostKind.relay, hostId: _host.id);
      });
      late CompanionStageEvents stage;
      final commands = <(String, Object?)>[];
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeHostProvider.overrideWith(() => host),
            sessionPanelsProvider.overrideWith2(_NoPanels.new),
            activeConnectionProvider.overrideWith((ref) => ref.watch(connection)),
            voiceEntriesProvider.overrideWithValue((input: false, call: true)),
          ],
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            theme: withTestFonts(buildLightTheme()),
            home: CompanionHostChat(
              candidate: CompanionBindCandidate(
                summary: SessionSummary.fromJson({
                  'sessionId': _id,
                  'projections': {
                    'values': {'agentPreset': 'aurabot-social'},
                  },
                }),
                title: '原会话',
                archived: false,
                current: false,
                hostPreset: true,
              ),
              owner: (host: _host, sshTarget: null),
              client: peer,
              onOpenChat: () => fail('must stay in the room'),
              isCurrent: () => true,
              moves: const CompanionMoves(),
              stageController: CompanionStageController(sink: (kind, args) => commands.add((kind, args['name']))),
              stageBuilder: (_, events) {
                stage = events;
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      );
      try {
        await tester.pump();
        stage.onReady();
        stage.onTouch('head', 'pat');
        final log = find.byType(CompanionLog);
        final composer = find.byType(CompanionComposer);
        final container = ProviderScope.containerOf(tester.element(composer));
        expect(tester.widget<CompanionLog>(log).entries.map((e) => e.text), ['之前从 QQ 说的话', '会话回复']);
        expect(tester.widget<CompanionComposer>(composer).onCall, isNotNull);
        expect(commands, [('place', null)]);
        expect(peer.prompts, isEmpty);

        final input = tester.widget<CompanionComposer>(composer).input;
        input.text = text;
        tester.widget<CompanionComposer>(composer).onSend();
        await tester.pump();
        // ChatController coalesces streamed journal frames for 32 ms.
        await tester.pump(const Duration(milliseconds: 40));
        expect(peer.prompts.single.session, _id);
        expect(peer.prompts.single.text, text);
        expect(peer.promptImages.single, isEmpty);
        expect(peer.cancelledSessions, isEmpty);
        expect(input.text, isEmpty);
        expect(commands, containsAll([('emotion', 'happy'), ('action', 'nod')]));
        expect(tester.widget<CompanionLog>(log).entries.last.text, '接得上。');
        expect(container.read(companionSessionsProvider), isEmpty);
        expect(container.read(companionSessionFilterProvider)(_host, _id), isFalse);

        input.text = '不能送到同名会话';
        final send = tester.widget<CompanionComposer>(composer).onSend;
        if (retire == 'preset change') {
          peer.preset = companionPresetId;
          peer.resumeFollow(_id);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 40));
          send();
        } else {
          // The send starts on the old route, but delivery is still deferred.
          send();
          if (retire == 'switch') {
            host.switchHost();
          } else {
            reconnecting = true;
            final pending = container.refresh(connection);
            expect(pending.isLoading, isTrue);
            expect(pending.value?.client, same(peer));
          }
        }
        await tester.pump();
        await tester.pump();
        expect(peer.prompts, hasLength(1));
        expect(composer, findsNothing);
        expect(log, findsNothing);
        expect(find.textContaining('主机连接或会话预设已变化'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 20));
        await settleMixed(tester, peer.closeAll());
      }
    });
  }
}

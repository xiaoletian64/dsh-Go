// The old and the new computer have the same rows. A dialog for the first
// must never authorize a destructive action on the second.
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_channel_switch.dart';
import 'package:dsh_app/state/agent_host_state.dart';
import 'package:dsh_app/state/agent_live_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/draft_store.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/model_channels_state.dart';
import 'package:dsh_app/ui/common/confirm_dialog.dart';
import 'package:dsh_app/ui/remote/agent_host_card.dart';
import 'package:dsh_app/ui/remote/agent_live_card.dart';
import 'package:dsh_app/ui/remote/channels/channel_switch_flow.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Host extends ActiveHostController {
  @override
  HostRef build() => const HostRef.ssh('a');

  @override
  void select(HostRef host) => state = host;
}

class _AgentHost extends AgentHostController {
  _AgentHost(super.host, this.actions);
  final List<String> actions;

  @override
  AgentHostView build() => const AgentHostView(
    supported: true,
    on: true,
    installed: AgentHostInstalled(id: '2.0.0', hash: 'sample'),
  );
  @override
  Future<void> setOn(bool on) async => actions.add('${host.id}:set-$on');
  @override
  Future<void> remove() async => actions.add('${host.id}:remove');
}

class _Switch extends ModelChannelActions {
  _Switch(super.ref, this.instance);
  final String? instance;

  @override
  Future<ModelChannelUseResult> switchChannel({required String backend, String? channelId, String? current}) async =>
      ModelChannelUseResult(
        state: const ModelChannels(),
        restartRequired: true,
        restartInstances: instance == null ? null : {'codex/one': instance!},
      );
}

class _Chat extends AgentChatController {
  _Chat([this.session]);
  final AgentLiveSession? session;
  int wakes = 0;

  @override
  AgentChatView build() => AgentChatView(backendId: 'codex', session: session);

  void asleep() => state = AgentChatView(
    backendId: 'codex',
    saved: (sessionId: session!.sessionId, cwd: session!.cwd, title: 'Current'),
  );

  @override
  Future<void> wake() async => wakes++;
}

class _Carrier extends DshCarrier {
  _Carrier(this.id, this.actions);
  final String id;
  final List<String> actions;

  @override
  String get kind => 'fake';
  @override
  DshTracer? get tracer => null;
  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    final request = args['request'] as Map? ?? args;
    final instance = request['instanceId'];
    actions.add(instance == null ? '$id:${request['op']}' : '$id:${request['op']}:${request['key']}:$instance');
    return const RpcOk({'ok': true, 'result': {}});
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => throw UnimplementedError();
  @override
  Future<void> close() async {}
}

void main() {
  const sessions = [
    AgentLiveSession(key: 'codex/one', backendId: 'codex', sessionId: 'one', cwd: '/work', status: 'running'),
    AgentLiveSession(key: 'codex/two', backendId: 'codex', sessionId: 'two', cwd: '/work', status: 'requires-action'),
    AgentLiveSession(key: 'codex/three', backendId: 'codex', sessionId: 'three', cwd: '/work', status: 'idle'),
  ];

  for (final change in ['none', 'older host', 'same instance', 'new instance', 'edited endpoint', 'waiting']) {
    testWidgets('#3864 channel restart confirmation keeps its host and process ($change)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final actions = <String>[];
      final first = DshClient.withCarrier(_Carrier('a', actions));
      final next = DshClient.withCarrier(_Carrier('b', actions));
      addTearDown(first.close);
      addTearDown(next.close);
      var client = first;
      var target = 'original';
      final instance = change.contains('instance') || change == 'edited endpoint' ? 'original-one' : null;
      var current = instance;
      late WidgetRef ref;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeHostProvider.overrideWith(_Host.new),
            chatDraftOwnerProvider.overrideWith((ref) => (host: ref.watch(activeHostProvider), sshTarget: target)),
            agentBackendsConnectionProvider.overrideWith(
              (_) => HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'a'),
            ),
            modelChannelActionsProvider.overrideWith((ref) => _Switch(ref, instance)),
            agentChatProvider.overrideWith(_Chat.new),
            agentLiveProvider.overrideWith(
              (ref) async => [
                AgentLiveSession(
                  key: 'codex/one',
                  instanceId: current,
                  backendId: 'codex',
                  sessionId: 'one',
                  cwd: '/work',
                  status: change == 'waiting' ? 'requires-action' : 'running',
                ),
              ],
            ),
          ],
          child: MaterialApp(
            theme: buildLightTheme(),
            locale: AppLocale.zhCN,
            supportedLocales: AppLocale.supported,
            localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
            home: Scaffold(
              body: Consumer(
                builder: (context, value, _) {
                  ref = value;
                  return const SizedBox();
                },
              ),
            ),
          ),
        ),
      );
      final context = ref.context;
      final texts = context.l10n;
      final switching = switchChannelWithNotice(context, ref, backend: 'codex', agentLabel: 'Codex');
      await tester.pumpAndSettle();
      await tester.tap(find.text(texts.channelRestartNow));
      await tester.pumpAndSettle();
      expect(actions, isEmpty);
      expect(find.text(texts.agentLiveEnd), findsOneWidget);
      if (change == 'edited endpoint') {
        target = 'replacement';
        ref.invalidate(chatDraftOwnerProvider);
      } else if (change != 'none' && change != 'waiting') {
        client = next;
        if (change == 'new instance') current = 'replacement-one';
        ref.invalidate(agentBackendsConnectionProvider);
      }
      await tester.tap(find.text(texts.agentLiveEnd));
      await tester.pumpAndSettle();
      await switching;
      expect(actions, switch (change) {
        'none' || 'waiting' => ['a:close'],
        'same instance' => ['b:close:codex/one:original-one'],
        _ => isEmpty,
      });
    });
  }

  for (final replace in [false, true]) {
    testWidgets('#3864 deferred wake belongs to the session that was closed (replace: $replace)', (tester) async {
      final actions = <String>[];
      final first = DshClient.withCarrier(_Carrier('a', actions));
      final next = DshClient.withCarrier(_Carrier('b', actions));
      addTearDown(first.close);
      addTearDown(next.close);
      var client = first;
      final chat = _Chat(sessions.first);
      late WidgetRef ref;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeHostProvider.overrideWith(_Host.new),
            chatDraftOwnerProvider.overrideWithValue((host: const HostRef.ssh('a'), sshTarget: 'original')),
            agentBackendsConnectionProvider.overrideWith(
              (_) => HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'a'),
            ),
            agentChatProvider.overrideWith(() => chat),
          ],
          child: Consumer(
            builder: (_, value, _) {
              ref = value;
              return const SizedBox();
            },
          ),
        ),
      );
      final closing = restartAgentSessions(ref, [sessions.first]);
      await tester.pump();
      expect(actions, ['a:close']);
      if (replace) {
        client = next;
        ref.invalidate(agentBackendsConnectionProvider);
      }
      chat.asleep();
      await tester.pump();
      expect(await closing, isNull);
      expect(chat.wakes, replace ? 0 : 1);
    });
  }

  for (final action in ['close', 'close-waiting', 'close-all', 'close-live', 'close-live-all', 'set-false', 'remove']) {
    testWidgets('confirmation for $action belongs to the original computer', (tester) async {
      final actions = <String>[];
      var liveRows = sessions;
      List<AgentLiveSession> instances(String generation) => [
        for (final session in sessions)
          AgentLiveSession(
            key: session.key,
            instanceId: '$generation-${session.sessionId}',
            backendId: session.backendId,
            sessionId: session.sessionId,
            cwd: session.cwd,
            status: session.status,
          ),
      ];
      if (action.startsWith('close-live')) liveRows = instances('original');
      final clients = {
        for (final id in ['a', 'b']) id: DshClient.withCarrier(_Carrier(id, actions)),
      };
      for (final client in clients.values) {
        addTearDown(client.close);
      }
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeHostProvider.overrideWith(_Host.new),
            agentBackendsConnectionProvider.overrideWith((ref) {
              final host = ref.watch(activeHostProvider);
              return HostConnection(client: clients[host.id]!, isLocal: false, kind: host.kind, hostId: host.id);
            }),
            agentHostProvider.overrideWith2((host) => _AgentHost(host, actions)),
            agentLiveProvider.overrideWith((ref) async => liveRows),
          ],
          child: MaterialApp(
            theme: buildLightTheme(),
            locale: AppLocale.zhCN,
            supportedLocales: AppLocale.supported,
            localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) {
                  final host = ref.watch(activeHostProvider);
                  final live = ref.watch(agentLiveProvider).value ?? const [];
                  return action.startsWith('close')
                      ? AgentLiveCard(live: live, labelOf: (id) => id)
                      : AgentHostCard(host: host);
                },
              ),
            ),
          ),
        ),
      );
      Future<void> frames() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
      }

      await frames();
      final container = ProviderScope.containerOf(tester.element(find.byType(Scaffold)), listen: false);
      final texts = tester.element(find.byType(Scaffold)).l10n;
      final entry = switch (action) {
        'close' || 'close-live' => find.text(texts.agentLiveEnd).first,
        'close-waiting' => find.text(texts.agentLiveEnd).at(1),
        'close-all' || 'close-live-all' => find.text(texts.agentLiveEndAll),
        'set-false' => find.byType(Switch),
        _ => find.text(texts.agentHostRemove),
      };

      for (final changeHost in [true, false]) {
        await tester.tap(entry);
        await frames();
        expect(find.byType(ConfirmDialog), findsOneWidget);
        if (changeHost) {
          container.read(activeHostProvider.notifier).select(const HostRef.ssh('b'));
          await frames();
        } else if (action.startsWith('close-live')) {
          liveRows = instances('replacement');
          container.invalidate(agentLiveProvider);
          await frames();
        }
        await tester.tap(find.descendant(of: find.byType(ConfirmDialog), matching: find.byType(FilledButton)).last);
        await frames();
        final expected = switch (action) {
          'close-waiting' => ['b:close'],
          'close-live' => ['b:close:codex/one:original-one'],
          'close-live-all' => [for (final s in sessions) 'b:close:${s.key}:original-${s.sessionId}'],
          _ => ['b:$action'],
        };
        expect(actions, changeHost ? isEmpty : expected);
      }
      if (action == 'close') {
        await tester.tap(find.text(texts.agentLiveEnd).last);
        await frames();
        expect(find.byType(ConfirmDialog), findsNothing);
        expect(actions, ['b:close', 'b:close']);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}

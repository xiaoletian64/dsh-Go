import 'dart:async';

import 'package:dsh_app/state/agent_channel_switch.dart';
import 'package:dsh_app/state/agent_settings_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/model_channels_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Switch extends ModelChannelActions {
  _Switch(super.ref, this.pending);
  final Completer<ModelChannelUseResult> pending;

  @override
  Future<ModelChannelUseResult> switchChannel({required String backend, String? channelId, String? current}) =>
      pending.future;
}

void main() {
  const a = HostRef.ssh('a');
  const b = HostRef.ssh('b');
  const channel = ModelChannel(id: 'one', name: 'One', models: ['flash', 'pro'], modelSlots: {'default': 'pro'});

  for (final route in ['a-b', 'a-b-a', 'failure']) {
    testWidgets('a delayed Codex channel switch belongs only to its initiating host ($route)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final pending = Completer<ModelChannelUseResult>();
      final container = ProviderContainer(
        overrides: [modelChannelActionsProvider.overrideWith((ref) => _Switch(ref, pending))],
      );
      addTearDown(container.dispose);
      final hosts = container.read(activeHostProvider.notifier);
      hosts.select(a);
      for (final host in [a, b]) {
        final defaults = container.read(agentHostDefaultsProvider((host: host, backend: 'codex')).notifier);
        await defaults.learn(
          const AgentSessionCapabilities(
            models: [AgentOption(id: 'old', label: 'Old')],
            efforts: [AgentOption(id: 'high', label: 'High')],
          ),
        );
        await defaults.pick(model: 'old', mode: 'read-only', effort: 'high');
      }
      late WidgetRef ref;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: Consumer(
            builder: (_, value, _) {
              ref = value;
              return const SizedBox();
            },
          ),
        ),
      );
      final switched = switchAgentChannel(ref, backend: 'codex', channel: channel);
      hosts.select(b);
      if (route == 'a-b-a') hosts.select(a);
      if (route == 'failure') {
        pending.completeError(const DshTransportException('offline'));
        await expectLater(switched, throwsA(isA<DshTransportException>()));
      } else {
        pending.complete(const ModelChannelUseResult(state: ModelChannels()));
        await switched;
      }
      final other = await readAgentChatDefaults(b, 'codex');
      expect((other.model, other.effort), ('old', 'high'));
      final first = await readAgentChatDefaults(a, 'codex');
      expect(first.mode, 'read-only');
      if (route == 'failure') {
        expect((first.model, first.effort), ('old', 'high'));
      } else {
        expect((first.model, first.effort), (null, null));
        expect(first.models.map((model) => model.id), ['pro', 'flash']);
        expect(first.efforts, isEmpty);
      }
    });
  }
}

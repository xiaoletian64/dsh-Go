import 'dart:async';

import 'package:dsh_app/state/agent_backend_state.dart' show agentBackendsConnectionProvider;
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/model_channels_state.dart';
import 'package:dsh_app/state/providers_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/composer_fakes.dart';
import 'support.dart';

const _channel = ModelChannel(
  id: 'shared',
  name: 'Shared',
  endpoints: {'responses': 'https://gateway.example/v1'},
  models: ['qwen3-coder[1m]', 'qwen3-coder', 'new-model'],
  dsh: 'custom-mygw',
);

class _Backend extends FakeProviderBackend {
  _Backend() : super(isLocal: false, profiles: const [gateway]);

  Completer<void>? pending;

  @override
  Future<ProviderSettings?> read() async {
    await pending?.future;
    return super.read();
  }
}

void main() {
  late _Backend backend;
  late ProviderContainer app;
  late ModelChannelActions actions;
  late List<String?> links;
  late void Function(_Backend) switchEngine;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    links = [];
    backend = _Backend();
    final carrier = FakeRpcCarrier({
      agentBackendsCallEndpoint: (args) {
        final request = args['request'] as Map? ?? args;
        expect(request['op'], 'channel-dsh');
        links.add(request['route'] as String?);
        return {
          'ok': true,
          'result': {
            'channel': {'id': 'shared', 'name': 'Shared'},
          },
        };
      },
    });
    final client = DshClient.withCarrier(carrier);
    addTearDown(client.close);
    final overrides = [
      ...providerOverrides(backend),
      agentBackendsConnectionProvider.overrideWithValue(HostConnection(client: client, label: 'A', isLocal: false)),
    ];
    app = ProviderContainer.test(overrides: overrides);
    switchEngine = (other) =>
        app.updateOverrides([providerBackendProvider.overrideWithValue(other), ...overrides.skip(1)]);
    actions = app.read(modelChannelActionsProvider);
  });

  test('a linked channel updates its original route even before settings are opened', () async {
    final pending = backend.pending = Completer<void>();
    final originalRevision = backend.revision;
    final saving = actions.giveToDsh(_channel, 'fixture-key');
    await app.pump();
    pending.complete();
    await saving;
    expect(backend.calls.firstWhere((c) => c.$1 == 'update').$2['expectedRevision'], originalRevision);
    expect(links, ['custom-mygw']);
    expect(backend.profiles.single.route, 'custom-mygw');
    expect(backend.callNames, isNot(contains('create')));
  });

  test('a channel resync retains model settings and merges Claude context variants', () async {
    await app.read(customProvidersProvider.future);
    await actions.giveToDsh(_channel, 'fixture-key');
    final models = backend.profiles.single.models;
    expect(models.map((model) => model.id), ['qwen3-coder', 'new-model']);
    expect(models.first.toJson(), gateway.models.first.toJson());
  });

  test('a pending route lookup cannot write into a different engine', () async {
    final other = _Backend();
    final pending = backend.pending = Completer<void>();
    final saving = actions.giveToDsh(_channel, 'fixture-key');
    await app.pump();
    switchEngine(other);
    pending.complete();
    await expectLater(saving, throwsA(isA<DshTransportException>()));
    expect(links, isEmpty);
    expect(other.callNames, isNot(contains('update')));
    expect(other.stored, isEmpty);
  });

  test('unlinking after a delayed read keeps credentials shared with a second route', () async {
    backend.profiles.add(
      const ProviderProfile(
        route: 'custom-other',
        api: 'openai-completions',
        baseUrl: 'https://gateway.example/v1',
        apiKeyEnv: 'CUSTOM_MYGW_API_KEY',
      ),
    );
    backend.stored['CUSTOM_MYGW_API_KEY'] = 'fixture-key';
    final pending = backend.pending = Completer<void>();
    final unlinking = actions.takeFromDsh(_channel);
    await app.pump();
    pending.complete();
    await unlinking;
    expect(backend.profiles.single.route, 'custom-other');
    expect(backend.stored['CUSTOM_MYGW_API_KEY'], 'fixture-key');
  });

  test('unlinking before opening settings also removes the linked route', () async {
    await actions.takeFromDsh(_channel);
    expect(backend.profiles, isEmpty);
    expect(links, [null]);
  });
}

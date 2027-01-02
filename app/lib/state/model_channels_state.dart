// Model channels: an API key entered once on the Host and handed to whichever
// agents can use it. The Host keeps them and writes each agent's own store;
// the DSH engine's routes are the App's to write, so giving a channel to DSH
// happens here, while the key is still in hand.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_backend_state.dart' show agentBackendsConnectionProvider;
import 'model_channel_presets.dart';
import 'providers_state.dart';

export 'model_channel_presets.dart';

/// The active Host's channels, the agents they can go to and its gateway;
/// null without a connection that reaches agents, or from a Host that
/// predates channels.
final modelChannelsProvider = FutureProvider.autoDispose<ModelChannels?>((ref) async {
  final connection = ref.watch(agentBackendsConnectionProvider);
  if (connection == null || !connection.client.canReachAgentBackends) return null;
  final channel = connection.client.openAgentChannel();
  try {
    return await channel.modelChannels();
  } on DshRemoteException catch (error) {
    if (error.code == 'agent-backends/unknown-op') return null;
    rethrow;
  } finally {
    unawaited(channel.dispose());
  }
}, retry: (_, _) => null);

/// The first endpoint that the Host and a shared agent channel both speak.
({ProviderApi api, String url})? _dshEndpoint(Map<String, String> endpoints) => switch (endpoints) {
  {'openai': final url} when url.isNotEmpty => (api: ProviderApi.openaiCompletions, url: url),
  {'anthropic': final url} when url.isNotEmpty => (api: ProviderApi.anthropicMessages, url: url),
  {'responses': final url} when url.isNotEmpty => (api: ProviderApi.openaiResponses, url: url),
  _ => null,
};

ProviderApi? dshApiOf(Map<String, String> endpoints) => _dshEndpoint(endpoints)?.api;

/// Whether DSH can be given the channel as a route of its own: an address of
/// the person's own, whose models they named. A known service goes into DSH
/// on its own channels page, which asks the service for its models.
bool channelFitsDsh(Map<String, String> endpoints, List<String> models) =>
    presetOfEndpoints(endpoints) == null && dshApiOf(endpoints) != null && models.isNotEmpty;

/// What the App does to channels on the active Host. Each call opens its own
/// agent channel; the listing is read again after anything that changes it.
class ModelChannelActions {
  ModelChannelActions(this._ref);

  final Ref _ref;

  Future<T> _ask<T>(Future<T> Function(AgentChannel channel) run, {bool changes = true}) async {
    final connection = _ref.read(agentBackendsConnectionProvider);
    if (connection == null) throw const DshTransportException('not connected');
    final channel = connection.client.openAgentChannel();
    try {
      return await run(channel);
    } finally {
      unawaited(channel.dispose());
      if (changes) _ref.invalidate(modelChannelsProvider);
    }
  }

  /// Creates a channel (no [id]) or replaces one whole; a null [key] keeps the stored one.
  Future<ModelChannel> save({
    String? id,
    required String name,
    required Map<String, String> endpoints,
    required List<String> models,
    Map<String, DiscoveredModel>? modelDetails,
    String? key,
    String? piProvider,
    String note = '',
    Map<String, String> modelSlots = const {},
    String authHeader = 'auto',
    Map<String, String> headers = const {},
    Map<String, String> extraEnv = const {},
    String transport = 'gateway',
    List<String> fallbackIds = const [],
  }) => _ask(
    (channel) => channel.saveModelChannel(
      id: id,
      name: name,
      endpoints: endpoints,
      models: models,
      modelDetails: modelDetails,
      key: key,
      piProvider: piProvider,
      note: note,
      modelSlots: modelSlots,
      authHeader: authHeader,
      headers: headers,
      extraEnv: extraEnv,
      transport: transport,
      fallbackIds: fallbackIds,
    ),
  );

  /// The models the service lists; the Host asks with [key], or with the saved [channelId]'s.
  Future<ChannelModelCatalog> models(
    Map<String, String> endpoints, {
    String? key,
    String? channelId,
    String? authHeader,
    Map<String, String>? headers,
  }) => _ask(
    (channel) => channel.channelModelCatalog(
      endpoints,
      key: key,
      channelId: channelId,
      authHeader: authHeader,
      headers: headers,
    ),
    changes: false,
  );

  /// Asks the service whether it answers, and how fast: a saved [channelId],
  /// or the draft's address and key.
  Future<ModelChannelTestResult> test({
    String? channelId,
    String? protocol,
    String? baseUrl,
    String? key,
    String? model,
    String? authHeader,
    Map<String, String>? headers,
  }) => _ask(
    (channel) => channel.testModelChannel(
      channelId: channelId,
      protocol: protocol,
      baseUrl: baseUrl,
      key: key,
      model: model,
      authHeader: authHeader,
      headers: headers,
    ),
    changes: false,
  );

  /// Hands [channelId] to [backend] or takes it back; for an agent that holds
  /// several at once (pi).
  Future<ModelChannel> use(String channelId, String backend, {required bool on}) =>
      _ask((channel) => channel.useModelChannel(channelId, backend, on: on));

  /// Switches [backend] to [channelId], or back to its official sign-in when
  /// null. A Host from before the switch takes the current channel back instead.
  Future<ModelChannelUseResult> switchChannel({required String backend, String? channelId, String? current}) =>
      _ask((channel) async {
        try {
          return await channel.switchModelChannel(channelId: channelId, backend: backend);
        } on DshRemoteException catch (error) {
          if (channelId != null || current == null || error.code != 'agent-backends/bad-request') rethrow;
          await channel.useModelChannel(current, backend, on: false);
          return ModelChannelUseResult(state: await channel.modelChannels());
        }
      });

  Future<AgentGatewayStatus> gatewayStatus() => _ask((channel) => channel.gatewayStatus(), changes: false);

  Future<void> remove(ModelChannel channel) => _withDshRoute(channel, (host, existing) async {
    if (existing != null) await _ref.read(providerActionsProvider).delete(existing);
    await host.removeModelChannel(channel.id);
  });

  /// Renewing a linked route keeps per-model edits while following the
  /// channel's current model list. Claude's context variants share one id.
  Future<ModelChannel> giveToDsh(ModelChannel channel, String key) => _withDshRoute(channel, (host, existing) async {
    final (:api, :url) = _dshEndpoint(channel.endpoints)!;
    final previous = {for (final model in existing?.models ?? const <ProviderModelSpec>[]) model.id: model};
    final ids = {for (final model in channel.models) model.replaceFirst(RegExp(r'\[[^\]]*\]$'), '')};
    final route = await _ref
        .read(providerActionsProvider)
        .save(
          ProviderDraft(
            name: channel.name,
            api: api,
            baseUrl: normalizeBaseUrl(url, api),
            apiKey: key,
            models: [for (final id in ids) previous[id] ?? ProviderModelSpec(id: id)],
          ),
          existing: existing,
        );
    return host.noteModelChannelDsh(channel.id, route);
  });

  Future<ModelChannel> takeFromDsh(ModelChannel channel) => _withDshRoute(channel, (host, existing) async {
    if (existing != null) await _ref.read(providerActionsProvider).delete(existing);
    return host.noteModelChannelDsh(channel.id, null);
  });

  /// The provider page may never have opened. A loading snapshot is not
  /// evidence that a linked route has disappeared. Keep the host that began
  /// the operation for its final acknowledgement as well.
  Future<T> _withDshRoute<T>(
    ModelChannel channel,
    Future<T> Function(AgentChannel host, CustomProvider? existing) run,
  ) => _ask((host) async {
    final id = channel.dsh;
    if (id == null) return run(host, null);
    final backend = _ref.read(providerBackendProvider);
    // Hold the auto-disposed snapshot until save/delete reads its revision
    // and checks whether other routes share the credential.
    final routes = _ref.listen(customProvidersProvider.future, (_, _) {});
    final Future<T> write;
    try {
      final snapshot = await routes.read();
      if (snapshot == null || backend != _ref.read(providerBackendProvider)) {
        throw const DshTransportException('not connected');
      }
      write = run(host, snapshot.providers.where((p) => p.id == id).firstOrNull);
    } finally {
      routes.close();
    }
    return write;
  });
}

final modelChannelActionsProvider = Provider<ModelChannelActions>(ModelChannelActions.new);

import 'dart:io';

import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_settings_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/agent_transcript_cache.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const base = 'ccs-claude-demo--flash';
  const extended = AgentOption(id: '$base[1m]', label: 'Flash');
  const exact = AgentOption(id: base, label: 'Flash');
  const other = AgentOption(id: 'ccs-claude-other--flash[1m]', label: 'Flash');
  final transcript = AgentTranscript()
    ..reset([
      {'type': 'model.changed', 'model': base},
    ]);

  AgentChatView view(List<AgentOption> models, {String backend = 'claude', String current = '$base[1m]'}) =>
      AgentChatView(
        backendId: backend,
        transcript: transcript,
        capabilities: AgentSessionCapabilities(model: current, models: models),
      );

  test('a cached Claude reply keeps the host-selected CC Switch menu id without rewriting the route', () {
    expect(view([other, extended]).model, extended.id);
    expect(transcript.model, base);
  });

  test('never conflate exact, ambiguous, other-channel or non-Claude options', () {
    expect(view([extended, exact]).model, base);
    expect(view([extended, extended]).model, base);
    expect(view([other, extended], current: other.id).model, base);
    expect(view([other]).model, base);
    expect(view([extended], backend: 'codex').model, base);
  });

  test('a model pick, reasoning pick and late command list preserve each other', () async {
    SharedPreferences.setMockInitialValues({});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    const host = HostRef.ssh('pc-picks');
    final provider = agentHostDefaultsProvider((host: host, backend: 'claude'));
    final defaults = container.read(provider.notifier);
    await defaults.learn(const AgentSessionCapabilities(models: [extended]));
    final writing = Future.wait([
      defaults.pick(model: extended.id),
      defaults.pick(effort: 'high'),
      defaults.learnCommands(const [AgentCommand(name: 'review')]),
    ]);
    final firstMessage = await defaults.forNewChat();
    await writing;
    for (final saved in [firstMessage, container.read(provider), await readAgentChatDefaults(host, 'claude')]) {
      expect((saved.model, saved.effort, saved.commands.single.name), (extended.id, 'high', 'review'));
    }
  });

  test('a trimmed cache keeps the parent model and effort across local commands and subagent updates', () async {
    final root = await Directory.systemTemp.createTemp('agent-model-');
    addTearDown(() => root.delete(recursive: true));
    AgentTranscriptCache cache() => AgentTranscriptCache(root: () async => root);
    final writer = cache();
    writer.write('host', 'claude/session', [
      {'type': 'session.ready', 'model': 'initial'},
      {'type': 'model.changed', 'model': extended.id},
      {'type': 'effort.changed', 'effort': 'max'},
      {'type': 'model.changed', 'model': '<synthetic>'},
      {'type': 'effort.changed', 'effort': 'low', 'parentCallId': 'sub'},
      {'type': 'user.message', 'id': 'parent', 'text': 'keep this'},
      {'type': 'turn.start', 'turn': 1, 'parentCallId': 'sub'},
      for (var i = 0; i < AgentTranscriptCache.fileEvents - 2; i++) {'type': 'session.status', 'status': 'idle'},
    ]);
    await writer.flush();
    final events = await cache().read('host', 'claude/session');
    final replay = AgentTranscript()..reset(events!);
    expect((replay.model, replay.effort), (extended.id, 'max'));
    expect(events.where((e) => e['id'] == 'parent'), hasLength(1));
  });
}

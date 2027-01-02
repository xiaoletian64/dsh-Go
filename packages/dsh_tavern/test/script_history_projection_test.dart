import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:test/test.dart';

import 'p2_script_generation_test_support.dart';
import 'p2_slash_test_support.dart' show slashRun;

Future<({ScriptFixture fixture, String context})> _history() async {
  final h = await generationFixture();
  final character = await h.card('Archive');
  final chat = await h.emptyChat(character);
  final context = await h.context(chat, characterId: character);
  await h.bridge.createChatMessages(context.id, [
    TavernScriptMessageDraft(role: TavernScriptRole.assistant, message: 'earlier answer'),
    TavernScriptMessageDraft(role: TavernScriptRole.user, message: 'latest question'),
  ]);
  final older = (await h.bridge.snapshot(context.id)).messages.first.ref.nodeId;
  // This counter is intentionally unreadable. None of these operations consumes it.
  h.inspect((db) => db.execute("UPDATE nodes SET usage = '{' WHERE id = ?", [older]), writable: true);
  return (fixture: h, context: context.id);
}

void main() {
  test('#4092 regexp macros see the current messages independently of old usage', () async {
    final (:fixture, :context) = await _history();
    await fixture.engine.setSettings({
      'globalRegexScripts': [
        {
          'id': 'history',
          'scriptName': 'history',
          'findRegex': '/previous/g',
          'replaceString': '{{lastCharMessage}}/{{lastUserMessage}}',
          'placement': [RegexPlacement.aiOutput],
          'markdownOnly': true,
          'promptOnly': true,
        },
      ],
    });
    final formatted = await fixture.bridge.formatAsTavernRegexedString(
      context,
      'previous',
      source: RegexPlacement.aiOutput,
      destination: RegexPhase.display,
    );
    expect(formatted.text, 'earlier answer/latest question');
  });

  test('#4092 slash macros preserve the position and text of the selected path', () async {
    final (:fixture, :context) = await _history();
    final result = await slashRun(fixture, context, '/pass {{lastMessageId}}/{{lastMessage}}');
    expect(result.pipe, '1/latest question');
  });

  test('#1786 script generation preserves visible history while ignoring old counters', () async {
    final (:fixture, :context) = await _history();
    final response = fixture.reply('reply');
    final generation = await fixture.bridge.generate(context, TavernScriptGenerateRequest(userInput: 'continue'));
    final wire = await generationRequest(generation, response);
    expect((await generation.result).text, 'reply');
    final contents = generationMessages(wire).map((message) => message['content']).join('\n');
    expect(contents, contains('earlier answer'));
    expect(contents, contains('latest question'));
  });
}

import 'package:dsh_app/state/phone_thought.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

UserChatItem _user(String text, int seq) =>
    UserChatItem(seq: seq, time: DateTime(2026), text: text, images: const [], files: const []);

AssistantChatItem _say(String text, {String reasoning = '', String id = 'a1'}) =>
    AssistantChatItem(id: id, text: text, reasoning: reasoning);

ToolChatItem _tool(String name) =>
    ToolChatItem(callId: name, name: name, arguments: '{}', status: ToolStatus.succeeded);

void main() {
  group('phoneThoughtOf — what the island card says DSH thinks', () {
    test('#4056 the latest two steps show their last paragraph in order', () {
      final items = [
        _user('给张三发明天见', 1),
        _say('好的，我来操作微信。', id: 'a1'),
        _tool('phone_open'),
        _say('找到了和张三的对话。\n\n现在输入**明天见**，\n然后点发送。', id: 'a2'),
        _tool('phone_tap'),
      ];
      expect(phoneThoughtOf(items), '好的，我来操作微信。\n现在输入明天见， 然后点发送。');
    });

    test('a thinking-only update keeps the last spoken step but never an older turn', () {
      final items = [
        _user('first task', 1),
        _say('Earlier conversation'),
        _user('open settings', 2),
        _say('Looking up the device name'),
        _tool('phone_screen'),
        _say('', reasoning: 'Find the menu', id: 'a2'),
      ];
      expect(phoneThoughtOf(items), 'Looking up the device name\nFind the menu');
      expect(phoneThoughtOf([...items, _user('new task', 3)]), isNull);
    });

    test('only two distinct reply excerpts, within the existing native budget', () {
      final text = phoneThoughtOf([
        _user('test', 1),
        _say('first'),
        _say('old' * 250, id: 'second'),
        _say('last' * 133, id: 'third'),
      ])!;
      expect(text, isNot(contains('first')));
      expect(text, contains('old\nlast'));
      expect(text.length, lessThanOrEqualTo(maxPhoneThought));
      expect(phoneThoughtOf([_say('same'), _say('same', id: 'other')]), 'same');
    });

    test("an older turn's words don't count once the person spoke again", () {
      final items = [_user('第一件', 1), _say('做完了'), _user('再看一下设置', 2), _tool('phone_screen')];
      expect(phoneThoughtOf(items), isNull);
    });

    test('reasoning stands in while the reply is still empty', () {
      final items = [
        _user('打开设置', 1),
        _say('', reasoning: 'The user wants Settings.\n\nI should open the Settings app first.'),
      ];
      expect(phoneThoughtOf(items), 'I should open the Settings app first.');
    });

    test('Markdown marks, list markers and links go; code blocks say nothing', () {
      expect(phoneThoughtOf([_user('x', 1), _say('- 点 [发送](https://x) 按钮 `ok`')]), '点 发送 按钮 ok');
      expect(phoneThoughtOf([_user('x', 1), _say('先看一下\n\n```\nadb shell\n```')]), isNull);
    });

    test('a long paragraph keeps its end, where the newest words are', () {
      final long = '甲' * 700 + '乙';
      final thought = phoneThoughtOf([_user('x', 1), _say(long)])!;
      expect(thought.length, maxPhoneThought);
      expect(thought.endsWith('乙'), isTrue);
    });

    test('clipped thoughts start on a whole character, including when split over two lines', () {
      final suffix = 'X' * (maxPhoneThought - 1);
      expect(phoneThoughtOf([_say('e\u0301$suffix')]), suffix);
      final older = 'Y' * 297;
      final newer = 'Z' * 298;
      expect(phoneThoughtOf([_say('👩‍💻$older'), _say('🇯🇵$newer', id: 'new')]), '$older\n$newer');
      expect(phoneThoughtOf([_say('abc👩‍💻${'Z' * (maxPhoneThought - 5)}')]), startsWith('👩‍💻'));
    });

    test('neither the single nor the two-line tail splits an emoji', () {
      final single = phoneThoughtOf([_say('🐳${'X' * (maxPhoneThought - 1)}')])!;
      expect(single, 'X' * (maxPhoneThought - 1));
      final pair = phoneThoughtOf([_say('🐳${'Z' * 298}'), _say('🐳${'Y' * 299}', id: 'new')])!;
      expect(pair, '${'Z' * 298}\n${'Y' * 299}');
    });
  });
}

import 'dart:io';

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:test/test.dart';

import 'support/t24_engine_harness.dart';

void main() {
  test('storage can remove a broken card without reading its body, leaving other chats alone', () async {
    final h = await T24Harness.open();
    addTearDown(h.dispose);
    final broken = await h.engine.importCard(t24Card(), fileName: '坏卡.json');
    final dir = Directory('${h.root.path}/characters/${broken.id}');
    final index = File('${h.root.path}/character-index/${broken.id}.json');
    await h.engine.close();
    await index.delete();
    await File('${dir.path}/card.json').writeAsString('{invalid');
    await File('${dir.path}/payload').writeAsBytes(List.filled(1024 * 128, 0));
    await h.reopen();
    await expectLater(h.engine.watchCharacters().first, throwsA(isA<TavernImportError>()));

    final rows = await h.engine.characterStorage();
    expect(rows, hasLength(2));
    expect(rows.first.bytes, greaterThan(1024 * 128));
    expect(rows.first.character.name, '坏卡.json');
    expect(rows.last.character.name, 'Guide');
    expect(rows.first.character.id, broken.id);
    expect(await index.exists(), isFalse);
    await h.engine.deleteCharacter(broken.id);
    expect(await dir.exists(), isFalse);
    expect((await h.engine.watchCharacters().first).single.id, h.characterId);
    expect((await h.engine.path(h.chatId)).last.text, 'G');
  });

  for (final damage in ['missing card', 'missing index', 'invalid UTF-8']) {
    test('storage keeps chats and files when a deletion cannot record the source ($damage)', () async {
      final h = await T24Harness.open();
      addTearDown(h.dispose);
      final dir = Directory('${h.root.path}/characters/${h.characterId}');
      final file = File('${dir.path}/${damage == 'missing index' ? 'library' : 'card'}.json');
      await h.engine.close();
      if (damage == 'invalid UTF-8') {
        await file.writeAsBytes([0xff]);
      } else {
        await file.delete();
      }
      await h.reopen();
      expect((await h.engine.characterStorage()).single.character.id, h.characterId);
      await expectLater(h.engine.deleteCharacter(h.characterId), throwsA(isA<FileSystemException>()));
      expect(await dir.exists(), isTrue);
      expect((await h.engine.path(h.chatId)).last.text, 'G');
    });
  }
}

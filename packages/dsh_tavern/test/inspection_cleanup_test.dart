import 'dart:io';

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'support/t24_engine_harness.dart';

void main() {
  test('only old prompt bodies go away, per chat, without changing history or usage', () async {
    final h = await T24Harness.open();
    addTearDown(h.dispose);
    final other = await h.engine.createChat(h.characterId);
    const report = TavernUsage(promptTokens: 23, completionTokens: 4, cacheHitTokens: 5);
    final first = await h.reply('first', usage: report);
    final second = await h.reply('second');
    final third = await h.reply('third');
    final last = await h.reply('last');
    final solo = await h.reply('different chat', chatId: other);
    final engine = h.engine;
    final before = await engine.inspectTurn(h.chatId, nodeId: first.nodeId);
    expect(before!.prompt, isNotNull);

    final result = await engine.cleanupInspectionPrompts();
    expect(result.removed, 2);
    expect(result.compacted, isTrue);
    expect(result.freedBytes, greaterThan(0));
    expect((await engine.cleanupInspectionPrompts()).removed, 0);
    await h.reopen();

    final after = await h.engine.inspectTurn(h.chatId, nodeId: first.nodeId);
    expect(after!.prompt, isNull);
    expect(after.reportedUsage!.promptTokens, 23);
    expect(after.worldInfo, before.worldInfo);
    expect(after.state, before.state);
    expect(after.logicalTurnId, before.logicalTurnId);
    expect((await h.engine.inspectTurn(h.chatId, nodeId: second.nodeId))!.prompt, isNull);
    expect((await h.engine.inspectTurn(h.chatId, nodeId: third.nodeId))!.prompt, isNotNull);
    expect((await h.engine.inspectTurn(h.chatId))!.nodeId, last.nodeId);
    expect((await h.engine.inspectTurn(other, nodeId: solo.nodeId))!.prompt, isNotNull);
    expect(
      (await h.engine.path(h.chatId)).map((m) => m.text),
      containsAllInOrder(['first', 'second', 'third', 'last']),
    );
    await h.engine.edit(h.chatId, first.nodeId, 'edited');
    expect((await h.engine.pathUsage(h.chatId)).single.promptTokens, 23);
  });

  test('ignores foreign, newer-version and failed evidence and protects the latest pointer', () async {
    final h = await T24Harness.open();
    addTearDown(h.dispose);
    final nodes = [for (var i = 0; i < 7; i++) await h.reply('line $i')];
    final db = sqlite3.open('${h.root.path}/tavern.sqlite3');
    try {
      void patch(int i, String field, Object value) => db.execute(
        "UPDATE nodes SET extra = json_set(extra, '\$.dshgo.inspection.$field', ?) WHERE id = ?",
        [value, nodes[i].nodeId],
      );
      patch(0, 'chatId', 'foreign');
      patch(1, 'version', 2);
      patch(2, 'status', 'failed');
      db.execute(r"UPDATE chats SET metadata = json_set(metadata, '$.dshgo.latestInspection.nodeId', ?) WHERE id = ?", [
        nodes[3].nodeId,
        h.chatId,
      ]);
      final result = await h.engine.cleanupInspectionPrompts();
      expect(result.removed, 1);
      final removed = db.select(
        r"SELECT id FROM nodes WHERE json_extract(extra, '$.dshgo.inspection.status') IS NOT NULL AND json_type(extra, '$.dshgo.inspection.prompt') IS NULL",
      );
      expect(removed.single['id'], nodes[4].nodeId);
    } finally {
      db.close();
    }
  });

  test('rolling retention starts with opt-in, survives restart and does not count continuations twice', () async {
    final h = await T24Harness.open();
    addTearDown(h.dispose);
    final original = await h.reply('preference was off');
    await h.engine.setSettings({'limitInspectionPrompts': true});
    final first = await h.reply('one', usage: const TavernUsage(promptTokens: 9));
    final second = await h.reply('two');
    await h.reopen();
    final call = h.model.prepare();
    final stream = T24Events(h.engine.continueReply(h.chatId, second.nodeId));
    await call.listening.future;
    call.add(const ModelText(' extended'));
    await call.finish();
    await stream.done.future;
    Future<bool> hasBody(TavernMessage m) async =>
        (await h.engine.inspectTurn(h.chatId, nodeId: m.nodeId))!.prompt != null;
    expect(await hasBody(first), isTrue);
    final third = await h.reply('three');
    expect(await hasBody(first), isFalse);
    expect((await h.engine.pathUsage(h.chatId)).single.promptTokens, 9);
    expect(await hasBody(second), isTrue);
    expect(await hasBody(third), isTrue);
    expect(await hasBody(original), isTrue);
    await h.engine.setSettings({'limitInspectionPrompts': false});
    await h.reply('four');
    await h.reply('five');
    expect(await hasBody(second), isTrue);
    expect(await hasBody(third), isTrue);
  });

  for (final change in ['hidden', 'deleted', 'failed continuation']) {
    test('a $change reply cannot evict the previous successful request', () async {
      final h = await T24Harness.open();
      addTearDown(h.dispose);
      await h.engine.setSettings({'limitInspectionPrompts': true});
      final first = await h.reply('one');
      final second = await h.reply('two');
      String? undo;
      if (change == 'failed continuation') {
        final call = h.model.prepare();
        final stream = T24Events(h.engine.continueReply(h.chatId, second.nodeId));
        await call.listening.future;
        call.add(const ModelText(' continued'));
        call.fail(TavernFailure.server, 'synthetic failure');
        await stream.done.future;
        final failed = await h.engine.inspectTurn(h.chatId, nodeId: second.nodeId);
        expect(failed!.status, TavernInspectionStatus.failed);
      } else {
        undo = await h.engine.deleteFrom(h.chatId, second.nodeId);
        if (change == 'deleted') await h.reopen();
      }
      Future<bool> hasPrompt(TavernMessage m) async =>
          (await h.engine.inspectTurn(h.chatId, nodeId: m.nodeId))?.prompt != null;
      final third = await h.reply('three');
      expect(await hasPrompt(first), isTrue);
      expect(await hasPrompt(third), isTrue);
      if (change == 'hidden') {
        expect(await h.engine.undoDeleteFrom(h.chatId, undo!), isTrue);
        expect(await hasPrompt(second), isTrue);
      }
      final fourth = await h.reply('four');
      expect(await hasPrompt(first), isFalse);
      expect(await hasPrompt(third), isTrue);
      expect(await hasPrompt(fourth), isTrue);
    });
  }

  test('cleanup and backup respect active turns and each other', () async {
    final h = await T24Harness.open();
    addTearDown(h.dispose);
    final call = h.model.prepare();
    final stream = T24Events(h.engine.send(h.chatId, 'hi'));
    await call.listening.future;
    final busy = throwsA(isA<TavernModelException>().having((e) => e.kind, 'kind', TavernFailure.busy));
    await expectLater(h.engine.cleanupInspectionPrompts(), busy);
    call.add(const ModelText('answer'));
    await call.finish();
    await stream.done.future;
    final target = File('${h.root.path}.zip');
    addTearDown(() async {
      if (await target.exists()) await target.delete();
    });
    final cleanup = h.engine.cleanupInspectionPrompts();
    await expectLater(h.engine.backup(target.path), busy);
    await cleanup;
    await h.engine.backup(target.path);
    expect(await target.exists(), isTrue);
  });
}

part of 'chat_store.dart';

// A card or imported chat may also carry opaque fields called "inspection".
// Only trim our completed attempts, never an undoable deletion or stream.
const _savedPrompt = r'''
  deleted_by IS NULL AND stream_text IS NULL
  AND json_extract(extra, '$.dshgo.inspection.version') = 1
  AND json_extract(extra, '$.dshgo.inspection.chatId') = chat_id
  AND json_extract(extra, '$.dshgo.inspection.nodeId') = id
  AND json_extract(extra, '$.dshgo.inspection.status') = 'completed'
  AND json_type(extra, '$.dshgo.inspection.prompt') = 'object'
''';

const _trimPrompt = r"UPDATE nodes SET extra = json_remove(extra, '$.dshgo.inspection.prompt')";

extension InspectionStore on ChatStore {
  // Part of the same transaction as the new inspection and its latest pointer.
  // Track only turns saved while opted in. No scan of older chat history on send.
  void retainRecentPrompts(Map<String, Object?> own, String chatId, String nodeId) {
    final recent = switch (own['recentPromptNodes']) {
      final List<Object?> ids => ids.whereType<String>().where((id) => id != nodeId).take(2).toList(),
      _ => <String>[],
    };
    if (recent.length == 2) {
      // A deletion or a failed continuation may have retired the newer
      // inspection. Only evict the older one when both are still eligible.
      final saved = _db.select('SELECT id FROM nodes WHERE chat_id = ? AND id IN (?, ?) AND $_savedPrompt', [
        chatId,
        ...recent,
      ]);
      recent.retainWhere((id) => saved.any((row) => row['id'] == id));
      if (saved.length == 2) {
        _db.execute('$_trimPrompt WHERE chat_id = ? AND id = ?', [chatId, recent.removeLast()]);
      }
    }
    own['recentPromptNodes'] = [nodeId, ...recent];
  }

  // Keep the latest pair for cache comparison. Continuations can update an
  // older node, so insertion order only breaks ties. Keep the explicit pointer
  // even when the clock has changed. Never materialize prompt bodies in Dart.
  static Future<TavernInspectionCleanup> cleanup(String path) => Isolate.run(() {
    final db = sqlite3.open(path, mode: OpenMode.readWrite);
    try {
      final before = _databaseBytes(path);
      db.execute('''
WITH ranked AS MATERIALIZED (
  SELECT seq, id, chat_id, row_number() OVER (
    PARTITION BY chat_id ORDER BY julianday(json_extract(extra, '\$.dshgo.inspection.startedAt')) DESC, seq DESC
  ) AS position
  FROM nodes WHERE $_savedPrompt
)
$_trimPrompt WHERE seq IN (
  SELECT ranked.seq FROM ranked JOIN chats c ON c.id = ranked.chat_id
  WHERE position > 2 AND ranked.id IS NOT json_extract(c.metadata, '\$.dshgo.latestInspection.nodeId')
)
''');
      final removed = db.select('SELECT changes()').single.values.first as int;
      // This step can need extra free space. The atomic UPDATE has already
      // committed, so distinguish a failed compaction from a failed removal.
      try {
        if (removed > 0 || db.select('PRAGMA freelist_count').single.values.first != 0) {
          db.execute('VACUUM');
        }
        final checkpoint = db.select('PRAGMA wal_checkpoint(TRUNCATE)').single;
        final freedBytes = max(0, before - _databaseBytes(path));
        return (removed: removed, freedBytes: freedBytes, compacted: checkpoint['busy'] == 0);
      } on SqliteException {
        return (removed: removed, freedBytes: 0, compacted: false);
      }
    } finally {
      db.close();
    }
  });
}

int _databaseBytes(String path) {
  final wal = File('$path-wal');
  return File(path).lengthSync() + (wal.existsSync() ? wal.lengthSync() : 0);
}

part of 'backup_store.dart';

typedef OfflineMessage = ({bool user, String text, DateTime time});

/// Text kept for reading, separate from the Host's opaque restore archives.
class OfflineChat {
  const OfflineChat._({
    required this.id,
    required this.owner,
    required this.hostName,
    required this.workspaceId,
    required this.sessionId,
    required this.title,
    required this.savedAt,
    required this.throughSeq,
    required this.count,
  });

  factory OfflineChat._fromJson(Map<String, dynamic> json) => OfflineChat._(
    id: json['id'] as String,
    owner: json['owner'] as String,
    hostName: json['hostName'] as String,
    workspaceId: json['workspaceId'] as String,
    sessionId: json['sessionId'] as String,
    title: json['title'] as String,
    savedAt: DateTime.parse(json['savedAt'] as String),
    throughSeq: json['throughSeq'] as int,
    count: json['count'] as int,
  );

  final String id;
  final String owner;
  final String hostName;
  final String workspaceId;
  final String sessionId;
  final String title;
  final DateTime savedAt;
  final int throughSeq;
  final int count;

  Map<String, Object> _toJson() => {
    'id': id,
    'owner': owner,
    'hostName': hostName,
    'workspaceId': workspaceId,
    'sessionId': sessionId,
    'title': title,
    'savedAt': savedAt.toIso8601String(),
    'throughSeq': throughSeq,
    'count': count,
  };
}

extension OfflineHistory on SessionBackupStore {
  Future<List<OfflineMessage>?> readOffline(OfflineChat chat) async {
    final file = File('${directory.path}/${chat.id}.enc');
    final Uint8List plain;
    try {
      plain = await _decrypt(await file.readAsBytes());
    } on PathNotFoundException {
      return null;
    } on SecretBoxAuthenticationError {
      return null;
    } on ArgumentError {
      // A truncated file may not have enough bytes for the envelope.
      return null;
    }
    final data = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
    if (data['id'] != chat.id) return null;
    return [
      for (final row in data['messages'] as List)
        (user: row[0] as bool, text: row[1] as String, time: DateTime.fromMillisecondsSinceEpoch(row[2] as int)),
    ];
  }

  /// Read a fixed, durable prefix, never a draft or a live Agent stream.
  /// Older pages stop at the last verified local cursor.
  Future<OfflineChat?> syncOffline(
    DshClient client, {
    required String owner,
    required String hostName,
    required String workspaceId,
    required String sessionId,
    required String title,
    required bool Function() current,
  }) async {
    void check() {
      if (!current()) throw const SessionTransferCancelledException();
    }

    final previous = _offline
        .where((c) => c.owner == owner && c.workspaceId == workspaceId && c.sessionId == sessionId)
        .firstOrNull;
    final saved = previous == null ? null : await readOffline(previous);
    check();
    final head = await client.projections(sessionId);
    check();
    if (head == null || head.asOfSeq < 0) throw StateError('OFFLINE_HISTORY_UNAVAILABLE');
    final through = head.asOfSeq;
    final from = saved == null ? 0 : previous!.throughSeq + 1;
    if (through < from - 1) throw StateError('OFFLINE_HISTORY_REWOUND');
    if (through == from - 1) return previous;

    final window = HistoryWindow(maxMessages: min(500, through - from + 1));
    final added = <OfflineMessage>[];
    var cursor = through;
    while (cursor >= from) {
      final page = await window.read(
        client,
        sessionId,
        throughSeq: through,
        beforeSeq: cursor == through ? null : cursor + 1,
        current: current,
      );
      check();
      for (final event in page.events.reversed) {
        if (event.seq != cursor) throw StateError('OFFLINE_HISTORY_GAP');
        final text = switch (event) {
          UserMessageEvent() when event.isHumanPrompt => event.message.text,
          AssistantMessageEvent() => event.message.text,
          _ => '',
        };
        if (text.trim().isNotEmpty) added.add((user: event is UserMessageEvent, text: text, time: event.time));
        if (--cursor < from) break;
      }
      if (cursor >= from && (!page.hasMore || page.events.isEmpty)) throw StateError('OFFLINE_HISTORY_GAP');
    }

    final messages = [...?saved, ...added.reversed];
    if (messages.isEmpty) return null;
    final chat = OfflineChat._(
      id: newBackupId(),
      owner: owner,
      hostName: hostName,
      workspaceId: workspaceId,
      sessionId: sessionId,
      title: head.title ?? title,
      savedAt: DateTime.now(),
      throughSeq: through,
      count: messages.length,
    );
    // Publish the new file and catalog together. A cancelled read or failed
    // catalog write keeps the previous offline conversation accessible.
    await _writeEncrypted(
      '${chat.id}.enc',
      utf8.encode(jsonEncode({
        'id': chat.id,
        'messages': [
          for (final m in messages) [m.user, m.text, m.time.millisecondsSinceEpoch],
        ],
      })),
    );
    try {
      check();
      await _save(_backups, _restores, offline: [chat, ..._offline.where((c) => c != previous)]);
    } catch (_) {
      await _deleteUncommitted(File('${directory.path}/${chat.id}.enc'));
      rethrow;
    }
    if (previous != null) await _deleteUncommitted(File('${directory.path}/${previous.id}.enc'));
    return chat;
  }

  Future<void> deleteOffline(OfflineChat chat) async {
    await _save(_backups, _restores, offline: _offline.where((c) => c.id != chat.id).toList());
    final file = File('${directory.path}/${chat.id}.enc');
    if (await file.exists()) await file.delete();
  }
}

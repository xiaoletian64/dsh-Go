import 'dart:async';

import 'carrier/tunnel_carrier.dart';

/// The Host's display order. A question or approval stays ahead of running
/// work, even if a later turn is emitting updates.
enum AttentionStatus { question, approval, running, failedUnread, completedUnread }

class RemoteAttentionItem {
  RemoteAttentionItem._(
    this.id,
    this.backend,
    this.mode,
    this.sessionId,
    this.title,
    this.status,
    this.updatedAt,
    this.workspace,
    this.summary,
    this.adapter,
  );

  final String id;
  final String backend;
  final String mode;
  final String sessionId;
  final String title;
  final AttentionStatus status;
  final int updatedAt;
  final String? workspace;
  final String? summary;
  final String? adapter;

  /// A running session and each pending request have different item IDs.
  (String, String?, String) get sessionKey => (backend, adapter, sessionId);

  bool get unread => status == AttentionStatus.failedUnread || status == AttentionStatus.completedUnread;
  bool get waiting => status == AttentionStatus.question || status == AttentionStatus.approval;
  bool get isDshChat => backend == 'harness' && mode == 'agent';

  factory RemoteAttentionItem._parse(Object? data) {
    if (data case {
      'id': final String id,
      'backend': final String backend,
      'mode': final String mode,
      'sessionId': final String sessionId,
      'sessionTitle': final String title,
      'status': final String status,
      'updatedAt': final int updatedAt,
    } when id.isNotEmpty && sessionId.isNotEmpty) {
      return RemoteAttentionItem._(
        id,
        backend,
        mode,
        sessionId,
        title,
        switch (status) {
          'waiting_question' => AttentionStatus.question,
          'waiting_approval' => AttentionStatus.approval,
          'running' => AttentionStatus.running,
          'failed_unread' => AttentionStatus.failedUnread,
          'completed_unread' => AttentionStatus.completedUnread,
          _ => throw const FormatException('Unknown attention status'),
        },
        updatedAt,
        data['workspaceLabel'] as String?,
        data['summary'] as String?,
        data['acpAdapter'] as String?,
      );
    }
    throw const FormatException('Invalid attention item');
  }

  static int _compare(RemoteAttentionItem a, RemoteAttentionItem b) {
    final order = a.status.index.compareTo(b.status.index);
    if (order != 0) return order;
    final recent = b.updatedAt.compareTo(a.updatedAt);
    return recent != 0 ? recent : a.id.compareTo(b.id);
  }
}

/// Only the authenticated tunnel carries session details. The Control
/// channel's host-to-server attention signal is a separate protocol.
extension RemoteAttentionInbox on RemoteHostSession {
  static const capability = 'attention.inbox.v1';

  /// One subscription per live Host connection. A Host may send the initial
  /// snapshot *before* the response to follow; subscribe before making the call.
  Stream<List<RemoteAttentionItem>> followAttention() {
    if (!capabilities.contains(capability)) return const Stream.empty();
    return Stream.multi((output) {
      final items = <String, RemoteAttentionItem>{};
      // A live event may beat the follow reply. Don't expose partial lists
      // or let a newer delta make the very first snapshot look stale.
      final early = <(int, Object?)>[];
      var revision = -1;
      void delta(int next, Object? frame) {
        // Eviction and upsert, or multiple read receipts, can share a revision.
        if (next < revision) return;
        switch (frame) {
          case {'type': 'upsert', 'item': final entry}:
            final item = RemoteAttentionItem._parse(entry);
            items[item.id] = item;
          case {'type': 'remove', 'itemId': final String id}:
            items.remove(id);
          default:
            throw const FormatException();
        }
        revision = next;
      }

      void accept(Object? frame) {
        if (output.isClosed) return;
        try {
          if (frame is! Map || frame['revision'] is! int) throw const FormatException();
          final next = frame['revision'] as int;
          if (next < revision) return;
          if (frame case {'items': final List<Object?> entries}) {
            if (next == revision) return;
            items.clear();
            for (final entry in entries) {
              final item = RemoteAttentionItem._parse(entry);
              items[item.id] = item;
            }
            revision = next;
            for (final (rev, event) in early) {
              if (rev > next) delta(rev, event);
            }
            early.clear();
          } else if (revision < 0) {
            early.add((next, frame));
            return;
          } else {
            delta(next, frame);
          }
          output.add(items.values.toList()..sort(RemoteAttentionItem._compare));
        } on Object {
          output.addError(const FormatException('Invalid attention update'));
          output.close();
        }
      }

      final events = rpc.events.listen((event) {
        if (event.event == 'attention.follow.event') accept(event.data);
      }, onDone: output.close);
      output.onCancel = () async {
        unawaited(events.cancel());
        if (!isClosed) {
          try {
            await rpc.call('attention.unfollow', const {});
          } on Object {
            // The Host also releases this subscription on disconnect.
          }
        }
      };
      rpc
          .call('attention.follow', const {})
          .then(
            accept,
            onError: (Object _, StackTrace stack) {
              if (output.isClosed) return;
              output.addError(StateError('Could not follow attention inbox'), stack);
              output.close();
            },
          );
    });
  }

  /// Mark completion/failure notifications read only. This can never answer
  /// a question or grant an approval.
  Future<void> markAttentionRead(RemoteAttentionItem item) => markAttentionResultsRead([item]);

  Future<void> markAttentionResultsRead(Iterable<RemoteAttentionItem> items) async {
    final ids = [for (final item in items) if (item.unread) item.id];
    if (ids.isEmpty) return;
    final result = await rpc.call('attention.ackUnread', {'itemIds': ids});
    if (result is! Map || result['ok'] != true) throw const FormatException('Invalid read receipt');
  }
}

// Shared completion reminders on Hosts that publish sessionStatus/follow.
import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'chat_state.dart';
import 'connection_state.dart';
import 'hosts_state.dart';
import 'notify_state.dart';
import 'read_list_identity.dart';

typedef SessionReadingSource = ({DshClient client, MuxGeneration generation, ReadListIdentity? identity});

final sessionReadingSourceProvider = Provider.autoDispose<SessionReadingSource?>((ref) {
  // Looking at the drawer on an agents-only desktop must not start DSH.
  if (!watchActiveConnectionStarted(ref)) return null;
  final connection = ref.watch(readListLiveConnectionProvider);
  if (connection == null) return null;
  final generation = watchReadListGeneration(ref, connection.client);
  if (generation == null) return null;
  return (client: connection.client, generation: generation, identity: ref.watch(readListIdentityProvider));
});

// Older Hosts can reject this optional stream. Their local timestamps remain
// authoritative. DshClient itself reopens supported streams on reconnect.
final _reading = StreamProvider.autoDispose.family<Map<String, SessionReadState>, SessionReadingSource>(
  (ref, source) => source.client.watchSessionReading(),
  retry: (_, _) => null,
);

final sessionReadingProvider = Provider.autoDispose<Map<String, SessionReadState>?>((ref) {
  final source = ref.watch(sessionReadingSourceProvider);
  return source == null ? null : ref.watch(_reading(source)).asData?.value;
});

int? _displayedTurn(ChatState chat) {
  if (chat.loading || !chat.controlReady || chat.syncError != null) return null;
  final last = chat.turns.lastOrNull;
  if (last == null) return 0;
  return last.running ? last.turn - 1 : last.turn;
}

/// Attached only by an open ChatScreen. Drawer previews never open a
/// conversation to mark it read. Read up to the last completion the Host and
/// this view have both observed, never a newer one that is still in transit.
final sessionReadReceiptProvider = Provider.autoDispose.family<void, String>((ref, id) {
  final host = ref.watch(activeHostProvider);
  final reading = sessionReadingProvider.select((records) => (ready: records != null, item: records?[id]));
  final displayed = chatProvider(id).select(_displayedTurn);
  var entering = true;
  var scheduled = false;
  (SessionReadingSource, int)? attempted;

  void schedule() {
    if (scheduled) return;
    scheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      scheduled = false;
      if (!ref.mounted || !isViewedChat(ref.read(viewedChatProvider), host, id)) return;
      final item = ref.read(reading).item;
      final source = ref.read(sessionReadingSourceProvider);
      if (source == null || item == null) return;
      final turn = item.completedTurn;
      if (attempted == (source, turn) || (!entering && turn <= item.readTurn) || (ref.read(displayed) ?? -1) < turn) {
        return;
      }
      attempted = (source, turn);
      final clear = entering;
      entering = false;
      // The authoritative response is the follow stream. On failure leave
      // the reminder untouched and let the next visit try again.
      unawaited(source.client.acknowledgeSession(id, turn, clearManual: clear).catchError((Object _) {}));
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  // Entry belongs to this visit, not the connection. A reminder created
  // after an empty baseline must survive even if it arrives before paint.
  ref.listen(reading, (_, next) {
    if (next.ready && next.item?.manualUnread != true) entering = false;
    schedule();
  }, fireImmediately: true);
  ref.listen(displayed, (_, _) => schedule());
  ref.listen(viewedChatProvider, (_, _) => schedule());
});

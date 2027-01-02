import 'dart:async';

import 'package:clock/clock.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/attachments.dart';
import '../../../state/chat_state.dart';
import '../run_info.dart' show formatSpan;
import 'notice_row.dart';

/// Listen here so receiving a chunk doesn't rebuild the whole chat.
class ChatSyncBanner extends ConsumerStatefulWidget {
  const ChatSyncBanner({super.key, required this.sessionId, this.onReconnect});

  final String sessionId;
  final VoidCallback? onReconnect;

  @override
  ConsumerState<ChatSyncBanner> createState() => _ChatSyncBannerState();
}

class _ChatSyncBannerState extends ConsumerState<ChatSyncBanner> {
  Timer? _timer;
  bool _slow = false;
  ({SessionFollowEpoch epoch, int bytes, Stopwatch watch})? _start;
  int? _bytesPerSecond;

  @override
  void initState() {
    super.initState();
    _measureWait(ref.read(chatProvider(widget.sessionId)).syncProgress);
  }

  @override
  void didUpdateWidget(ChatSyncBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.sessionId != oldWidget.sessionId || oldWidget.onReconnect != null && widget.onReconnect == null) {
      _measureWait(ref.read(chatProvider(widget.sessionId)).syncProgress);
    }
  }

  void _measureWait(SessionSyncEvent? progress) {
    // The first observed chunk sets the baseline. Sample only when data
    // arrives, so rebuilding the banner never changes the measured rate.
    final start = _start;
    final transfer = progress?.transfer;
    _bytesPerSecond = null;
    if (progress == null || transfer == null) {
      _start = null;
    } else if (start == null || start.epoch != progress.epoch) {
      _start = (epoch: progress.epoch, bytes: transfer.receivedBytes, watch: clock.stopwatch()..start());
    } else {
      final ms = start.watch.elapsedMilliseconds;
      if (ms > 0) _bytesPerSecond = ((transfer.receivedBytes - start.bytes) * 1000 / ms).round();
    }

    _timer?.cancel();
    _slow = false;
    _timer = Timer(const Duration(seconds: 10), () => setState(() => _slow = true));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final chat = chatProvider(widget.sessionId);
    ref.listen(chat.select((s) => (s.syncProgress, s.resyncing)), (previous, next) {
      if (previous?.$1 != next.$1 || next.$2) _measureWait(next.$1);
    });
    final sync = ref.watch(
      chat.select((s) => (progress: s.syncProgress, lost: s.streamLost, error: s.syncError, retrying: s.resyncing)),
    );
    final progress = sync.progress;
    if (progress?.transfer != null) return _receiving(context, progress!);
    if (widget.onReconnect case final reconnect?) {
      return ErrorBanner(
        info: true,
        message: l10n.chatDisconnected,
        action: (label: l10n.remoteReconnect, onPressed: reconnect),
      );
    }
    final retry = progress?.retry ?? 0;
    // The header already announces normal sync. Offer recovery on a stall
    // without interrupting a late first snapshot.
    if (!sync.lost && retry == 0 && !_slow) return const SizedBox.shrink();
    final banner = ErrorBanner(
      maxLines: null,
      info: !sync.lost,
      message: sync.lost
          ? sync.error ?? l10n.stateChatSyncInterrupted
          : retry > 0
          ? l10n.stateChatSyncRetrying(retry)
          : l10n.stateChatSyncRequired,
      action: sync.retrying
          ? null
          : (label: l10n.stateChatSyncRetry, onPressed: () => unawaited(ref.read(chat.notifier).resync())),
    );
    if (!_slow || sync.lost || sync.retrying || !ref.read(chat.notifier).canLoadRecent) return banner;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        banner,
        TextButton(
          onPressed: () => unawaited(ref.read(chat.notifier).resync(stalled: progress, recentFirst: true)),
          child: Text(l10n.stateChatSyncRecent),
        ),
      ],
    );
  }

  Widget _receiving(BuildContext context, SessionSyncEvent progress) {
    final l10n = context.l10n;
    final p = progress.transfer!;
    final chat = chatProvider(widget.sessionId);
    final done = p.receivedChunks == p.totalChunks;
    final rate = _bytesPerSecond;
    final text = [
      if (progress.retry > 0) l10n.stateChatSyncRetrying(progress.retry),
      done ? l10n.stateChatSyncPreparing : l10n.stateChatSyncReceiving(p.receivedChunks, p.totalChunks),
      '${formatBytes(p.receivedBytes)} / ${formatBytes(p.totalBytes)}',
      if (!done && !_slow && rate != null && rate > 0) ...[
        '${formatBytes(rate)}/s',
        l10n.stateChatSyncEta(formatSpan(Duration(seconds: ((p.totalBytes - p.receivedBytes) / rate).ceil()))),
      ],
      if (_slow && !done) l10n.stateChatSyncSlow,
      if (_slow) l10n.stateChatSyncRestartHint,
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ErrorBanner(
          info: true,
          message: text.join(' · '),
          maxLines: null,
          action: (label: l10n.commonCancel, onPressed: () => ref.read(chat.notifier).cancelSync(progress.epoch)),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: LinearProgressIndicator(value: p.receivedBytes / p.totalBytes, minHeight: 3),
        ),
        if (_slow)
          TextButton(
            onPressed: () => unawaited(ref.read(chat.notifier).resync(stalled: progress)),
            child: Text(l10n.stateChatSyncRetry),
          ),
      ],
    );
  }
}

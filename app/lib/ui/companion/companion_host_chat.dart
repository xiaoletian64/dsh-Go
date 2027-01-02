// An existing DSH chat can borrow the stage. It stays out of CompanionSessions
// and the phone agent, including its memory journal, screen lines and tools.
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../companion/companion_moves.dart';
import '../../companion/companion_reply.dart';
import '../../companion/companion_state.dart';
import '../../l10n/l10n.dart';
import '../../state/app_notes.dart' show withoutAppNotes;
import '../../state/chat_state.dart';
import '../../state/draft_store.dart' show ChatDraftOwner, chatDraftOwnerProvider;
import '../../state/voice_state.dart';
import '../speech/voice_call_page.dart' show openChatCall;
import '../theme/app_icons.dart';
import 'companion_chrome.dart';
import 'companion_composer.dart';
import 'companion_log.dart';
import 'companion_session_bind_sheet.dart';
import 'companion_stage.dart';

class CompanionHostChat extends ConsumerStatefulWidget {
  const CompanionHostChat({
    super.key,
    required this.candidate,
    required this.owner,
    required this.client,
    required this.isCurrent,
    required this.onOpenChat,
    required this.stageBuilder,
    required this.moves,
    this.stageController,
  });

  final CompanionBindCandidate candidate;
  final ChatDraftOwner owner;
  final DshClient client;
  final bool Function() isCurrent;
  final VoidCallback onOpenChat;
  final Widget Function(CompanionStageController, CompanionStageEvents) stageBuilder;
  final CompanionMoves moves;
  final CompanionStageController? stageController;

  @override
  ConsumerState<CompanionHostChat> createState() => _CompanionHostChatState();
}

class _CompanionHostChatState extends ConsumerState<CompanionHostChat> {
  late final _stage = widget.stageController ?? CompanionStageController();
  final _input = TextEditingController();
  final _focus = FocusNode();
  bool _sending = false;
  bool _stageFailed = false;

  String get _id => widget.candidate.sessionId;

  bool _current() =>
      mounted &&
      widget.isCurrent() &&
      ref.read(chatDraftOwnerProvider) == widget.owner &&
      identical(ref.read(companionRoomConnectionProvider)?.client, widget.client);

  bool _target() {
    if (!_current()) return false;
    final controller = ref.read(chatProvider(_id).notifier);
    final snapshot = controller.projections;
    if (snapshot.blank == true) return false;
    if (snapshot.has('agentPreset')) return widget.candidate.accepts(snapshot);
    final preset = controller.header?.agentPreset;
    return preset == null || preset == widget.candidate.preset;
  }

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _input.text;
    if (_sending || text.trim().isEmpty || !_target()) return;
    final route = ModalRoute.of(context);
    setState(() => _sending = true);
    try {
      // Another client (e.g. QQ) may have a turn in flight. Never interrupt it.
      final sent = await ref
          .read(chatProvider(_id).notifier)
          .send(
            text,
            verbatim: true,
            mode: SendMode.queue,
            deliveryAllowed: () => route?.isCurrent == true && _target(),
          );
      if (sent && _current() && _input.text == text) _input.clear();
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  void _animate(ChatState? before, ChatState next) {
    if (before == null || before.loading || !before.controlReady || !next.controlReady || !_target()) return;
    if (before.running != next.running) _stage.command('mood', {'mood': next.running ? 'thinking' : 'idle'});
    final last = next.items.lastOrNull;
    if (last is! AssistantChatItem) return;
    final old = before.items.lastOrNull;
    if (identical(old, last)) return;
    CompanionReply read(AssistantChatItem item) => parseCompanionReply(
      item.text,
      streaming: item.streaming,
      emotions: widget.moves.emotionLabels,
      actions: widget.moves.actionLabels,
    );
    final previous = old is AssistantChatItem && old.key == last.key ? read(old) : null;
    final reply = read(last);
    for (final mark in reply.marks.skip(previous?.marks.length ?? 0)) {
      _stage.command(mark.kind.name, {'name': mark.name, if (mark.native) 'native': true});
    }
    final fresh = reply.words.length - (previous?.words.length ?? 0);
    if (fresh > 0) _stage.command('say', {'chars': fresh});
  }

  // stage.js already handles taps and pats locally. No touch or object events
  // are routed to the phone agent or appended to the Host conversation.
  late final _scene = widget.stageBuilder(
    _stage,
    CompanionStageEvents(
      onReady: () => _stage.command('place', {'mode': 'top', 'share': companionLogHalfTop + 0.04}),
      onFailed: (_) {
        if (mounted) setState(() => _stageFailed = true);
      },
      onTouch: (_, _) {},
      onWake: () {},
      onMood: (_) {},
      onActivity: (_) {},
      onObject: (_) {},
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final candidate = widget.candidate;
    final owner = ref.watch(chatDraftOwnerProvider);
    final connection = ref.watch(companionRoomConnectionProvider);
    Widget changed() => Scaffold(
      appBar: AppBar(),
      body: Center(child: Text(l10n.companionHostChatChanged)),
    );
    if (owner != widget.owner || !identical(connection?.client, widget.client) || !widget.isCurrent()) return changed();
    final chat = ref.watch(chatProvider(_id));
    if (!_target()) return changed();
    final controller = ref.read(chatProvider(_id).notifier);
    ref.listen(chatProvider(_id), _animate);
    final title = candidate.displayTitle(l10n);
    final ready = !chat.loading && chat.controlReady;
    final attention = chat.openApproval != null || chat.questions.isNotEmpty;
    final error = chat.syncError ?? chat.error;
    void openChat() {
      if (_target()) widget.onOpenChat();
    }

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
            Text(
              [connection!.label, ?candidate.preset].join(' · '),
              style: Theme.of(context).textTheme.bodySmall,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
        actions: [
          IconButton(tooltip: l10n.companionLogOpenChat, onPressed: openChat, icon: const Icon(AppIcons.conversations)),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (!_stageFailed) _scene,
                CompanionLog(
                  entries: [
                    ...companionLogFromChat(
                      [
                        for (final item in chat.items)
                          if (item is UserChatItem || item is AssistantChatItem) item,
                      ],
                      emotions: widget.moves.emotionLabels,
                      actions: widget.moves.actionLabels,
                      includeThinking: false,
                    ),
                    for (final pending in chat.pending)
                      if (pending.sourceKind == 'user' && !pending.failed)
                        CompanionLogEntry.you(withoutAppNotes(pending.text)),
                  ],
                  name: title,
                  layout: _stageFailed ? CompanionLogLayout.page : CompanionLogLayout.half,
                  sessionId: _id,
                  sessionOwner: owner,
                  history: chat.items.length,
                  onLoadOlder: chat.hasMoreHistory ? controller.loadOlder : null,
                  loadingOlder: chat.loading || chat.loadingOlder,
                  activity: chat.running ? CompanionActivity.thinking : CompanionActivity.idle,
                  onExpand: openChat,
                  onClose: () => Navigator.of(context).maybePop(),
                ),
              ],
            ),
          ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.all(8),
              child: Text(error, maxLines: 3, overflow: TextOverflow.ellipsis),
            ),
          if (attention)
            TextButton.icon(
              onPressed: openChat,
              icon: const Icon(AppIcons.conversations),
              label: Text(chat.openApproval != null ? l10n.stateAlertPublicApproval : l10n.stateAlertPublicQuestion),
            ),
          SafeArea(
            top: false,
            minimum: const EdgeInsets.symmetric(horizontal: companionEdge, vertical: 8),
            child: CompanionComposer(
              input: _input,
              focus: _focus,
              hint: l10n.companionInputHint(title),
              busy: !ready || _sending,
              running: false,
              listening: false,
              voiceAvailable: false,
              onSend: _send,
              onStop: () {},
              onVoice: () {},
              onCall: ref.watch(voiceEntriesProvider).call && ready
                  ? () {
                      if (!_target()) return;
                      openChatCall(
                        context,
                        title: title,
                        existingSession: _id,
                        session: () async => _id,
                        isCurrent: _target,
                      );
                    }
                  : null,
            ),
          ),
        ],
      ),
    );
  }
}

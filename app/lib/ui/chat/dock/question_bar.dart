import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/chat_error_text.dart';
import '../../../state/chat_reveal.dart';
import '../../../state/chat_state.dart';
import '../../../state/session_detail_state.dart';
import '../../../state/sessions_state.dart';
import '../../common/app_sheet.dart';
import '../../common/sheet_title_bar.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../run_info.dart' show formatClock;
import '../widgets/live_clock.dart';
import '../widgets/question_card.dart';
import 'dock_pill.dart';

/// Keep the live form in the list, where it already owns keyboard focus
/// and its draft. A continued question has a separate, explicit reply path.
class QuestionDockSlot extends ConsumerWidget {
  const QuestionDockSlot({super.key, required this.sessionId}) : waiting = false;
  const QuestionDockSlot.waiting({super.key, required this.sessionId}) : waiting = true;

  final String sessionId;
  final bool waiting;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cards = waiting
        ? ref.watch(chatProvider(sessionId).select((s) => s.questions))
        : ref.watch(sessionPanelsProvider(sessionId).select((s) => s.continuedQuestions));
    final slot = ValueKey(waiting ? 'waiting' : 'continued');
    if (cards.isEmpty) return DockSlot(key: slot, child: null);
    final title = waiting ? context.l10n.activityWaitingAnswer : context.l10n.chatQuestionContinued;
    final timer = waiting && cards.length == 1 && cards.single.timed
        ? ref.watch(questionWaitProvider(cards.single)).value
        : null;
    final count = cards.fold(0, (sum, card) => sum + card.questions.length);
    final summary = count == 1 && cards.length == 1
        ? cards.single.questions.first.question
        : context.l10n.chatQuestionsTitle(count);
    return DockSlot(
      key: slot,
      child: GlassSurface(
        tier: GlassTier.chrome,
        borderRadius: DockMetrics.shape,
        grouped: true,
        onTap: () {
          if (waiting) {
            ref.read(chatRevealProvider.notifier).reveal(sessionId);
            return;
          }
          final bucket = PageStorage.of(context);
          showAppSheet<void>(
            context,
            isScrollControlled: true,
            builder: (_) => PageStorage(
              bucket: bucket,
              child: _QuestionSheet(sessionId: sessionId, initial: cards),
            ),
          );
        },
        child: DockRow(
          leading: DockGlyph.icon(AppIcons.question, color: Theme.of(context).colorScheme.primary),
          content: Text.rich(
            TextSpan(
              text: title,
              style: DockText.title(context),
              children: [TextSpan(text: '  $summary', style: DockText.detail(context))],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: timer == null
              ? DockGlyph.icon(
                  waiting ? AppIcons.scrollToBottom : AppIcons.more,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                )
              : LiveElapsed(
                  since: timer.since,
                  builder: (context, elapsed) {
                    final left = timer.budget - elapsed!;
                    return Text(
                      formatClock(Duration(seconds: (left.inMilliseconds / 1000).ceil())),
                      style: DockText.title(context),
                    );
                  },
                ),
        ),
      ),
    );
  }
}

class _QuestionSheet extends ConsumerStatefulWidget {
  const _QuestionSheet({required this.sessionId, required this.initial});

  final String sessionId;
  final List<UserQuestionRequest> initial;

  @override
  ConsumerState<_QuestionSheet> createState() => _QuestionSheetState();
}

class _QuestionSheetState extends ConsumerState<_QuestionSheet> {
  String? _error;

  Future<void> _answer(UserQuestionRequest request, List<QuestionAnswer> answers) async {
    if (ref.read(currentSessionProvider) != widget.sessionId) return;
    try {
      final accepted = await ref
          .read(sessionPanelsProvider(widget.sessionId).notifier)
          .answerContinued(request, answers);
      if (mounted && !accepted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(context.l10n.chatQuestionNoLongerPending)));
      }
    } catch (e) {
      if (mounted) setState(() => _error = chatErrorText(e, action: context.l10n.stateChatAnswerFailed));
    }
  }

  @override
  Widget build(BuildContext context) {
    // Never retarget an open sheet to an identically named session on a
    // new host or a later question reusing the same tool call id.
    final selected = ref.watch(currentSessionProvider);
    final current = selected == widget.sessionId
        ? ref.watch(sessionPanelsProvider(widget.sessionId).select((s) => s.continuedQuestions))
        : const <UserQuestionRequest>[];
    final visible = widget.initial.where(current.contains);
    if (visible.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ModalRoute.isCurrentOf(context) == true) Navigator.of(context).pop();
      });
      return const SizedBox.shrink();
    }
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar(context.l10n.chatQuestionContinued),
              for (final request in visible) QuestionCard(key: ObjectKey(request), request: request, onAnswer: _answer),
              if (_error case final error?) Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ],
          ),
        ),
      ),
    );
  }
}

import 'package:dsh_client/dsh_client.dart' show CotTranslationLimits;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../speech/speech_out.dart' show speakable;
import '../../../state/chat_state.dart';
import '../../../state/cot_translation_state.dart';
import '../../../state/hosts_state.dart' show HostRef;
import '../../theme/app_icons.dart';
import '../assistant_text.dart';
import '../secret_mask.dart';

/// Owned by one open conversation. Never persist consent or apply it
/// retroactively to the history loaded when opening a chat.
class ReplyTranslations {
  ReplyTranslations(this.host, this.sessionId);

  final HostRef host;
  final String sessionId;
  int? _after;
  bool get enabled => _after != null;

  void stop() => _after = null;

  void _toggle(ChatState chat) {
    final last = chat.turns.lastOrNull;
    _after = enabled ? null : last?.endSeq ?? last?.startSeq;
  }

  bool _accepts(int seq) => _after != null && seq > _after!;
}

String _prose(String text) => speakable(translationLinesOutsideFences(maskSecrets(text, mark: '•')).join('\n'));

typedef TranslationToggle = ({bool enabled, VoidCallback toggle});

/// Only live DSH conversations own a session on the translation host.
/// Pending bubbles, replays and external agents don't mount this widget.
class TranslatableMessage extends ConsumerStatefulWidget {
  const TranslatableMessage({
    super.key,
    required this.sessionId,
    required this.source,
    required this.child,
    this.replies,
    this.completedAt,
  });

  final String sessionId;
  final String? source;
  final Widget child;
  final ReplyTranslations? replies;
  final int? completedAt;

  static WidgetBuilder menuBuilder(
    BuildContext context,
    String text,
    Widget Function(BuildContext, VoidCallback?, TranslationToggle?) build,
  ) {
    final row = context.findAncestorStateOfType<_TranslatableMessageState>();
    if (row == null || row.widget.source == null) return (sheet) => build(sheet, null, null);
    final prose = _prose(text);
    final sessionId = row.widget.sessionId;
    final source = row.widget.source;
    final replies = row.widget.replies;
    if (prose.isEmpty && replies == null) return (sheet) => build(sheet, null, null);
    bool current() =>
        row.mounted &&
        row.widget.sessionId == sessionId &&
        row.widget.source == source &&
        row.widget.replies == replies;
    return (sheet) => Consumer(
      builder: (_, ref, _) {
        final limits = ref.watch(cotTranslationProvider).value;
        final translate = ref.watch(reasoningTranslatorProvider);
        final available = limits != null && translate != null;
        final canEnable =
            replies != null && available && ref.watch(chatProvider(sessionId).select((c) => c.turns.isNotEmpty));
        return build(
          sheet,
          !available || prose.isEmpty
              ? null
              : () {
                  if (current()) row._translate(prose, limits, translate);
                },
          replies == null || (!canEnable && !replies.enabled)
              ? null
              : (
                  enabled: replies.enabled,
                  toggle: () {
                    if (current()) replies._toggle(ref.read(chatProvider(sessionId)));
                  },
                ),
        );
      },
    );
  }

  @override
  ConsumerState<TranslatableMessage> createState() => _TranslatableMessageState();
}

class _TranslatableMessageState extends ConsumerState<TranslatableMessage> with AutomaticKeepAliveClientMixin {
  ReasoningTranslation? _translation;
  String? _autoLanguage;

  void _translate(String prose, CotTranslationLimits limits, ReasoningTranslator translate) {
    final sessionId = widget.sessionId;
    // Resolve auto once. All fragments and retries belong to this request.
    final autoLanguage = limits.targetLanguage == 'auto' ? reasoningUiLanguage : null;
    final target = autoLanguage == null
        ? limits
        : CotTranslationLimits(
            maxTextChars: limits.maxTextChars,
            provider: limits.provider,
            targetLanguage: autoLanguage,
            availableProviders: limits.availableProviders,
          );
    _show(
      ReasoningTranslation(
        maxTextChars: target.maxTextChars,
        translate: (part) => translate(part, limits: target, sessionId: sessionId),
      )..update(prose, running: false),
      autoLanguage: autoLanguage,
    );
  }

  void _newReply() {
    final replies = widget.replies, seq = widget.completedAt, source = widget.source;
    if (seq == null || source == null || replies == null || !replies._accepts(seq)) return;
    final service = ref.watch(cotTranslationProvider);
    if (service.isLoading) return;
    final limits = service.value;
    final translate = ref.watch(reasoningTranslatorProvider);
    final prose = _prose(AssistantText(source).automaticBody);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.replies != replies || widget.completedAt != seq || !replies._accepts(seq)) return;
      replies._after = seq;
      if (limits == null ||
          translate == null ||
          _translation != null ||
          !reasoningNeedsTranslation(prose, limits.targetFor(reasoningUiLanguage))) {
        return;
      }
      _translate(prose, limits, translate);
    });
  }

  @override
  bool get wantKeepAlive => _translation != null;

  void _show(ReasoningTranslation? next, {String? autoLanguage}) =>
      setState(() => _replace(next, autoLanguage: autoLanguage));

  void _replace(ReasoningTranslation? next, {String? autoLanguage}) {
    _translation?.dispose();
    _translation = next;
    _autoLanguage = autoLanguage;
    updateKeepAlive();
  }

  @override
  void didUpdateWidget(TranslatableMessage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_translation != null &&
        (widget.sessionId != oldWidget.sessionId ||
            widget.source != oldWidget.source ||
            widget.replies != oldWidget.replies)) {
      _replace(null);
    }
  }

  @override
  void dispose() {
    _translation?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    _newReply();
    final l10n = context.l10n;
    if (_autoLanguage != null && _autoLanguage != reasoningUiLanguage) _replace(null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        widget.child,
        if (_translation case final translation?)
          ListenableBuilder(
            listenable: translation,
            builder: (context, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    TextButton.icon(
                      icon: const Icon(AppIcons.translate, size: 16),
                      label: Text(l10n.chatViewOriginal),
                      onPressed: () => _show(null),
                    ),
                    if (translation.pending) Text(l10n.chatTranslating),
                    if (translation.failed) ...[
                      Text(l10n.chatTranslationUnavailable),
                      TextButton(onPressed: translation.retry, child: Text(l10n.commonRetry)),
                    ],
                  ],
                ),
                // Service output is plain text, never interactive Markdown.
                if (!translation.pending && !translation.failed) SelectionArea(child: Text(translation.text)),
              ],
            ),
          ),
      ],
    );
  }
}

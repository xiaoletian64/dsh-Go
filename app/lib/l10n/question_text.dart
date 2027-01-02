import 'package:dsh_client/dsh_client.dart';

import 'host_text.dart';
import 'l10n.dart';

/// Presentation only. The Host compares selections with the original labels.
extension QuestionText on UserQuestion {
  // dsh-plan-mode uses the English option labels as answer IDs. Translate
  // only its stock copy, leaving plan content and custom host wording alone.
  bool get _dshPlan => intent?['kind'] == 'plan-review' && intent?['approve'] == 'Approve';

  String? headerText(L10n l10n) => _dshPlan && header == 'Plan review' ? l10n.statePlanPending : header;

  String? _display(String field, L10n l10n) {
    if (intent case {'kind': 'approval', 'display': final Map display}) {
      if (display[field] case final Map text) {
        return localizedHostText({
          for (final MapEntry(:key, :value) in text.entries)
            if (key is String && value is String) key: value,
        }, locale: l10n.localeName);
      }
    }
    return null;
  }

  String promptText(L10n l10n) {
    if (_dshPlan && question == 'Approve this plan and leave plan mode?') return l10n.chatPlanReviewPrompt;
    final text = _display('question', l10n);
    if (text == null) return question;
    // The localized CUA prompt says “this app”. Keep the actual target visible.
    if (intent?['subject'] case {'name': final String name} when name.trim().isNotEmpty) {
      return '${name.trim()} · $text';
    }
    return text;
  }

  String? detailText(L10n l10n) => _display('detail', l10n) ?? detail;

  String? choiceDescription(QuestionOption option, L10n l10n) {
    if (!_dshPlan) return option.description;
    return switch ((option.label, option.description)) {
      ('Approve', 'Leave plan mode; the plan is carried out from the next step.') => l10n.chatPlanApproveDetail,
      ('Keep planning', 'Stay in plan mode; feedback goes back to the model.') => l10n.chatPlanKeepDetail,
      _ => option.description,
    };
  }

  String choiceText(String label, L10n l10n) {
    if (_dshPlan) {
      return switch (label) {
        'Approve' => l10n.chatPlanApprove,
        'Keep planning' => l10n.agentPlanReviewSendNote,
        _ => label,
      };
    }
    final approval = intent;
    if (approval == null || approval['kind'] != 'approval') return label;
    if (label == approval['approve']) {
      if (_display('approve', l10n) case final translated?) return translated;
      if (label == 'Allow for this session') return l10n.chatAllowForSession;
    }
    if (label == 'Deny' && label == approval['reject']) return l10n.chatDecline;
    if (approval['remember'] case final Map remember) {
      if (label == 'Always allow' && label == remember['approve']) return l10n.chatAlwaysAllow;
      if (label == 'Always deny' && label == remember['reject']) return l10n.chatAlwaysDeny;
    }
    return label;
  }
}

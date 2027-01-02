import '../l10n/l10n.dart';

// The phone-skills host emits a short reason code and a phase. Only show
// translations of known codes. Engine output can include private chat content.
final _skip = RegExp(r'phone skills: DRAFT_SKIPPED: (\S+) phase=(?:engine|finish|offer)\b');

String? recentPhoneSkillSkip(List<String> logs, L10n l10n) {
  for (final line in logs.reversed) {
    if (!line.contains('phone skills: ')) continue;
    if (line.contains('phone skills: DRAFT_FAILED') ||
        line.contains('phone skills: DRAFT_REFUSED') ||
        line.contains('phone skills: FINISH_REFUSED')) {
      return l10n.phoneSkillsSkipFailed;
    }
    final code = _skip.firstMatch(line)?[1];
    // A skipped engine step also produces draftFlag at finish. The earlier
    // engine record says why it was skipped.
    if (code == null || code == 'draftFlag') continue;
    return switch (code) {
      'noGoal' => l10n.phoneSkillsSkipGoal,
      'completion' || 'outcome' || 'noFinalAnswer' => l10n.phoneSkillsSkipOutcome,
      'noAction' ||
      'noRun' ||
      'prepare' ||
      'caller' ||
      'observationIncomplete' ||
      'ambiguous' => l10n.phoneSkillsSkipActions,
      'modelSkip' => l10n.phoneSkillsSkipModel,
      'followed' || 'replayOnly' || 'repair' => l10n.phoneSkillsSkipExisting,
      'route' || 'mixed' || 'adapterChanged' => l10n.phoneSkillsSkipProvider,
      'disabled' || 'learnOff' => l10n.phoneSkillsSkipOff,
      'catalogUnavailable' => l10n.phoneSkillsSkipFailed,
      _ when code.startsWith('gap:') => l10n.phoneSkillsSkipActions,
      _ => null,
    };
  }
  return null;
}

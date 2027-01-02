// Native mirror of the official skill catalog (`dsh-client-ui-skill`, the
// skill group of the "/" menu): skills the user can call with `/name` in a
// conversation, from `skills/list`. A skill's sheet puts `/name ` into this
// conversation's composer or a new one (skill_use.dart).

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/connection_state.dart';
import '../../state/features_state.dart';
import '../chat/widgets/change_card.dart' show copyPath;
import '../common/app_sheet.dart';
import '../common/list_page_row.dart';
import '../plugins/plugin_widgets.dart';
import '../session/workspace_files.dart' show FilePreviewPage;
import '../share_code/share_code_host.dart' show pickProfileShare;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'feature_kit.dart';
import 'feature_widgets.dart';
import 'skill_use.dart';

class SkillsPage extends ConsumerWidget {
  const SkillsPage({super.key, required this.sessionId});

  /// Before a session exists, share the slash palette's workspace preview.
  final String? sessionId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final connection = ref.watch(activeConnectionProvider).value;
    final id = sessionId;
    final skills = id == null
        ? AsyncData<List<SkillInfo>?>(ref.watch(recentSkillsForNewChatProvider))
        : ref.watch(skillsProvider(id));
    final list = skills.value;
    return AppPage.list(
      title: l10n.featuresSkills,
      subtitle: Text(l10n.featuresSkillsCallHint),
      actions: [
        if (connection != null && connection.isLocal && connection.hasDsh)
          GlassIconButton(
            icon: AppIcons.add,
            tooltip: l10n.featuresSkillImport,
            onPressed: () async {
              await pickProfileShare(context, skillsOnly: true);
              if (context.mounted && id != null && identical(ref.read(activeConnectionProvider).value, connection)) {
                ref.invalidate(skillsProvider(id));
              }
            },
          ),
        if (connection?.hasDsh == true && id != null)
          GlassIconButton(
            icon: AppIcons.refresh,
            tooltip: l10n.featuresSkillsRefresh,
            onPressed: skills.isLoading ? null : () => ref.invalidate(skillsProvider(id)),
          ),
      ],
      children: [
        if (connection == null || !connection.hasDsh)
          const DshFeatureOffline()
        else if (id != null && list == null && skills.hasError)
          FeatureMessage.error(
            title: l10n.featuresSkillsReadFailed,
            error: skills.error!,
            onRetry: () => ref.invalidate(skillsProvider(id)),
          )
        else if (list == null)
          const FeatureLoading()
        else if (id == null && list.isEmpty)
          FeatureMessage(icon: AppIcons.skill, title: l10n.activitySlashSkillsAfterCreate)
        else if (list.isEmpty)
          FeatureMessage(icon: AppIcons.skill, title: l10n.featuresSkillsEmpty, body: l10n.featuresSkillsEmptyHint)
        else ...[
          ListPageCard(
            children: [
              for (final (i, skill) in list.indexed)
                FadeSlideIn(
                  index: i,
                  child: _SkillRow(skill: skill, onTap: () => _show(context, skill, connection.client)),
                ),
            ],
          ),
          FeatureNote(id == null ? l10n.chatRecentSkillsPreview : l10n.featuresSkillsSourceHint),
        ],
      ],
    );
  }

  Future<void> _show(BuildContext context, SkillInfo skill, DshClient client) => showAppSheet<void>(
    context,
    isScrollControlled: true,
    builder: (sheet) => Consumer(
      builder: (sheet, ref, _) {
        if (!identical(ref.watch(activeConnectionProvider).value?.client, client)) return const FeatureOffline();
        final l10n = sheet.l10n;
        final theme = Theme.of(sheet);
        final colors = DshColors.of(sheet);
        return SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetHeader('/${skill.name}'),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (skill.description.isNotEmpty)
                        Text(skill.description, style: theme.textTheme.bodyMedium?.copyWith(height: 1.6)),
                      if (skill.whenToUse case final usage? when usage.trim().isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Text(
                          l10n.featuresSkillUsage(usage.trim()),
                          style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                        ),
                      ],
                      if (skill.path case final path?) ...[
                        const SizedBox(height: 10),
                        Text(path, style: AppType.monoLabel(color: colors.textTertiary)),
                        Wrap(
                          spacing: 8,
                          children: [
                            if (sessionId case final id?)
                              TextButton.icon(
                                icon: const Icon(AppIcons.document, size: 16),
                                label: Text(l10n.featuresSkillRead),
                                onPressed: () =>
                                    Navigator.of(sheet).push(FilePreviewPage.route(sessionId: id, path: path)),
                              ),
                            TextButton.icon(
                              icon: const Icon(AppIcons.copy, size: 16),
                              label: Text(l10n.activityDiffCopyPath),
                              onPressed: () => copyPath(sheet, path),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(kSheetGutter, 16, kSheetGutter, 12),
                child: SkillUseActions(skill: skill, sessionId: sessionId),
              ),
            ],
          ),
        );
      },
    ),
  );
}

class _SkillRow extends StatelessWidget {
  const _SkillRow({required this.skill, required this.onTap});

  final SkillInfo skill;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    return ListPageRow(
      icon: AppIcons.skill,
      title: '/${skill.name}',
      titleStyle: AppType.monoLabel(color: theme.colorScheme.onSurface).copyWith(fontSize: 14, height: 1.45),
      badge: skill.modelInvocable ? null : PluginBadge(l10n.featuresSkillManual),
      subtitle: skill.description.isEmpty ? null : skill.description,
      onTap: onTap,
    );
  }
}

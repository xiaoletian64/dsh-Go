// One thing she was asked to do, the same shape for every kind: what it is, how it stands, what
// was agreed, what came back, and what can still be done about it.

import 'package:flutter/material.dart';

import '../common/app_sheet.dart';
import '../settings/settings_widgets.dart';
import '../theme/theme.dart';

typedef CompanionTaskAction = ({IconData icon, String label, VoidCallback? onTap});

class CompanionTaskBody extends StatelessWidget {
  const CompanionTaskBody({
    super.key,
    required this.title,
    required this.status,
    this.notes = const [],
    this.facts = const [],
    this.children = const [],
    this.primary,
    this.actions = const [],
  });

  final String title, status;
  final List<String> notes;
  final List<(IconData, String)> facts;
  final List<Widget> children;
  final (String, VoidCallback?)? primary;
  final List<CompanionTaskAction> actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final quiet = theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary);
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6,
              children: [
                Text(title, style: theme.textTheme.titleLarge),
                Text(status, style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                for (final note in notes) Text(note, style: quiet),
              ],
            ),
          ),
          if (facts.isNotEmpty)
            SheetGroup(
              children: [for (final (icon, text) in facts) SettingsTile(icon: icon, tinted: false, title: text)],
            ),
          ...children,
          if (primary case (final label, final onTap))
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: onTap,
                child: Text(label),
              ),
            ),
          if (actions.isNotEmpty)
            SheetGroup(
              children: [
                for (final action in actions)
                  SettingsTile(
                    icon: action.icon,
                    tinted: false,
                    title: action.label,
                    chevron: false,
                    onTap: action.onTap,
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

/// What came back, on one card: lines of [children] under a [title].
class CompanionTaskReport extends StatelessWidget {
  const CompanionTaskReport({super.key, required this.title, this.rows = const [], required this.children});

  final String title;

  /// Full-width rows after the lines: files to open.
  final List<Widget> rows;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: SheetGroup(
      title: title,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(SettingsMetrics.inset, 8, SettingsMetrics.inset, 8),
          child: DefaultTextStyle.merge(
            style: Theme.of(context).textTheme.bodyMedium,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 4, children: children),
          ),
        ),
        ...rows,
      ],
    ),
  );
}

/// The name of one part of a report.
class CompanionTaskPart extends StatelessWidget {
  const CompanionTaskPart(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: Text(text, style: Theme.of(context).textTheme.titleSmall),
  );
}

/// A quiet line: where something was found, what could not be read.
class CompanionTaskNote extends StatelessWidget {
  const CompanionTaskNote(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) =>
      Text(text, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary));
}

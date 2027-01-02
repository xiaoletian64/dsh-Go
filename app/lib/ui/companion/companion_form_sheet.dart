// The two sheets the companion's small questions come in: pick one of a few rows, or change a
// few things and save them. Tapping beside either, back and Esc all mean no.

import 'package:flutter/material.dart';

import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../common/smooth_size.dart';
import '../settings/settings_widgets.dart';
import '../theme/theme.dart';

class CompanionPick<T> {
  const CompanionPick(this.value, this.label, {this.note, this.icon, this.danger = false, this.enabled = true});

  final T value;
  final String label;
  final String? note;
  final IconData? icon;
  final bool danger;
  final bool enabled;
}

/// One of [options], a row each; null when the person closes the sheet.
Future<T?> showCompanionPick<T>(
  BuildContext context, {
  required String title,
  required List<CompanionPick<T>> options,
  void Function(ModalRoute<Object?> route, Route<dynamic>? nextRoute)? onRouteChanged,
}) => showAppSheet<T>(
  context,
  isScrollControlled: true,
  onRouteChanged: onRouteChanged,
  builder: (sheet) => SafeArea(
    top: false,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetTitleBar(title, maxLines: null),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: 12),
            child: SheetGroup(
              children: [
                for (final option in options)
                  Opacity(
                    opacity: option.enabled ? 1 : 0.5,
                    child: SettingsTile(
                      icon: option.icon,
                      tinted: false,
                      danger: option.danger,
                      title: option.label,
                      subtitle: option.note,
                      chevron: false,
                      onTap: option.enabled ? () => Navigator.pop(sheet, option.value) : null,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    ),
  ),
);

/// Something to read whole, to scroll and to select from.
Future<void> showCompanionText(BuildContext context, {required String title, required String text}) =>
    showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (_) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(title, maxLines: 2),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 20),
                child: SelectableText(text, style: Theme.of(context).textTheme.bodyMedium),
              ),
            ),
          ],
        ),
      ),
    );

/// A title, what can be changed, what went wrong, and the one key that saves. The content sits
/// above the keyboard and scrolls; wrap it in a `DiscardGuard` where input could be lost.
class CompanionFormSheet extends StatelessWidget {
  const CompanionFormSheet({
    super.key,
    required this.title,
    required this.children,
    required this.action,
    required this.onAction,
    this.busy = false,
    this.problem,
  });

  final String title;
  final List<Widget> children;
  final String action;
  final VoidCallback? onAction;
  final bool busy;
  final String? problem;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
    child: SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetTitleBar(title),
          Flexible(
            child: SingleChildScrollView(
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
            ),
          ),
          SmoothSize(
            duration: AppMotion.of(context, AppMotion.standard),
            curve: AppMotion.std,
            alignment: Alignment.topLeft,
            child: problem == null
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset + 4, 8, SheetTitleBar.inset + 4, 0),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        problem!,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).danger),
                      ),
                    ),
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 12, SheetTitleBar.inset, 16),
            child: FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              onPressed: busy ? null : onAction,
              child: Text(action),
            ),
          ),
        ],
      ),
    ),
  );
}

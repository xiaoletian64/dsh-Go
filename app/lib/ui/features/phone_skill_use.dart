import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/phone_skill_use.dart';
import '../../state/phone_state.dart';
import '../common/app_sheet.dart';
import '../common/empty_view.dart';
import '../common/row_marks.dart';
import '../engine_settings/field_sheets.dart' show FieldSheetFrame, SheetActions;
import '../settings/settings_widgets.dart' show SettingsTile;
import '../theme/app_icons.dart';

/// Returns a reviewed choice; the caller must keep its source through actual send.
Future<PreparedPhoneSkill?> preparePhoneSkillUse(BuildContext context, {
  required String skillId, required String sessionId,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final origin = PhoneSkillUseOrigin.capture(container, sessionId);
  if (origin == null) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(context.l10n.phoneSkillReplaySourceChanged)));
    return null;
  }
  final prepared = await showAppSheet<PreparedPhoneSkill>(
    context,
    isScrollControlled: true,
    builder: (_) => PhoneSkillReplaySheet(
      skillId: skillId,
      origin: origin,
      container: container,
      channel: container.read(phoneChannelProvider),
    ),
  );
  if (prepared == null) return null;
  if (!context.mounted || !origin.current(container)) {
    unawaited(prepared.discard());
    return null;
  }
  return prepared;
}

class PhoneSkillReplaySheet extends StatefulWidget {
  const PhoneSkillReplaySheet({super.key, required this.skillId, required this.origin,
    required this.container, required this.channel});
  final String skillId;
  final PhoneSkillUseOrigin origin;
  final ProviderContainer container;
  final PhoneChannel channel;
  @override
  State<PhoneSkillReplaySheet> createState() => _PhoneSkillReplaySheetState();
}

class _PhoneSkillReplaySheetState extends State<PhoneSkillReplaySheet> {
  PhoneSkillReplayInspection? _inspection;
  PhoneSkillReplayApp? _selected;
  bool _confirmed = false;
  bool _busy = true;
  bool _stale = false;

  @override
  void initState() {
    super.initState();
    unawaited(_inspect());
  }

  bool get _current => widget.origin.current(widget.container);

  Future<void> _inspect() async {
    if (!_current) {
      setState(() { _busy = false; _stale = true; });
      return;
    }
    final inspection = await widget.channel.inspectSkillReplay(widget.skillId);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _stale = !_current;
      if (!_stale) _inspection = inspection;
    });
  }

  Future<void> _prepare() async {
    final inspection = _inspection;
    final app = _selected;
    if (_busy || !_confirmed || inspection?.available != true || app == null || _stale) return;
    if (!_current) {
      setState(() { _stale = true; _confirmed = false; });
      return;
    }
    setState(() => _busy = true);
    final ready = await widget.channel.prepareSkillReplay(skillId: widget.skillId, revision: inspection!.revision!,
      sessionId: widget.origin.sessionId, app: app);
    if (!mounted || !_current || ready != null && ready.revision != inspection.revision) {
      if (ready != null) unawaited(widget.channel.discardSkillReplay(ready.invocation));
      if (mounted) setState(() { _busy = false; _stale = true; _confirmed = false; });
      return;
    }
    if (ready == null) {
      setState(() { _busy = false; _confirmed = false; _inspection = const PhoneSkillReplayInspection.unavailable(); });
      return;
    }
    Navigator.of(context).pop(PreparedPhoneSkill(origin: widget.origin, ready: ready, channel: widget.channel,
      text: context.l10n.phoneSkillReplayStartText(jsonEncode({'operation': 'start', 'invocation': ready.invocation}))));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final inspection = _inspection;
    final ready = !_stale && inspection?.available == true;
    final quiet = theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return FieldSheetFrame(
      title: l10n.phoneSkillReplayReview,
      actions: ready
          ? SheetActions(
              primary: FilledButton(
                onPressed: _busy || !_confirmed || _selected == null ? null : _prepare,
                child: _busy
                    ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : Text(l10n.phoneSkillReplayToComposer),
              ),
            )
          : null,
      children: [
        if (_stale)
          EmptyView(icon: AppIcons.warning, title: l10n.phoneSkillReplaySourceChanged, compact: true)
        else if (inspection == null)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 40),
            child: Center(child: SizedBox.square(dimension: 22, child: CircularProgressIndicator(strokeWidth: 2))),
          )
        else if (!inspection.available)
          EmptyView(icon: AppIcons.unsupported, title: l10n.phoneSkillReplayUnavailable, compact: true)
        else ...[
          Text(inspection.summary!, style: theme.textTheme.bodyLarge),
          const SizedBox(height: 4),
          Text(l10n.phoneSkillBundleRevision(inspection.revision!), style: quiet),
          const SizedBox(height: 16),
          SheetGroup(
            margin: EdgeInsets.zero,
            children: [
              for (final app in inspection.apps)
                Semantics(
                  selected: identical(_selected, app),
                  inMutuallyExclusiveGroup: true,
                  child: SettingsTile(
                    title: app.label,
                    subtitle: app.packageName,
                    trailing: RowCheck(visible: identical(_selected, app)),
                    onTap: _busy
                        ? null
                        : () => setState(() {
                            _selected = app;
                            _confirmed = false;
                          }),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          CheckboxListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4),
            controlAffinity: ListTileControlAffinity.leading,
            value: _confirmed,
            onChanged: _busy || _selected == null
                ? null
                : feelCheck((value) => setState(() => _confirmed = value == true)),
            title: Text(l10n.phoneSkillReplayConfirm, style: theme.textTheme.bodyMedium),
          ),
        ],
      ],
    );
  }
}

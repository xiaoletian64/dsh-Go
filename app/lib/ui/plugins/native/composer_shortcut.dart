// One optional key beside Send. It mirrors an existing action; the original
// capsule and its permissions, busy state and cancellation remain in place.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../plugins/native/native_model.dart';
import '../../../plugins/native/native_state.dart';
import '../../../state/host_display_order.dart';
import '../../../state/hosts_state.dart';
import '../../../ui_config/ui_config_model.dart';
import '../../../ui_config/ui_config_state.dart';
import '../../chat/usage_sheet.dart' show formatPercent;
import '../../chat/widgets/context_ring.dart';
import '../../features/schedule_editor/schedule_pickers.dart' show Choice, showChoiceSheet;
import '../../settings/settings_widgets.dart';
import 'composer_capsules.dart';
import 'native_taps.dart';

const _usage = 'context';

// Store zero or one id using the same per-host preferences as other pinned UI.
final composerShortcutProvider = NotifierProvider<HostDisplayOrder, List<String>>(
  () => HostDisplayOrder('composer.shortcut'),
);

typedef _Item = ({UiQuickAction? quick, NativeAction? plugin});

final _itemsProvider = Provider.autoDispose<Map<String, _Item>>((ref) {
  final quick = ref.watch(uiOverridesProvider.select((ui) => ui.config.quickActions));
  final plugins = ref.watch(nativeComposerActionsProvider);
  return {
    // Reordering must not silently replace a pinned shortcut with a different command.
    for (final q in quick ?? const <UiQuickAction>[])
      'ui:${UiConfigEntry(key: UiSettingKey.quickActions, pointer: '/composer/quickActions', value: q.toJson()).hash}':
          (quick: q, plugin: null),
    for (final a in plugins) 'plugin:${a.package}#${a.id}': (quick: null, plugin: a),
  };
});

class ComposerShortcutTile extends ConsumerWidget {
  const ComposerShortcutTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final host = ref.watch(activeHostProvider);
    final selected = ref.watch(composerShortcutProvider).firstOrNull ?? '';
    final choices = [
      Choice('', l10n.hubComposerShortcutNone, subtitle: l10n.hubComposerShortcutHint),
      Choice(_usage, l10n.hubComposerShortcutContext),
      for (final MapEntry(:key, :value) in ref.watch(_itemsProvider).entries)
        if (value.plugin case final action?)
          Choice(key, action.label, subtitle: ref.watch(nativePluginTitleProvider(action.package)), icon: action.icon)
        else
          Choice(key, value.quick!.label, subtitle: 'ui.json'),
    ];
    return SettingsTile(
      spot: Spots.composerShortcut,
      subtitle: choices.where((c) => c.value == selected).firstOrNull?.title ?? l10n.hubComposerShortcutUnavailable,
      onTap: () async {
        final id = await showChoiceSheet<String>(
          context,
          title: l10n.hubComposerShortcut,
          choices: choices,
          selected: selected,
        );
        if (id == null || !context.mounted || ref.read(activeHostProvider) != host) return;
        await ref.read(composerShortcutProvider.notifier).save(id.isEmpty ? [] : [id]);
      },
    );
  }
}

/// Return null for an absent or unavailable key so Composer reserves no gap.
/// Build the tap below NativeComposerScope, where the actual input is lent.
Widget? composerShortcut(
  WidgetRef ref, {
  required Object groupId,
  required String? sessionId,
  required bool actionsEnabled,
  required double? contextFraction,
  required VoidCallback? onUsage,
}) {
  final id = ref.watch(composerShortcutProvider).firstOrNull;
  if (id == null) return null;
  final host = ref.watch(activeHostProvider);
  final item = id == _usage ? null : ref.watch(_itemsProvider)[id];
  if (id == _usage) {
    if (contextFraction == null || onUsage == null) return null;
  } else if (!actionsEnabled || item == null || (sessionId == null && item.quick?.action is UiCommandAction)) {
    return null;
  }
  return TextFieldTapRegion(
    groupId: groupId,
    child: Consumer(
      key: ValueKey((host, sessionId, id)),
      builder: (context, ref, _) {
        final l10n = context.l10n;
        final action = item == null
            ? null
            : composerCapsules(
                context,
                ref,
                sessionId: sessionId,
                quick: [?item.quick],
                plugins: [?item.plugin],
              ).single;
        final busy = action?.busyKey;
        final work = busy == null ? null : ref.watch(nativeWorkOfProvider(busy));
        final label = action?.label ?? formatPercent(contextFraction!);
        final description = action == null
            ? '${l10n.hubComposerShortcutContext} $label'
            : action.source == null
            ? label
            : '$label · ${l10n.plugslotsFromPlugin(action.source!)}';
        final tap = work == null ? action?.onTap ?? onUsage : work.cancel;
        final caption = Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.labelSmall,
        );
        final key = SizedBox.square(
          dimension: 36,
          child: Center(
            child: work != null
                ? const SizedBox.square(dimension: 15, child: CircularProgressIndicator(strokeWidth: 1.6))
                : action?.icon != null
                ? Icon(action!.icon, size: 20)
                : Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: action == null ? FittedBox(fit: BoxFit.scaleDown, child: caption) : caption,
                  ),
          ),
        );
        void activate() {
          if (ref.read(activeHostProvider) != host || NativeComposerScope.maybeOf(context)?.sessionId != sessionId) {
            return;
          }
          tap?.call();
        }

        final hint = work?.cancel != null ? l10n.plugslotsTapToCancel : null;
        return Semantics(
          key: const ValueKey('composer-shortcut'),
          button: true,
          enabled: tap != null,
          label: description,
          hint: hint,
          excludeSemantics: true,
          onTap: tap == null ? null : activate,
          child: Tooltip(
            message: hint ?? description,
            child: InkResponse(
              radius: 20,
              onTap: tap == null ? null : activate,
              child: SizedBox.square(
                dimension: 40,
                child: Center(
                  child: action == null ? ContextRing(fraction: contextFraction, child: key) : key,
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}

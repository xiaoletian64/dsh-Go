import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show ModelSelection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/engine_settings/schema_fields.dart';
import '../../../state/engine_settings/schema_sections.dart';
import '../../../state/engine_settings_state.dart';
import '../../../state/plugin_config/plugin_config_state.dart';
import '../../chat/model_sheet.dart';
import '../../engine_settings/field_row.dart';
import '../../theme/app_icons.dart';

/// A plugin opts in on the model ID field. Both original text editors stay
/// usable when the engine cannot supply a catalog or a model has disappeared.
Widget? pluginModelPicker(SchemaFieldSpec spec, SchemaNode node) {
  final extra = node.meta.extra ?? node.effective.meta.extra;
  if (extra case {'dsh-go/model': {'providerField': final String name}}) {
    if (spec.fallbackNode == null && name != spec.key && kindOf(node) == FieldKind.text) {
      final provider = FieldRef(spec.ns, [...spec.path.take(spec.path.length - 1), name]);
      return _ModelRow(provider: provider, model: spec.ref);
    }
  }
  return null;
}

class _ModelRow extends ConsumerWidget {
  const _ModelRow({required this.provider, required this.model});

  final FieldRef provider;
  final FieldRef model;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(pluginConfigProvider).value;
    final form = state?[model.ns];
    if (state == null || form == null) return const SizedBox.shrink();
    final settings = state.settingsFor(model.ns);
    final view = settings[model.ns]!;
    final sibling = settings.nodeOf(provider);
    if (sibling == null ||
        kindOf(sibling) != FieldKind.text ||
        schemaPathHidden(view, provider.path) ||
        form.isLive(provider.path) != form.isLive(model.path)) {
      return const SizedBox.shrink();
    }

    final enabled =
        settings.canWrite(model.ns) &&
        !schemaPathDisabled(view.schema, model.path) &&
        !schemaPathDisabled(view.schema, provider.path) &&
        !settings.isSaving(model) &&
        !settings.isSaving(provider);
    final service = settings.valueOf(provider);
    final id = settings.valueOf(model);
    final current = service is String && id is String ? ModelSelection(provider: service, model: id) : null;
    void select(ModelSelection? choice) {
      if (!context.mounted) return;
      unawaited(ref.read(pluginConfigProvider.notifier).selectModel(provider, model, choice));
    }

    return EngineFieldRow(
      title: context.l10n.viewModelSelect,
      subtitle: current == null ? null : '${current.provider} / ${current.model}',
      enabled: enabled,
      onTap: enabled
          ? () => showModelSheet(context, current: current, confirmSelection: true, onSelected: select)
          : null,
      trailing: settings.layerOf(provider) == FieldLayer.user || settings.layerOf(model) == FieldLayer.user
          ? IconButton(
              key: ValueKey('plugin-model-reset:${model.path.join('.')}'),
              tooltip: context.l10n.engineFieldRestoreDefault,
              onPressed: enabled ? () => select(null) : null,
              icon: const Icon(AppIcons.restoreDefault),
            )
          : null,
    );
  }
}

part of 'provider_form_page.dart';

// Saved routes carry no record of which fields came from discovery. Offer
// differences one by one, without treating an old value as safe to overwrite.
enum _ModelField { name, context, maxTokens, input }

ProviderModelSpec _refreshModel(ProviderModelSpec current, DiscoveredModel next, Set<_ModelField> fields) =>
    ProviderModelSpec(
      id: current.id,
      name: fields.contains(_ModelField.name) ? next.name : current.name,
      contextWindow: fields.contains(_ModelField.context) ? next.contextWindow : current.contextWindow,
      maxTokens: fields.contains(_ModelField.maxTokens) ? next.maxTokens : current.maxTokens,
      input: fields.contains(_ModelField.input) ? next.inputModalities : current.input,
      extra: current.extra,
    );

Widget? _refreshRow(
  BuildContext context,
  ProviderModelSpec current,
  ModelDefaults defaults,
  DiscoveredModel next,
  Set<_ModelField> selected,
  ValueChanged<_ModelField> toggle,
) {
  final l10n = context.l10n;
  final input = (current.input?.isNotEmpty ?? false) ? current.input! : defaults.input;
  final contextWindow = current.contextWindow ?? defaults.contextWindow;
  final maxTokens = current.maxTokens ?? defaults.maxTokens;
  String modalities(List<String> items) => switch (items) {
    ['text'] => l10n.engineModelInputText,
    ['text', 'image'] || ['image', 'text'] => l10n.engineModelInputTextImage,
    _ => items.join(', '),
  };
  Widget option(_ModelField field, String label, Object? before, Object after) => CheckboxListTile(
    value: selected.contains(field),
    onChanged: (_) => toggle(field),
    title: Text(label, style: settingsTitleStyle(context)),
    subtitle: Text('${before ?? l10n.commonDefault} → $after'),
  );
  final options = [
    if (next.name case final name? when name.trim().isNotEmpty && name != current.id && name != current.label)
      option(_ModelField.name, l10n.commonName, current.label, name),
    if (next.contextWindow case final length? when length > 0 && length != contextWindow)
      option(_ModelField.context, l10n.engineModelContextLength, contextWindow, length),
    if (next.maxTokens case final max? when max > 0 && max != maxTokens)
      option(_ModelField.maxTokens, l10n.engineModelMaxOutput, maxTokens, max),
    if (next.inputModalities case final types? when types.isNotEmpty && !setEquals(types.toSet(), input.toSet()))
      option(_ModelField.input, l10n.engineModelInputType, modalities(input), modalities(types)),
  ];
  if (options.isEmpty) return null;
  return ExpansionTile(
    key: PageStorageKey(current.id),
    tilePadding: const EdgeInsets.symmetric(horizontal: 12),
    leading: SelectionTick(checked: selected.isNotEmpty),
    title: Text(current.id, overflow: TextOverflow.ellipsis, style: settingsTitleStyle(context)),
    subtitle: current.label == current.id ? null : Text(current.label, maxLines: 1, overflow: TextOverflow.ellipsis),
    trailing: Text(l10n.commonUpdate, style: TextStyle(color: Theme.of(context).colorScheme.primary)),
    children: options,
  );
}

Widget _omittedRow(
  BuildContext context,
  List<ProviderModelSpec> models,
  Set<String> removed,
  ValueChanged<String> toggle,
) => ExpansionTile(
  key: const PageStorageKey('provider-omitted-models'),
  tilePadding: const EdgeInsets.symmetric(horizontal: 12),
  title: Text('${context.l10n.engineModelsNotListed} (${models.length})', style: settingsTitleStyle(context)),
  children: [
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Text(context.l10n.engineModelsNotListedHint, style: Theme.of(context).textTheme.bodySmall),
    ),
    for (final model in models)
      CheckboxListTile(
        key: ValueKey('remove-omitted:${model.id}'),
        value: removed.contains(model.id),
        onChanged: (_) => toggle(model.id),
        title: Text(model.id),
        subtitle: model.label == model.id ? null : Text(model.label),
      ),
  ],
);

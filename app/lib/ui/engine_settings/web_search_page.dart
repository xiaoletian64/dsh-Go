// Current hosts publish search and fetch separately. Older ones expose
// a combined DeepSeek switch through the web settings namespace.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart'
    show DshClient, DshRemoteException, EngineSettingsApi, HostReadyEvent, UnknownHostEvent, WebProviders;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/connection_state.dart';
import '../../state/engine_settings_state.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'field_row.dart';
import 'field_sheets.dart' show showChoiceSheet;
import 'namespace_copy.dart';
import 'schema_form.dart';

/// Provider ids the switch writes, by `web` field and position.
const webSearchProviders = {
  'searchProvider': (api: 'deepseek-search-api', messages: 'deepseek-official'),
  'fetchProvider': (api: 'deepseek-fetch-api', messages: 'http'),
};

/// The `web` edits for one switch position: a target equal to the composed
/// value clears the override instead of storing a copy of it.
List<SettingsOp> webSearchSwitchOps(SettingsNamespaceView web, {required bool api}) => [
  for (final MapEntry(:key, :value) in webSearchProviders.entries)
    if (lookupPath(web.base, [key]).$2 == (api ? value.api : value.messages))
      SettingsOp.unset([key])
    else
      SettingsOp.set([key], api ? value.api : value.messages),
];

final _webProviders = FutureProvider.autoDispose.family<WebProviders?, DshClient>((ref, client) async {
  final events = client.hostEvents.listen((event) {
    if (event is HostReadyEvent || event is UnknownHostEvent && event.event == 'web/providers-changed') {
      ref.invalidateSelf();
    }
  });
  ref.onDispose(events.cancel);
  try {
    return await client.listWebProviders();
  } on DshRemoteException catch (error) {
    if (error.code == 'gateway/method-not-found' ||
        error.code == 'gateway/not-found' ||
        error.code == 'METHOD_NOT_FOUND') {
      return null;
    }
    rethrow;
  }
});

const _search = FieldRef('web', ['searchProvider']);
const _fetch = FieldRef('web', ['fetchProvider']);

class WebSearchSettingsPage extends ConsumerWidget {
  const WebSearchSettingsPage({super.key});

  static const messagesNs = 'web-search-deepseek';
  static const apiNs = 'web-deepseek-api';
  static const webNs = 'web';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final client = ref.watch(activeConnectionProvider.select((c) => c.value?.client));
    final catalog = client == null ? null : ref.watch(_webProviders(client));
    final providers = catalog?.value;
    return EngineFormScaffold(
      title: l10n.engineSearchTitle,
      namespaces: const [messagesNs, apiNs, webNs],
      actions: (context, settings) => [
        if (client != null && settings.served(webNs) && (catalog!.hasError || providers != null))
          IconButton(
            tooltip: l10n.webRefresh,
            icon: const Icon(AppIcons.refresh),
            onPressed: () => ref.invalidate(_webProviders(client)),
          ),
      ],
      builder: (context, settings) {
        final search = settings.valueOf(_search);
        final fetch = settings.valueOf(_fetch);
        final legacy = search == null || search == 'deepseek-official';
        final api = search == 'deepseek-search-api';
        final apiFetch = fetch == 'deepseek-fetch-api';
        final customSearch = !legacy && !api;
        final customFetch = fetch != null && fetch != 'http' && !apiFetch;
        final choices = providers != null || customSearch || customFetch || catalog?.hasError == true;
        final showMessages = legacy && settings.served(messagesNs);
        final showApi = (api || apiFetch) && settings.served(apiNs);
        final notes = [
          if (catalog?.hasError == true)
            l10n.engineSettingsReadFailed
          else if (customSearch || customFetch)
            l10n.engineWebPluginKeys,
          if (!showMessages && !showApi) l10n.engineSearchBillingHint,
        ];
        SchemaFieldSpec field(String ns, String key) => SchemaFieldSpec(
          ns,
          [key],
          copy: copyOf(ns, [key]),
          keyboardType: key == 'baseURL' ? TextInputType.url : null,
        );
        return schemaFormGroups([
          if (settings.served(webNs) && choices)
            SchemaFormSection(
              footer: notes.isEmpty ? null : notes.join('\n'),
              children: [
                _ProviderRow(settings, _search, l10n.engineFieldSearchProvider, providers?.search),
                _ProviderRow(settings, _fetch, l10n.engineFieldFetchProvider, providers?.fetch),
              ],
            )
          else if (catalog?.isLoading != true && settings.served(webNs) && settings.served(apiNs))
            SchemaFormSection(
              footer: !showMessages && !showApi ? l10n.engineSearchBillingHint : null,
              children: [_ApiSwitch(settings: settings, api: api)],
            ),
          if (showMessages)
            SchemaFormSection(
              title: l10n.engineSearchDeepSeek,
              footer: l10n.engineSearchBillingHint,
              fields: [
                for (final key in ['apiKey', 'baseURL', 'maxUses']) field(messagesNs, key),
              ],
            ),
          if (showApi)
            SchemaFormSection(
              title: api ? l10n.engineSearchDeepSeek : l10n.engineFieldFetchProvider,
              footer: showMessages ? null : l10n.engineSearchBillingHint,
              fields: [field(apiNs, 'apiKey'), field(apiNs, 'baseURL'), if (api) field(apiNs, 'count')],
            ),
        ], settings: settings);
      },
    );
  }
}

class _ProviderRow extends ConsumerWidget {
  const _ProviderRow(this.settings, this.field, this.title, this.options);

  final EngineSettings settings;
  final FieldRef field;
  final String title;
  final Map<String, String>? options;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final selected = settings.valueOf(field);
    final error = settings.errorOf(field);
    final layer = settings.layerOf(field);
    final enabled = settings.canWrite(field.ns) && !settings.isSaving(field) && (options?.isNotEmpty ?? false);
    final missing = selected != null && options != null && !options!.containsKey(selected);
    return EngineFieldRow(
      title: title,
      value: options?[selected] ?? selected?.toString() ?? l10n.commonDefault,
      subtitle:
          error ??
          (layer == FieldLayer.locked
              ? lockedHint
              : missing
              ? l10n.engineWebNotRegistered
              : null),
      subtitleColor: error != null ? DshColors.of(context).danger : null,
      badge: layer == FieldLayer.user && enabled ? modifiedBadge : null,
      enabled: enabled,
      onTap: () {
        final client = ref.read(activeConnectionProvider).value?.client;
        unawaited(
          showChoiceSheet(
            context,
            title: title,
            selected: selected,
            options: [for (final option in options!.entries) (option.key, option.value)],
            onSelect: (value) {
              if (!context.mounted ||
                  client == null ||
                  !identical(client, ref.read(activeConnectionProvider).value?.client)) {
                return;
              }
              final current = ref.read(_webProviders(client));
              final available = field == _search ? current.value?.search : current.value?.fetch;
              if (current.isLoading || current.hasError || available?.containsKey(value) != true) return;
              unawaited(ref.read(engineSettingsProvider.notifier).set(field, value));
            },
          ),
        );
      },
    );
  }
}

class _ApiSwitch extends ConsumerWidget {
  const _ApiSwitch({required this.settings, required this.api});

  final EngineSettings settings;
  final bool api;

  static const _fields = [_search, _fetch];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final colors = DshColors.of(context);
    final web = settings[WebSearchSettingsPage.webNs]!;
    final saving = _fields.any(settings.isSaving);
    final error = _fields.map(settings.errorOf).nonNulls.firstOrNull;
    final enabled = settings.canWrite(WebSearchSettingsPage.webNs) && !saving;
    final layer = settings.layerOf(_fields.first);
    void toggle(bool on) {
      for (final f in _fields) {
        ref.read(engineSettingsProvider.notifier).clearError(f);
      }
      unawaited(
        ref
            .read(engineSettingsProvider.notifier)
            .write(WebSearchSettingsPage.webNs, webSearchSwitchOps(web, api: on), fields: _fields),
      );
    }

    return MergeSemantics(
      child: EngineFieldRow(
        title: l10n.engineSearchNewApi,
        subtitle: error ?? (layer == FieldLayer.locked ? lockedHint : null),
        subtitleColor: error != null ? colors.danger : null,
        badge: layer == FieldLayer.user && enabled ? modifiedBadge : null,
        enabled: enabled,
        onTap: enabled
            ? () {
                Feel.toggle(!api);
                toggle(!api);
              }
            : null,
        trailing: Switch.adaptive(value: api, onChanged: feelToggle(enabled ? toggle : null)),
      ),
    );
  }
}

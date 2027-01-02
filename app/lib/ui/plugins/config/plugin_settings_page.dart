import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show PluginBundle;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../plugins/seams/seams.dart' show SeatMode, Slots, seatInventoryProvider;
import '../../../state/plugin_config/plugin_config_state.dart';
import '../../../state/plugins_state.dart';
import '../../common/list_page_row.dart';
import '../../common/search_capsule.dart';
import '../../engine_settings/engine_settings_page.dart' show openSettingsPage;
import '../../features/feature_widgets.dart';
import '../../shell/page_frame.dart';
import '../../theme/app_icons.dart';
import '../../web/dsh_web_launcher.dart';
import '../plugin_detail_sheet.dart' show bundleConfigSeats;
import '../seats/plugin_settings_tiles.dart';
import 'plugin_config_entries.dart';

/// Settings available on this host, without entering the plugin market.
class PluginSettingsPage extends ConsumerStatefulWidget {
  const PluginSettingsPage({super.key});

  @override
  ConsumerState<PluginSettingsPage> createState() => _PluginSettingsPageState();
}

class _PluginSettingsPageState extends ConsumerState<PluginSettingsPage> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    Widget page(List<Widget> children) => AppPage.list(title: l10n.pluginConfigShortcut, children: children);
    if (ref.watch(pluginHostProvider) == null) return page(const [DshFeatureOffline()]);
    final installed = ref.watch(installedPluginsProvider);
    final source = ref.watch(pluginConfigProvider);
    final config = source.value;
    final bundles = installed.value ?? const <PluginBundle>[];
    if (installed.hasError || config?.scope.status == PluginScopeStatus.failed) {
      return page([
        FeatureMessage(
          icon: AppIcons.error,
          title: l10n.pluginConfigListFailed,
          action: (l10n.commonRetry, () => retryPluginList(ref)),
        ),
      ]);
    }
    if ((installed.isLoading && !installed.hasValue) ||
        (source.isLoading && !source.hasValue) ||
        config?.scope.status == PluginScopeStatus.pending) {
      return page(const [FeatureLoading()]);
    }

    final query = _search.text.trim().toLowerCase();
    bool matches(String text) => text.toLowerCase().contains(query);
    final rows = <Widget>[];
    final nativePackages = <String>{};
    for (final ns in pluginConfigEntries(config)) {
      final title = pluginConfigTitle(ns, bundles, state: config, l10n: l10n);
      final name = pluginConfigBundle(ns, bundles, state: config)?.name;
      if (name != null) nativePackages.add(name);
      if (!matches(title) && !matches(ns) && !matches(name ?? '')) continue;
      rows.add(
        ListPageRow(
          icon: AppIcons.configure,
          title: title,
          subtitle: pluginConfigReadOnlyNote(config, ns, l10n: l10n),
          onTap: () => unawaited(openSettingsPage(context, ns, title: title)),
        ),
      );
    }
    final inventory = ref.watch(seatInventoryProvider);
    final custom = {
      if (inventory != null)
        for (final slot in [Slots.bundleConfig, Slots.rowConfig])
          for (final occupant in inventory.occupantsFor(slot)) occupant.package,
    };
    final cards = <Widget>[];
    if (rows.isNotEmpty) cards.add(ListPageCard(children: rows));
    for (final bundle in bundles) {
      if (!custom.contains(bundle.name) || bundleGroup(bundle) == BundleGroup.hidden) continue;
      final title = bundle.title(l10n.localeName);
      if (!matches(title) && !matches(bundle.name)) continue;
      final seats = bundleConfigSeats(ref, bundle, bundleConfigRows(bundle, config));
      if (seats.isNotEmpty) cards.add(ListPageCard(title: title, children: seats));
    }
    // Some plugins expose only an item in the web client's Settings section.
    final extras = [
      for (final tile in pluginSettingsTiles(ref).whereType<PluginSettingsTile>())
        if (!(tile.item.mode == SeatMode.native && nativePackages.contains(tile.item.occupant.package)) &&
            (matches(tile.item.occupant.package) || matches(tile.item.occupant.label ?? '')))
          tile,
    ];
    if (extras.isNotEmpty) cards.add(ListPageCard(children: extras));

    final access = ref.watch(dshWebAccessProvider);
    return page([
      if (cards.isNotEmpty || query.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: SearchCapsule(
            controller: _search,
            hint: l10n.pluginConfigSearchHint,
            onChanged: (_) => setState(() {}),
            onClear: () => setState(_search.clear),
          ),
        ),
      if (source.hasError && config == null)
        FeatureMessage(
          icon: AppIcons.error,
          title: l10n.engineSettingsReadFailed,
          action: (l10n.commonRetry, () => ref.invalidate(pluginConfigProvider)),
        ),
      if (cards.isEmpty && !source.hasError)
        FeatureMessage(
          icon: AppIcons.configure,
          title: query.isEmpty ? l10n.pluginConfigNone : l10n.pluginConfigNoMatch,
          body: query.isEmpty && access is NoDshWeb ? access.reason : null,
        ),
      for (final card in cards) Padding(padding: const EdgeInsets.only(bottom: 16), child: card),
      if (access is RelayDshWeb)
        ListPageCard(
          children: [
            ListPageRow(
              icon: AppIcons.webApp,
              title: l10n.commonOpenInWeb,
              subtitle: l10n.pluginConfigRelayHint,
              onTap: () => openDshWeb(context, ref),
            ),
          ],
        ),
    ]);
  }
}

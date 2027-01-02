import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../pets/overlay_channel.dart';
import '../../state/skydive_state.dart';
import '../common/app_sheet.dart';
import '../common/discard_guard.dart';
import '../features/feature_kit.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_icons.dart';

const _slots = 2;

class PetAppShortcutsTile extends ConsumerWidget {
  const PetAppShortcutsTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final packages = ref.watch(petOverlayProvider.select((s) => s.appShortcuts));
    return SettingsTile(
      spot: Spots.petAppShortcuts,
      subtitle: context.l10n.botsPetAppShortcutsHint,
      value: Text('${packages.length}/$_slots'),
      onTap: () async {
        final selected = await showAppSheet<List<String>>(
          context,
          heightFactor: .75,
          builder: (_) => _Picker(packages),
        );
        if (selected != null && context.mounted) await ref.read(petOverlayProvider.notifier).setAppShortcuts(selected);
      },
    );
  }
}

class _Picker extends ConsumerStatefulWidget {
  const _Picker(this.initial);
  final List<String> initial;

  @override
  ConsumerState<_Picker> createState() => _PickerState();
}

class _PickerState extends ConsumerState<_Picker> {
  late final _selected = [...widget.initial];
  late final _apps = ref.read(skydiveChannelProvider).launchableApps();
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final sheet = SafeArea(
      top: false,
      child: Column(
        children: [
          SheetHeader(
            l10n.botsPetAppShortcuts,
            actions: [TextButton(onPressed: () => Navigator.pop(context, _selected), child: Text(l10n.commonSave))],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: kSheetGutter, vertical: 8),
            child: TextField(
              decoration: InputDecoration(
                hintText: l10n.skydiveInitialAppHint,
                suffixText: '${_selected.length}/$_slots',
              ),
              autocorrect: false,
              onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
            ),
          ),
          Expanded(
            child: FutureBuilder<Map<String, String>>(
              future: _apps,
              builder: (context, result) {
                if (result.hasError) {
                  return Center(child: EmptyView(icon: AppIcons.error, title: l10n.commonFailedTryAgain, compact: true));
                }
                if (!result.hasData) return const QuietSpinner();
                final apps = result.requireData;
                // Keep uninstalled choices removable. The order of taps is the order on the wheel.
                final keys = {...widget.initial, ...apps.keys}
                    .where(
                      (pkg) =>
                          pkg.toLowerCase().contains(_query) || (apps[pkg]?.toLowerCase().contains(_query) ?? false),
                    )
                    .toList();
                if (keys.isEmpty) {
                  return Center(child: EmptyView(icon: AppIcons.search, title: l10n.workshopNoMatchTitle, compact: true));
                }
                return ListView.builder(
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  itemCount: keys.length,
                  itemBuilder: (context, i) {
                    final pkg = keys[i];
                    final index = _selected.indexOf(pkg);
                    return CheckboxListTile(
                      title: Text(apps[pkg] ?? pkg),
                      subtitle: apps.containsKey(pkg) ? Text(pkg) : null,
                      secondary: index < 0 ? null : Text('${index + 1}'),
                      value: index >= 0,
                      onChanged: index < 0 && _selected.length >= _slots
                          ? null
                          : (v) => setState(() {
                              if (v == true) {
                                _selected.add(pkg);
                              } else {
                                _selected.remove(pkg);
                              }
                            }),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
    // The picks change with setState, which rebuilds the guard too.
    return DiscardGuard(
      listenable: Listenable.merge(const []),
      isDirty: () => !listEquals(_selected, widget.initial),
      child: sheet,
    );
  }
}

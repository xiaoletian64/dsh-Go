import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/update_state.dart';
import '../../update/update_config.dart';
import '../common/app_sheet.dart';
import '../common/discard_guard.dart';
import '../common/expand_reveal.dart';
import '../common/row_marks.dart';
import '../settings/settings_widgets.dart';
import '../theme/theme.dart';

String updateSourceLabel(BuildContext context, UpdateSources sources, UpdateSourcePreference preference) {
  final l10n = context.l10n;
  if (preference.id == 'official') return l10n.updateSourceOfficial;
  return preference.proxy(sources)?.label ?? l10n.updateSourceAutomatic;
}

Future<void> showUpdateSources(BuildContext context) =>
    showAppSheet<void>(context, isScrollControlled: true, builder: (_) => const _UpdateSourceSheet());

class _UpdateSourceSheet extends ConsumerStatefulWidget {
  const _UpdateSourceSheet();

  @override
  ConsumerState<_UpdateSourceSheet> createState() => _UpdateSourceSheetState();
}

class _UpdateSourceSheetState extends ConsumerState<_UpdateSourceSheet> {
  late final _initial = ref.read(appUpdateProvider).sourcePreference;
  late String _id = _initial.id;
  late final _address = TextEditingController(text: _initial.customPrefix);
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final prefix = _id == 'custom' ? normalizeUpdateProxy(_address.text) : _initial.customPrefix;
    if (_id == 'custom' && prefix == null) {
      setState(() => _error = context.l10n.updateSourceInvalid);
      return;
    }
    setState(() => _saving = true);
    final saved = await ref
        .read(appUpdateProvider.notifier)
        .setDownloadSource(UpdateSourcePreference(id: _id, customPrefix: prefix));
    if (!mounted) return;
    if (saved && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context);
    } else {
      setState(() {
        _saving = false;
        _error = saved ? null : context.l10n.commonSaveFailedRetry;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final options = {
      'auto': l10n.updateSourceAutomatic,
      'official': l10n.updateSourceOfficial,
      for (final mirror in ref.watch(updateSourcesProvider).accelerators) mirror.id: mirror.label,
      'custom': l10n.updateSourceCustom,
    };
    final custom = _id == 'custom';
    return DiscardGuard(
      listenable: _address,
      isDirty: () => _id == 'custom' && _address.text.trim() != (_initial.customPrefix ?? ''),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SheetHeader(l10n.updateSourceTitle, maxLines: null),
                SheetGroup(
                  children: [
                    for (final item in options.entries)
                      Semantics(
                        checked: item.key == _id,
                        inMutuallyExclusiveGroup: true,
                        child: SettingsTile(
                          title: item.value,
                          trailing: Padding(
                            padding: const EdgeInsets.only(right: SettingsMetrics.inset - SettingsMetrics.trailingPad),
                            child: RowCheck(visible: item.key == _id),
                          ),
                          onTap: _saving
                              ? null
                              : () => setState(() {
                                  _id = item.key;
                                  _error = null;
                                }),
                        ),
                      ),
                  ],
                ),
                ExpandReveal(
                  open: custom,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(kSheetGutter, 10, kSheetGutter, 0),
                    child: TextField(
                      controller: _address,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      enableSuggestions: false,
                      enabled: !_saving,
                      decoration: InputDecoration(
                        labelText: l10n.updateSourceAddress,
                        hintText: 'https://proxy.example/',
                        errorText: custom ? _error : null,
                        errorMaxLines: 3,
                      ),
                      onChanged: (_) {
                        if (_error != null) setState(() => _error = null);
                      },
                    ),
                  ),
                ),
                if (_error case final message? when !custom)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(kSheetGutter + 8, 8, kSheetGutter + 8, 0),
                    child: Text(message, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
                  ),
                ExpandReveal(
                  open: _id != 'auto' && _id != 'official',
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(kSheetGutter + 8, 8, kSheetGutter + 8, 0),
                    child: Text(
                      l10n.updateSourceHint,
                      style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(kSheetGutter, 16, kSheetGutter, 12),
                  child: FilledButton(onPressed: _saving ? null : _save, child: Text(l10n.commonDone)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

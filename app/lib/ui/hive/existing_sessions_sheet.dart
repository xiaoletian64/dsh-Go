import 'package:dsh_client/dsh_client.dart' show SessionSummary;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/hive_state.dart';
import '../../state/hosts_state.dart' show activeHostProvider;
import '../../state/sessions_state.dart' show sessionsProvider;
import '../common/app_sheet.dart';
import '../common/empty_view.dart';
import '../common/search_capsule.dart';
import '../common/sheet_title_bar.dart';
import '../providers/provider_widgets.dart' show SelectionTick;
import '../settings/settings_widgets.dart';
import '../shell/sessions_drawer.dart' show sessionTitle;
import '../theme/app_icons.dart';

/// A replacement watch can resume a selection only for the same room owner.
/// Without an account identity, keep it on the original live watch.
bool sameDshSessionSource(HiveSource current, HiveSource selected) {
  final watch = current.watch;
  if (watch == null || !current.direct || current.host != selected.host || current.view.id != selected.view.id) {
    return false;
  }
  return identical(watch, selected.watch) || watch.roomOwner != null && watch.roomOwner == selected.watch?.roomOwner;
}

Future<List<SessionSummary>?> showExistingDshSheet(
  BuildContext context, {
  required HiveSource source,
  required Set<String> taken,
  required int remaining,
  required bool replaceDefaults,
  String? submitLabel,
}) => showAppSheet<List<SessionSummary>>(
  context,
  heightFactor: .9,
  builder: (_) => _ExistingSessions(
    source: source,
    taken: taken,
    remaining: remaining,
    replaceDefaults: replaceDefaults,
    submitLabel: submitLabel,
  ),
);

class _ExistingSessions extends ConsumerStatefulWidget {
  const _ExistingSessions({
    required this.source,
    required this.taken,
    required this.remaining,
    required this.replaceDefaults,
    this.submitLabel,
  });

  final HiveSource source;
  final Set<String> taken;
  final int remaining;
  final bool replaceDefaults;
  final String? submitLabel;

  @override
  ConsumerState<_ExistingSessions> createState() => _ExistingSessionsState();
}

class _ExistingSessionsState extends ConsumerState<_ExistingSessions> {
  final _search = TextEditingController();
  final _selected = <String>{};

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, submit = widget.submitLabel ?? context.l10n.commonDone;
    final host = ref.watch(activeHostProvider);
    final source = ref
        .watch(hiveSourcesProvider)
        .where((device) => device.host == host && sameDshSessionSource(device, widget.source))
        .firstOrNull;
    final history = source == null ? null : ref.watch(sessionsProvider);
    final rows = <String, SessionSummary>{
      for (final row in history?.asData?.value ?? const <SessionSummary>[])
        if (!widget.taken.contains('dsh/${row.sessionId}')) 'dsh/${row.sessionId}': row,
    };
    final occupied = {
      if (source != null)
        for (final session in source.view.sessions)
          if (session.room != null) session.key,
    };
    final missing = _selected.any((key) => !rows.containsKey(key) || occupied.contains(key));
    final full = _selected.length >= widget.remaining;
    final query = _search.text.trim().toLowerCase();
    final visible = rows.entries.where((entry) {
      final row = entry.value;
      return query.isEmpty ||
          [
            sessionTitle(row),
            row.projections.nextModel?.model,
            row.cwd,
          ].any((value) => value?.toLowerCase().contains(query) == true);
    }).toList();
    final dates = MaterialLocalizations.of(context);
    final quiet = Theme.of(context).textTheme.bodySmall;
    const inset = EdgeInsets.symmetric(horizontal: SheetTitleBar.inset);
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: Column(
          children: [
            SheetTitleBar(
              l10n.hivePickExistingDsh,
              actions: [
                if (source != null)
                  TextButton(
                    key: const ValueKey('hive-existing-submit'),
                    onPressed: _selected.isEmpty || missing
                        ? null
                        : () => Navigator.of(context).pop([for (final key in _selected) rows[key]!]),
                    child: Text(_selected.isEmpty ? submit : '$submit (${_selected.length})'),
                  ),
              ],
            ),
            Expanded(
              child: CustomScrollView(
                keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                slivers: [
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: inset,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (source == null)
                            Text(l10n.pluginsOperationHostChanged)
                          else if (history!.hasError) ...[
                            Text(l10n.shellChatsLoadFailed),
                            TextButton(
                              onPressed: () => ref.invalidate(sessionsProvider),
                              child: Text(l10n.commonRetry),
                            ),
                          ] else if (history.isLoading)
                            const Padding(
                              padding: EdgeInsets.symmetric(vertical: 48),
                              child: Center(
                                child: SizedBox.square(
                                  dimension: 22,
                                  child: CircularProgressIndicator(strokeWidth: 2.2),
                                ),
                              ),
                            )
                          else ...[
                            SearchCapsule(
                              key: const ValueKey('hive-existing-search'),
                              controller: _search,
                              hint: l10n.shellSearchChats,
                              onChanged: (_) => setState(() {}),
                              onClear: () => setState(_search.clear),
                            ),
                            const SizedBox(height: 12),
                            Text(l10n.hiveExistingAbout, style: quiet),
                            if (widget.replaceDefaults) Text(l10n.hiveExistingReplaceDefaults, style: quiet),
                            if (missing) ...[
                              Text(l10n.hiveExistingUnavailable),
                              TextButton(onPressed: () => setState(_selected.clear), child: Text(l10n.commonClear)),
                            ] else if (full)
                              Text(l10n.hiveRoomSeatLimitReached(hiveMaxRoomSeats)),
                            if (visible.isEmpty)
                              Padding(
                                padding: const EdgeInsets.symmetric(vertical: 48),
                                child: EmptyView(
                                  compact: true,
                                  icon: AppIcons.search,
                                  title: rows.isEmpty ? l10n.shellNoChatsYet : l10n.shellNoMatchingChats,
                                ),
                              ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  SliverList.builder(
                    itemCount: visible.length,
                    itemBuilder: (context, i) {
                      final entry = visible[i], row = entry.value, key = entry.key;
                      final selected = _selected.contains(key), inRoom = occupied.contains(key);
                      final updated = row.updatedAt.toLocal();
                      final details = [
                        ?row.projections.nextModel?.model,
                        dates.formatShortDate(updated),
                        dates.formatTimeOfDay(TimeOfDay.fromDateTime(updated)),
                      ];
                      final onTap = inRoom || (!selected && full)
                          ? null
                          : () => setState(() => selected ? _selected.remove(key) : _selected.add(key));
                      return Semantics(
                        checked: selected,
                        enabled: onTap != null,
                        child: Opacity(
                          opacity: onTap == null ? 0.5 : 1,
                          child: SettingsTile(
                            key: ValueKey('hive-existing-${row.sessionId}'),
                            title: sessionTitle(row),
                            titleMaxLines: 1,
                            subtitle: [
                              if (inRoom) l10n.hiveExistingOccupied,
                              details.join(' · '),
                              if (row.cwd case final cwd? when cwd.isNotEmpty) cwd,
                            ].join('\n'),
                            trailing: Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: SelectionTick(checked: selected),
                            ),
                            onTap: onTap,
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

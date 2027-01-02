import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../companion/companion_reply.dart' show companionWithoutMarks;
import '../../companion/companion_state.dart' show companionPresetId, companionSessionFilterProvider;
import '../../l10n/l10n.dart';
import '../../state/app_notes.dart';
import '../../state/chat_state.dart';
import '../../state/hosts_state.dart';
import '../../state/session_modes.dart';
import '../../state/session_search.dart' show buildSearchSnippet, foldForSearch, searchTerms;
import '../common/empty_view.dart';
import '../common/list_page_row.dart';
import '../common/search_capsule.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';

/// The host search API returns a session excerpt without a message timestamp.
/// Use loaded, committed questions and replies so date filters and jump targets agree.
class TrajectorySearch extends ConsumerStatefulWidget {
  const TrajectorySearch({super.key, required this.sessionId, required this.host, this.questionsOnly = false});

  final String sessionId;
  final HostRef host;
  final bool questionsOnly;

  @override
  ConsumerState<TrajectorySearch> createState() => _TrajectorySearchState();
}

class _TrajectorySearchState extends ConsumerState<TrajectorySearch> {
  final _query = TextEditingController();
  DateTimeRange? _range;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _pickRange(List<DateTime> days) async {
    final range = _range;
    if (range != null) days.addAll([range.start, range.end]);
    days.sort();
    final selected = await showDateRangePicker(
      context: context,
      firstDate: days.first,
      lastDate: days.last,
      initialDateRange: range,
    );
    if (mounted && selected != null) setState(() => _range = selected);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    if (ref.watch(activeHostProvider) != widget.host) {
      return AppPage(title: l10n.pluginsOperationHostChanged);
    }
    final provider = chatProvider(widget.sessionId);
    final (items, more, loading) = ref.watch(provider.select((s) => (s.items, s.hasMoreHistory, s.loadingOlder)));
    final preset = ref.watch(sessionModesProvider(widget.sessionId).select((m) => m.agentPreset));
    final hideMarks =
        preset == companionPresetId ||
        ref.watch(companionSessionFilterProvider)(widget.host, widget.sessionId, agentPreset: preset);
    final terms = searchTerms(_query.text);
    final days = <DateTime>{};
    final turns = widget.questionsOnly ? ref.watch(provider.select((s) => s.turns)) : const <TurnTrace>[];
    var turnIndex = turns.length - 1;
    final matches = <({ChatItem item, String text, DateTime time, int? turn})>[];
    for (final item in items.reversed) {
      if (widget.questionsOnly && item is! UserChatItem) continue;
      final message = switch (item) {
        UserChatItem(:final text, :final time) => (withoutAppNotes(text), time),
        AssistantChatItem(:final text, time: final time?, seq: != null, streaming: false) => (
          hideMarks ? companionWithoutMarks(text) : text,
          time,
        ),
        _ => null,
      };
      if (message == null) continue;
      var (text, at) = message;
      int? turn;
      if (widget.questionsOnly && item is UserChatItem) {
        // The list and traces are both newest first here. Keep each follow-up
        // in the index, including messages that share a turn.
        while (turnIndex >= 0 && item.seq < turns[turnIndex].startSeq) {
          turnIndex--;
        }
        if (turnIndex >= 0) {
          final trace = turns[turnIndex];
          if (trace.endSeq == null || item.seq <= trace.endSeq!) turn = trace.turn;
        }
        if (text.trim().isEmpty) {
          if (item.files.isNotEmpty) {
            text = item.files.first.name ?? l10n.stateArtifactFile;
          } else if (item.images.isNotEmpty) {
            text = l10n.stateArtifactImage;
          }
        }
      }
      if (text.trim().isEmpty) continue;
      final time = at.toLocal();
      final day = DateUtils.dateOnly(time);
      days.add(day);
      if (_range case final range? when day.isBefore(range.start) || day.isAfter(range.end)) continue;
      if (terms.isNotEmpty && !terms.every(foldForSearch(text).contains)) continue;
      matches.add((item: item, text: text, time: time, turn: turn));
    }

    final material = MaterialLocalizations.of(context);
    return AppPage(
      title: widget.questionsOnly ? l10n.hubSessionQuestionIndex : l10n.hubSessionSearchLoaded,
      showLargeTitle: false,
      actions: [
        IconButton(
          tooltip: material.dateRangePickerHelpText,
          icon: const Icon(AppIcons.calendar),
          onPressed: days.isEmpty ? null : () => _pickRange(days.toList()),
        ),
      ],
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: SearchCapsule(
              controller: _query,
              hint: material.searchFieldLabel,
              onChanged: (_) => setState(() {}),
              onClear: () => setState(_query.clear),
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: Wrap(
            alignment: WrapAlignment.center,
            children: [
              if (_range case final range?)
                InputChip(
                  label: Text(
                    l10n.viewChartDateRange(material.formatShortDate(range.start), material.formatShortDate(range.end)),
                  ),
                  deleteButtonTooltipMessage: l10n.commonClear,
                  onDeleted: () => setState(() => _range = null),
                ),
              if (more)
                TextButton(
                  onPressed: loading ? null : () => ref.read(provider.notifier).loadOlder(),
                  child: Text(l10n.hubSessionLoadEarlier),
                ),
            ],
          ),
        ),
        if (matches.isEmpty)
          SliverToBoxAdapter(
            child: EmptyView(icon: AppIcons.search, title: l10n.hubSessionSearchLoadedEmpty),
          )
        else
          SliverList.builder(
            itemCount: matches.length,
            itemBuilder: (context, i) {
              final (:item, :text, :time, :turn) = matches[i];
              final role = turn != null
                  ? l10n.hubSessionTurn(turn)
                  : item is UserChatItem
                  ? l10n.viewShareQuestion
                  : l10n.commonReply;
              final when = material.formatTimeOfDay(
                TimeOfDay.fromDateTime(time),
                alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
              );
              return ListPageRow(
                title: buildSearchSnippet(text, terms, maxChars: 100),
                titleMaxLines: 3,
                subtitle: '$role · ${material.formatShortDate(time)} $when',
                chevron: false,
                onTap: () => Navigator.pop(context, item),
              );
            },
          ),
      ],
    );
  }
}

// Full companion sessions can own phone memory. Other Host conversations
// can use the stage without becoming companion sessions.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../companion/companion_state.dart';
import '../../l10n/l10n.dart';
import '../../state/draft_store.dart' show ChatDraftOwner, chatDraftOwnerProvider;
import '../../state/hosts_state.dart';
import '../chat/media/media_format.dart' show chatTitleShown;
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_icons.dart';
import 'companion_log.dart';

@immutable
class CompanionBindCandidate {
  const CompanionBindCandidate({
    required this.summary,
    required this.title,
    required this.archived,
    required this.current,
    this.hostPreset = false,
    this.workspace,
  });

  final SessionSummary summary;
  final String? title;
  final bool archived;
  final bool current;
  final bool hostPreset;
  final String? workspace;

  String get sessionId => summary.sessionId;
  DateTime get updatedAt => summary.updatedAt;

  String? get preset => summary.projections.agentPreset;

  bool accepts(SessionProjections? projection) =>
      projection != null &&
      projection.blank != true &&
      (hostPreset
          ? projection.agentPreset == preset && preset != companionPresetId
          : projection.agentPreset == companionPresetId && projection.values['dshGoCompanionPhoneOwnership'] != false);

  bool matches(String query) =>
      [title, workspace, summary.cwd, preset, sessionId].nonNulls.any((value) => value.toLowerCase().contains(query));

  String displayTitle(L10n l10n) {
    final trimmed = title?.trim();
    return trimmed == null || trimmed.isEmpty ? l10n.commonUntitledChat : chatTitleShown(trimmed);
  }
}

/// The default list is strictly for phone-memory ownership. [hostPreset]
/// only lists other top-level sessions for the ordinary DSH chat route.
Future<List<CompanionBindCandidate>> loadCompanionBindCandidates({
  required DshClient client,
  required HostRef host,
  required String? sourceKey,
  required CompanionSessions bindings,
  Set<String>? archivedIds,
  bool hostPreset = false,
  required bool Function() isCurrent,
}) async {
  await bindings.ready;
  if (!isCurrent()) return const [];
  final workspaceFuture = archivedIds == null
      ? readCompanionWorkspaces(client)
      : Future.value(WorkspaceBaseline(const [], archivedIds.toList(), const []));
  final (snapshot, rows) = await (workspaceFuture, client.listSessions()).wait;
  if (!isCurrent()) return const [];
  final archived = snapshot.archivedSessionIds.toSet();
  final workspace = {
    for (final folder in snapshot.workspaces)
      for (final id in folder.sessionIds) id: folder.title.isEmpty ? folder.path : folder.title,
  };
  final currentId = bindings.ofCharacter(host, sourceKey)?.sessionId;
  final ready = <CompanionBindCandidate>[];
  void add(SessionSummary row, SessionProjections projection) {
    final title = projection.title?.trim();
    ready.add(
      CompanionBindCandidate(
        summary: row.copyWith(projections: projection),
        title: title == null || title.isEmpty ? row.title : title,
        archived: archived.contains(row.sessionId),
        current: row.sessionId == currentId,
        hostPreset: hostPreset,
        workspace: workspace[row.sessionId],
      ),
    );
  }

  bool allowed(SessionProjections p) {
    if (hostPreset) return p.agentPreset != companionPresetId;
    return p.agentPreset == companionPresetId && p.values['dshGoCompanionPhoneOwnership'] != false;
  }

  final toProbe = <SessionSummary>[];
  for (final row in rows) {
    if (row.blank || row.isSubagent || row.parentSessionId != null) continue;
    if (bindings.isBoundToOtherCharacter(host, sourceKey, row.sessionId)) continue;
    if (hostPreset && row.sessionId == currentId) continue;
    // Seeded forks can have no parent ID. This bit applies only to phone memory.
    if (!hostPreset && row.projections.values['dshGoCompanionPhoneOwnership'] == false) continue;
    final preset = row.projections.agentPreset;
    if (preset != null && !allowed(row.projections)) continue;
    if (preset != null && (row.title?.trim().isNotEmpty ?? false)) {
      add(row, row.projections);
    } else {
      toProbe.add(row);
    }
  }

  if (toProbe.isNotEmpty) {
    var cursor = 0;
    Future<void> worker() async {
      while (cursor < toProbe.length && isCurrent()) {
        final row = toProbe[cursor++];
        try {
          final proj = await client.projections(row.sessionId);
          if (!isCurrent() || proj == null || proj.blank == true || !allowed(proj)) continue;
          add(row, proj);
        } catch (_) {
          // Skip rows whose projections cannot be read; keep other candidates.
        }
      }
    }

    final count = toProbe.length < 4 ? toProbe.length : 4;
    await Future.wait([for (var i = 0; i < count; i++) worker()]);
  }

  if (!isCurrent()) return const [];
  ready.sort((a, b) {
    if (a.current != b.current) return a.current ? -1 : 1;
    final byTime = b.updatedAt.compareTo(a.updatedAt);
    return byTime != 0 ? byTime : a.sessionId.compareTo(b.sessionId);
  });
  return ready;
}

/// Shows the companion session picker sheet and returns the selected candidate,
/// or null if dismissed.
Future<CompanionBindCandidate?> showCompanionSessionBindSheet(
  BuildContext context, {
  required String? sourceKey,
  bool hostOnly = false,
}) => showAppSheet<CompanionBindCandidate>(
  context,
  isScrollControlled: true,
  builder: (_) => CompanionSessionBindSheet(sourceKey: sourceKey, hostOnly: hostOnly),
);

class CompanionSessionBindSheet extends ConsumerStatefulWidget {
  const CompanionSessionBindSheet({super.key, required this.sourceKey, this.hostOnly = false});

  final String? sourceKey;
  final bool hostOnly;

  @override
  ConsumerState<CompanionSessionBindSheet> createState() => _CompanionSessionBindSheetState();
}

class _CompanionSessionBindSheetState extends ConsumerState<CompanionSessionBindSheet> {
  List<CompanionBindCandidate>? _candidates;
  bool _loading = true;
  bool _failed = false;
  late bool _hostPreset = widget.hostOnly;
  String _query = '';
  int _loadEpoch = 0;
  ChatDraftOwner? _owner;
  DshClient? _client;

  @override
  void initState() {
    super.initState();
    unawaited(_load(initial: true));
  }

  Future<void> _load({bool initial = false}) async {
    final epoch = ++_loadEpoch;
    final owner = ref.read(chatDraftOwnerProvider);
    final host = owner.host;
    final client = ref.read(companionRoomConnectionProvider)?.client;
    _owner = owner;
    _client = client;
    if (client == null) {
      if (initial) {
        _candidates = null;
        _loading = false;
        _failed = false;
      } else if (mounted) {
        setState(() {
          _candidates = null;
          _loading = false;
          _failed = false;
        });
      }
      return;
    }
    if (initial) {
      _loading = true;
      _failed = false;
    } else if (mounted) {
      setState(() {
        _loading = true;
        _failed = false;
      });
    }
    bool current() =>
        mounted &&
        epoch == _loadEpoch &&
        ref.read(chatDraftOwnerProvider) == owner &&
        identical(ref.read(companionRoomConnectionProvider)?.client, client);
    try {
      final items = await loadCompanionBindCandidates(
        client: client,
        host: host,
        sourceKey: widget.sourceKey,
        bindings: ref.read(companionSessionsProvider.notifier),
        hostPreset: _hostPreset,
        isCurrent: current,
      );
      if (!current()) return;
      setState(() {
        _candidates = items;
        _loading = false;
        _failed = false;
      });
    } catch (_) {
      if (!current()) return;
      setState(() {
        _candidates = null;
        _loading = false;
        _failed = true;
      });
    }
  }

  static String _formatTime(L10n l10n, DateTime at, DateTime now) {
    final local = at.toLocal();
    final today = DateTime.utc(now.year, now.month, now.day);
    final day = DateTime.utc(local.year, local.month, local.day);
    final diff = today.difference(day).inDays;
    if (diff <= 0) {
      return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
    }
    if (diff == 1) return l10n.commonYesterday;
    if (local.year == now.year) return l10n.monthDay(local);
    return '${local.year}/${local.month}/${local.day}';
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final owner = ref.watch(chatDraftOwnerProvider);
    final client = ref.watch(companionRoomConnectionProvider)?.client;
    final changed = owner != _owner || !identical(client, _client);
    if (changed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_load());
      });
    }
    final maxHeight = MediaQuery.sizeOf(context).height * 0.65;
    final now = DateTime.now();
    final items = changed || _loading
        ? null
        : _query.isEmpty
        ? _candidates
        : _candidates?.where((c) => c.matches(_query)).toList();
    final hasSwitchable = items != null && items.any((c) => !c.current);

    Widget? message, rows;
    if (client == null) {
      message = _Message(text: l10n.companionBindSessionDisconnected);
    } else if (_loading) {
      message = Padding(
        padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 20, SheetTitleBar.inset, 28),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: 12),
            Flexible(
              child: Text(
                _hostPreset ? l10n.chatMentionSearching : l10n.companionBindSessionLoading,
                style: theme.textTheme.bodyMedium?.copyWith(color: muted),
              ),
            ),
          ],
        ),
      );
    } else if (_failed) {
      message = Padding(
        padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 12, SheetTitleBar.inset, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              l10n.companionBindSessionLoadFailed,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(color: muted),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: () => unawaited(_load()), child: Text(l10n.commonRetry)),
          ],
        ),
      );
    } else if (items == null || items.isEmpty) {
      message = _Message(text: _hostPreset ? l10n.companionHostChatEmpty : l10n.companionBindSessionEmpty);
    } else {
      rows = SliverPadding(
        padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
        sliver: SliverList.builder(
          itemCount: items.length + (hasSwitchable ? 0 : 1),
          itemBuilder: (context, index) {
            if (index == items.length) return _Message(text: l10n.companionBindSessionEmpty, topPadding: 0);
            final candidate = items[index];
            return SettingsTile(
              key: ValueKey('companion-bind-candidate-${candidate.sessionId}'),
              tinted: false,
              title: candidate.displayTitle(l10n),
              subtitle: [
                ?(candidate.workspace ?? candidate.summary.cwd),
                if (candidate.hostPreset) ?candidate.preset,
                _formatTime(l10n, candidate.updatedAt, now),
                if (candidate.archived) l10n.companionBindSessionArchived,
                if (candidate.current) l10n.companionBindSessionCurrent,
              ].join(' · '),
              chevron: !candidate.current,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    key: ValueKey('companion-history-${candidate.sessionId}'),
                    tooltip: l10n.companionMenuHistory,
                    icon: const Icon(AppIcons.history, size: 20),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => _SessionHistory(client: client, owner: owner, candidate: candidate),
                      ),
                    ),
                  ),
                  if (candidate.current) const Icon(AppIcons.selected, size: 20),
                ],
              ),
              onTap: candidate.current ? null : () => Navigator.of(context).pop(candidate),
            );
          },
        ),
      );
    }

    return SafeArea(
      minimum: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: CustomScrollView(
          shrinkWrap: true,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          slivers: [
            SliverToBoxAdapter(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SheetTitleBar(widget.hostOnly ? l10n.companionHostChatOpen : l10n.companionBindSessionTitle),
                  if (!widget.hostOnly && client != null)
                    SettingsSwitchTile(
                      key: const ValueKey('companion-host-preset'),
                      title: l10n.companionHostChatTitle,
                      value: _hostPreset,
                      onChanged: (value) {
                        _hostPreset = value;
                        _query = '';
                        unawaited(_load());
                      },
                    ),
                  if (_hostPreset && client != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 8),
                      child: TextField(
                        key: const ValueKey('companion-host-search'),
                        onChanged: (text) => setState(() => _query = text.trim().toLowerCase()),
                        decoration: InputDecoration(
                          hintText: l10n.companionHostChatSearch,
                          prefixIcon: const Icon(AppIcons.search),
                        ),
                      ),
                    )
                  else if (!_hostPreset)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
                      child: Text(
                        l10n.companionBindSessionSheetHint,
                        style: theme.textTheme.bodySmall?.copyWith(color: muted),
                      ),
                    ),
                ],
              ),
            ),
            rows ?? SliverToBoxAdapter(child: message),
          ],
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({required this.text, this.topPadding = 12});

  final String text;
  final double topPadding;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(SheetTitleBar.inset, topPadding, SheetTitleBar.inset, 24),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
    );
  }
}

/// A read-only snapshot. No follow, activation, mark-as-read or room rebind.
/// Older pages keep the same cut even if the original chat receives new turns.
class _SessionHistory extends ConsumerStatefulWidget {
  const _SessionHistory({required this.client, required this.owner, required this.candidate});

  final DshClient client;
  final ChatDraftOwner owner;
  final CompanionBindCandidate candidate;

  @override
  ConsumerState<_SessionHistory> createState() => _SessionHistoryState();
}

class _SessionHistoryState extends ConsumerState<_SessionHistory> {
  final _window = HistoryWindow(turnWindow: const TurnWindow(50, 2));
  final _log = ChatTranscript();
  int? _through;
  bool _loading = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  bool _current() =>
      mounted &&
      ref.read(chatDraftOwnerProvider) == widget.owner &&
      identical(ref.read(companionRoomConnectionProvider)?.client, widget.client);

  Future<void> _load() async {
    if (_loading || !_current()) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final id = widget.candidate.sessionId;
      if (_through == null) {
        final cut = await widget.client.projections(id);
        if (!_current()) return;
        if (cut == null || !widget.candidate.accepts(cut)) {
          throw StateError('Companion session unavailable');
        }
        _through = cut.asOfSeq;
      }
      if (_through! < 0) return;
      final page = await _window.read(
        widget.client,
        id,
        throughSeq: _through!,
        beforeSeq: _log.oldestSeq,
        current: _current,
      );
      if (_current()) _log.prependHistory(page);
    } on Object {
      if (_current()) _failed = true;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final owner = ref.watch(chatDraftOwnerProvider);
    final client = ref.watch(companionRoomConnectionProvider)?.client;
    if (owner != widget.owner || !identical(client, widget.client)) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(l10n.companionHostSelectionChanged)),
      );
    }
    void close() => Navigator.of(context).pop();
    return Scaffold(
      body: Column(
        children: [
          Expanded(
            child: CompanionLog(
              entries: companionLogFromChat([
                for (final item in _log.items)
                  if (item is UserChatItem || item is AssistantChatItem) item,
              ], includeThinking: false),
              name: widget.candidate.displayTitle(l10n),
              layout: CompanionLogLayout.full,
              sessionId: widget.candidate.sessionId,
              sessionOwner: widget.owner,
              onClose: close,
              onLeave: close,
              bottomInset: MediaQuery.paddingOf(context).bottom,
              history: _log.events.length,
              loadingOlder: _loading,
              onLoadOlder: _log.hasMoreHistory && !_failed ? _load : null,
            ),
          ),
          if (_failed)
            SafeArea(
              top: false,
              child: TextButton.icon(
                onPressed: _load,
                icon: const Icon(AppIcons.refresh),
                label: Text('${l10n.stateChatHistoryFailed} · ${l10n.commonRetry}'),
              ),
            ),
        ],
      ),
    );
  }
}

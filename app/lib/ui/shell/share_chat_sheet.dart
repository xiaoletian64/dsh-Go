// Destination for regular shares and “Open with” files in the native chat.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/draft_store.dart';
import '../../state/sessions_state.dart';
import '../common/app_sheet.dart';
import '../common/capsule_chip.dart';
import '../common/list_page_row.dart';
import '../common/search_capsule.dart';
import '../common/sheet_title_bar.dart';
import '../theme/app_icons.dart';
import 'sessions_drawer.dart' show sessionTitle;

typedef ShareDestination = ({ChatDraftOwner owner, String? session, String? instruction});

/// A null result means dismissed. A destination with no session means 新对话.
Future<ShareDestination?> chooseShareChat(BuildContext context, {String? sessionHint, bool selection = false}) =>
    showAppSheet<ShareDestination>(
      context,
      heightFactor: 0.65,
      builder: (_) => _ShareChatSheet(sessionHint, selection),
    );

class _ShareChatSheet extends ConsumerStatefulWidget {
  const _ShareChatSheet(this.sessionHint, this.selection);
  final String? sessionHint;
  final bool selection;

  @override
  ConsumerState<_ShareChatSheet> createState() => _ShareChatSheetState();
}

class _ShareChatSheetState extends ConsumerState<_ShareChatSheet> {
  late final _search = TextEditingController(text: widget.sessionHint);
  String? _instruction;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Widget _selectionActions(L10n l10n) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: SheetTitleBar.inset),
    child: Wrap(
      spacing: 8,
      children: [
        for (final (label, instruction) in [
          (l10n.shellSelectionOriginal, null),
          (l10n.chatTranslate, l10n.shellSelectionTranslatePrompt),
          (MaterialLocalizations.of(context).searchFieldLabel, l10n.shellSelectionSearchPrompt),
        ])
          CapsuleChoiceChip(
            label: label,
            selected: _instruction == instruction,
            onSelected: () => setState(() => _instruction = instruction),
          ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final owner = ref.watch(chatDraftOwnerProvider);
    final current = ref.watch(currentSessionProvider);
    // The drawer's list already excludes archived chats, subagents and companions.
    final sessions = ref.watch(sessionsProvider);
    final list = sessions.asData?.value ?? const [];
    final query = _search.text.trim().toLowerCase();
    final byId = _search.text == widget.sessionHint;
    final other = list.where((s) {
      if (query.isEmpty) return s.sessionId != current;
      if (byId) return s.sessionId == widget.sessionHint;
      return sessionTitle(s).toLowerCase().contains(query) || s.sessionId.toLowerCase().contains(query);
    }).toList();
    final shortcuts = query.isNotEmpty ? 0 : (current == null ? 1 : 2);
    void choose(String? session) => Navigator.pop(context, (owner: owner, session: session, instruction: _instruction));

    return Column(
      children: [
        SheetTitleBar(l10n.shellChooseShareChatTitle, maxLines: 2),
        if (list.length >= 5 || _search.text.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 8),
            child: SearchCapsule(
              controller: _search,
              hint: MaterialLocalizations.of(context).searchFieldLabel,
              onChanged: (_) => setState(() {}),
              onClear: () => setState(_search.clear),
            ),
          ),
        if (sessions.isLoading) const LinearProgressIndicator(),
        if (query.isNotEmpty && other.isEmpty && !sessions.isLoading)
          Expanded(child: Center(child: Text(l10n.botsNoResults)))
        else
          Expanded(
            child: ListView.builder(
              itemCount: other.length + shortcuts + (widget.selection ? 1 : 0),
              itemBuilder: (context, index) {
                if (widget.selection) {
                  if (index == 0) return _selectionActions(l10n);
                  index--;
                }
                if (index == 0 && shortcuts > 0) {
                  return ListPageRow(icon: AppIcons.newChat, title: l10n.commonNewChat, onTap: () => choose(null));
                }
                if (index == 1 && shortcuts == 2) {
                  return ListPageRow(
                    icon: AppIcons.chat,
                    title: l10n.featuresCurrentChat,
                    onTap: () => choose(current),
                  );
                }
                final session = other[index - shortcuts];
                return ListPageRow(
                  icon: AppIcons.chat,
                  title: sessionTitle(session),
                  titleMaxLines: 2,
                  onTap: () => choose(session.sessionId),
                );
              },
            ),
          ),
      ],
    );
  }
}

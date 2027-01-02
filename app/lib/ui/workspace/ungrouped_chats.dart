import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/agent_backend_state.dart';
import '../../state/drawer_view_state.dart';
import '../../state/sessions_state.dart';
import '../common/empty_view.dart';
import '../common/list_page_row.dart';
import '../common/search_capsule.dart';
import '../common/sheet_title_bar.dart';
import '../shell/sessions_drawer.dart' show sessionTitle;
import '../theme/app_icons.dart';

/// Open a chat without changing where the next new chat will be created.
class UngroupedChats extends ConsumerStatefulWidget {
  const UngroupedChats({super.key, required this.onChatShown});

  final VoidCallback onChatShown;

  @override
  ConsumerState<UngroupedChats> createState() => _UngroupedChatsState();
}

class _UngroupedChatsState extends ConsumerState<UngroupedChats> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final rows = ref.watch(ungroupedChatsProvider);
    final query = _search.text.trim().toLowerCase();
    bool matches(String? value) => value?.toLowerCase().contains(query) ?? false;
    final chats = [
      if (ref.watch(activeAgentBackendProvider) == null)
        for (final row in rows)
          if (query.isEmpty || matches(sessionTitle(row)) || matches(row.cwd) || matches(row.sessionId)) row,
    ];
    return SafeArea(
      top: false,
      minimum: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.8,
        child: CustomScrollView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          slivers: [
            SliverToBoxAdapter(child: SheetTitleBar(l10n.remoteWorkspaceUngrouped)),
            if (rows.length >= 5 || _search.text.isNotEmpty)
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
                sliver: SliverToBoxAdapter(
                  child: SearchCapsule(
                    controller: _search,
                    hint: MaterialLocalizations.of(context).searchFieldLabel,
                    onChanged: (_) => setState(() {}),
                    onClear: () => setState(_search.clear),
                  ),
                ),
              ),
            if (chats.isEmpty)
              SliverToBoxAdapter(
                child: EmptyView(icon: AppIcons.noResults, title: l10n.botsNoResults, compact: true),
              ),
            SliverList.builder(
              itemCount: chats.length,
              itemBuilder: (context, index) {
                final row = chats[index];
                return ListPageRow(
                  icon: AppIcons.conversations,
                  title: sessionTitle(row),
                  subtitle: [row.sessionId, ?row.cwd].join(' · '),
                  onTap: () {
                    ref.read(currentSessionProvider.notifier).select(row.sessionId);
                    Navigator.of(context).pop();
                    widget.onChatShown();
                  },
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/agent_backend_state.dart';
import '../../../state/agent_live_state.dart';
import '../../../state/remote_attention_state.dart';
import '../../../state/remote_web_state.dart';
import '../../../state/sessions_state.dart';
import '../../common/app_sheet.dart' show SheetGroup;
import '../../common/brief_notice.dart';
import '../../common/empty_view.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../page_frame.dart';
import 'drawer_actions.dart' show copySessionId;

bool _current(WidgetRef ref, RemoteHostSession session) =>
    identical(liveRemoteSession(ref.read(remoteAttentionConnectionProvider), RemoteAttentionInbox.capability), session);

typedef _InboxTarget = ({RemoteAttentionItem item, AgentLiveSession? agent});

class RemoteAttentionRow extends ConsumerWidget {
  const RemoteAttentionRow({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(remoteAttentionSessionProvider);
    if (session == null) return const SizedBox.shrink();
    final l = context.l10n;
    final data = ref.watch(remoteAttentionItemsProvider(session));
    final items = data.asData?.value;
    final waiting = items?.where((item) => item.waiting).length ?? 0;
    final theme = Theme.of(context);
    final quiet = AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: DshColors.of(context).textTertiary));
    Future<void> open() async {
      final target = await Navigator.of(context).push<_InboxTarget>(MaterialPageRoute(builder: (_) => _Inbox(session)));
      if (target == null || !context.mounted || !_current(ref, session)) return;
      if (target.agent case final agent?) {
        unawaited(ref.read(agentBackendChoiceProvider.notifier).select(agent.backendId));
        final summary = AgentSessionSummary(
          id: agent.sessionId,
          cwd: agent.cwd,
          title: agent.title ?? target.item.title,
          model: agent.model,
        );
        unawaited(ref.read(agentChatProvider.notifier).resume(summary, attachOnly: true));
      } else {
        // Selecting the focused DSH chat won't fire the shell's usual
        // on-change listener when an external engine is open.
        if (ref.read(activeAgentBackendProvider) != null) {
          unawaited(ref.read(agentBackendChoiceProvider.notifier).select(null));
        }
        ref.read(currentSessionProvider.notifier).select(target.item.sessionId);
      }
      onClose();
    }

    return Semantics(
      button: true,
      child: InkWell(
        customBorder: Squircle.border(AppShape.md),
        splashFactory: rowSplash(context),
        onTap: feelTap(() => unawaited(open())),
        child: SizedBox(
          height: 44,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              spacing: 10,
              children: [
                Icon(AppIcons.mail, size: 20, color: theme.colorScheme.onSurfaceVariant),
                Expanded(
                  child: Text(
                    l.remoteAttentionTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, height: 1.4, fontWeight: FontWeight.w500),
                  ),
                ),
                if (waiting > 0)
                  Badge(label: Text('${l.remoteAttentionPending} $waiting'))
                else if (data.hasError)
                  Icon(AppIcons.warning, size: 18, color: DshColors.of(context).warning)
                else if (items != null && items.isNotEmpty)
                  Text('${items.length}', style: quiet),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Inbox extends ConsumerWidget {
  const _Inbox(this.session);

  final RemoteHostSession session;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    if (ref.watch(remoteAttentionSessionProvider) != session) {
      return AppPage.list(
        title: l.remoteAttentionTitle,
        children: [EmptyView(icon: AppIcons.offline, title: l.remoteAttentionChanged)],
      );
    }
    final provider = remoteAttentionItemsProvider(session);
    final data = ref.watch(provider);
    final unread = data.asData?.value.where((item) => item.unread).toList();
    return AppPage.list(
      title: l.remoteAttentionTitle,
      actions: [
        if (unread != null && unread.length > 1)
          GlassIconButton(
            icon: AppIcons.markAllRead,
            tooltip: l.remoteForumMarkAllRead,
            onPressed: () => _read(context, ref, unread),
          ),
      ],
      children: data.when(
        loading: () => [
          const Padding(
            padding: EdgeInsets.only(top: 48),
            child: Center(child: SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))),
          ),
        ],
        error: (_, _) => [
          EmptyView(
            icon: AppIcons.offline,
            title: l.commonFailedTryAgain,
            actionLabel: l.commonRetry,
            onAction: () => ref.invalidate(provider),
          ),
        ],
        data: (items) => [
          if (items.isEmpty)
            EmptyView(icon: AppIcons.mail, title: l.remoteAttentionEmpty)
          else
            SheetGroup(children: [for (final item in items) _tile(context, ref, item)]),
        ],
      ),
    );
  }

  Future<void> _read(BuildContext context, WidgetRef ref, List<RemoteAttentionItem> items) async {
    if (!_current(ref, session)) return;
    try {
      await session.markAttentionResultsRead(items);
    } on Object {
      if (context.mounted && _current(ref, session)) showBriefNotice(context, context.l10n.commonFailedTryAgain);
    }
  }

  // Remote prefixes its IDs with the adapter. The agent Host supplies the
  // actual start directory; an inbox workspace label is only a display name.
  AgentLiveSession? _liveAgent(WidgetRef ref, RemoteAttentionItem item) {
    if (item.mode != 'agent') return null;
    final prefix = switch (item.backend) {
      'codex' => 'codex',
      'acp' => item.adapter,
      _ => null,
    };
    if (prefix == null) return null;
    final backend = item.backend == 'acp' ? 'acp:$prefix' : prefix;
    final live = ref.watch(agentLiveProvider).asData?.value;
    return live?.where((s) => s.backendId == backend && '$prefix:${s.sessionId}' == item.sessionId).firstOrNull;
  }

  Widget _tile(BuildContext context, WidgetRef ref, RemoteAttentionItem item) {
    final l = context.l10n;
    final (status, icon) = switch (item.status) {
      AttentionStatus.question => (l.activityWaitingAnswer, AppIcons.question),
      AttentionStatus.approval => (l.activityWaitingApproval, AppIcons.toConfirm),
      AttentionStatus.running => (l.commonRunning, AppIcons.running),
      AttentionStatus.failedUnread => (l.commonFailed, AppIcons.error),
      AttentionStatus.completedUnread => (l.commonCompleted, AppIcons.completed),
    };
    final backend = switch (item.backend) {
      'harness' => 'DSH',
      'codex' => 'Codex',
      'acp' => item.adapter ?? 'ACP',
      'ds-bot' => 'DS Bot',
      _ => item.backend,
    };
    final agent = _liveAgent(ref, item);
    final canOpen = agent != null || item.isDshChat && session.hasDsh;
    final info = [status, backend, if (item.workspace?.isNotEmpty ?? false) item.workspace].join(' · ');
    return ListTile(
      key: ValueKey(item.id),
      contentPadding: const EdgeInsetsDirectional.only(start: 16, end: 8),
      horizontalTitleGap: 12,
      minLeadingWidth: 20,
      leading: Icon(icon, size: 20),
      title: Text(item.title.isEmpty ? l.commonUntitledChat : item.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(info),
          if (item.summary case final summary? when summary.isNotEmpty)
            Text(summary, maxLines: 3, overflow: TextOverflow.ellipsis),
        ],
      ),
      onTap: canOpen
          ? () {
              if (_current(ref, session)) Navigator.pop(context, (item: item, agent: agent));
            }
          : null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (item.unread)
            IconButton(
              icon: const Icon(AppIcons.done),
              tooltip: l.remoteAttentionRead,
              onPressed: () => _read(context, ref, [item]),
            ),
          if (!canOpen || agent != null)
            IconButton(
              icon: const Icon(AppIcons.copy),
              tooltip: l.shellCopySessionId,
              onPressed: () {
                if (_current(ref, session)) unawaited(copySessionId(context, item.sessionId));
              },
            ),
          if (canOpen) const Icon(AppIcons.disclosure),
        ],
      ),
    );
  }
}

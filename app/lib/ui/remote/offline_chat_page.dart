import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../remote/session_backup/backup_store.dart';
import '../common/empty_view.dart';
import '../common/search_capsule.dart';
import '../features/feature_kit.dart' show QuietSpinner;
import '../settings/settings_widgets.dart' show SettingsLineIcon, SettingsMetrics, settingsTitleStyle;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

String _when(BuildContext context, DateTime time) {
  final local = time.toLocal();
  final labels = MaterialLocalizations.of(context);
  return '${labels.formatShortDate(local)} ${labels.formatTimeOfDay(TimeOfDay.fromDateTime(local))}';
}

class OfflineChatRow extends StatelessWidget {
  const OfflineChatRow({
    super.key,
    required this.chat,
    required this.store,
    required this.busy,
    required this.onUpdate,
    required this.onDelete,
  });

  final OfflineChat chat;
  final SessionBackupStore store;
  final bool busy;
  final VoidCallback? onUpdate;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return BackupRow(
      icon: AppIcons.offline,
      title: chat.title,
      subtitle: '${chat.hostName} · ${_when(context, chat.savedAt)} · ${l10n.viewShareMessageCount(chat.count)}',
      onTap: busy
          ? null
          : () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => _OfflineChatPage(chat: chat, store: store),
              ),
            ),
      trailing: [
        if (onUpdate != null)
          IconButton(
            tooltip: l10n.commonUpdate,
            icon: const Icon(AppIcons.refresh, size: 20),
            onPressed: busy ? null : onUpdate,
          ),
        IconButton(
          tooltip: l10n.commonDelete,
          icon: const Icon(AppIcons.delete, size: 20),
          onPressed: busy ? null : onDelete,
        ),
      ],
    );
  }
}

/// A saved chat: what it is, where it came from (selectable: it may hold a chat ID to look
/// up on the host), and its own keys at the right.
class BackupRow extends StatelessWidget {
  const BackupRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.trailing,
    this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final List<Widget> trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), colors = DshColors.of(context);
    return InkWell(
      onTap: onTap,
      splashFactory: rowSplash(context),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: SettingsMetrics.rowHeightTwoLine),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(SettingsMetrics.inset, 8, 4, 8),
          child: Row(
            children: [
              SettingsLineIcon(icon),
              const SizedBox(width: SettingsMetrics.iconGap),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: settingsTitleStyle(context)),
                    const SizedBox(height: 1),
                    SelectableText(
                      subtitle,
                      onTap: onTap,
                      style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              IconButtonTheme(
                data: IconButtonThemeData(style: IconButton.styleFrom(foregroundColor: colors.textTertiary)),
                child: Row(mainAxisSize: MainAxisSize.min, children: trailing),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _OfflineChatPage extends StatefulWidget {
  const _OfflineChatPage({required this.chat, required this.store});
  final OfflineChat chat;
  final SessionBackupStore store;

  @override
  State<_OfflineChatPage> createState() => _OfflineChatPageState();
}

class _OfflineChatPageState extends State<_OfflineChatPage> {
  late final _messages = widget.store.readOffline(widget.chat);
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final chat = widget.chat;
    return FutureBuilder(
      future: _messages,
      builder: (context, snapshot) {
        final messages = snapshot.data;
        final matches = _query.isEmpty
            ? messages
            : messages?.where((m) => m.text.toLowerCase().contains(_query)).toList();
        return AppPage(
          title: chat.title,
          subtitle: Text('${l10n.backupOfflineTitle} · ${chat.hostName} · ${_when(context, chat.savedAt)}'),
          slivers: [
            if (snapshot.connectionState != ConnectionState.done)
              const SliverToBoxAdapter(child: QuietSpinner())
            else if (matches == null)
              SliverToBoxAdapter(
                child: EmptyView(
                  icon: AppIcons.error,
                  title: l10n.backupOfflineFailed,
                  padding: const EdgeInsets.fromLTRB(32, 40, 32, 24),
                ),
              )
            else ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: SearchCapsule(
                    controller: _search,
                    hint: l10n.backupOfflineSearch,
                    onChanged: (text) => setState(() => _query = text.trim().toLowerCase()),
                    onClear: () => setState(() {
                      _search.clear();
                      _query = '';
                    }),
                  ),
                ),
              ),
              if (matches.isEmpty)
                SliverToBoxAdapter(
                  child: EmptyView(
                    icon: AppIcons.noResults,
                    title: l10n.backupOfflineNoMatch,
                    padding: const EdgeInsets.fromLTRB(32, 40, 32, 24),
                  ),
                ),
              SliverList.builder(
                itemCount: matches.length,
                itemBuilder: (context, i) {
                  final message = matches[i];
                  final who = message.user ? l10n.viewShareYou : l10n.backupOfflineAssistant;
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(24, 20, 24, 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '$who · ${_when(context, message.time)}',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: message.user ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 6),
                        // No Markdown loaders or active-host actions in an offline copy.
                        SelectableText(message.text, style: theme.textTheme.bodyLarge),
                      ],
                    ),
                  );
                },
              ),
            ],
          ],
        );
      },
    );
  }
}

// 快速回复: add, change and remove the lines that sit above the composer in
// every tavern chat (tap sends one, long-press puts it in the box to edit).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../tavern/tavern_quick_replies.dart';
import '../features/feature_kit.dart';
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'tavern_text_sheet.dart';

class TavernQuickRepliesPage extends ConsumerWidget {
  const TavernQuickRepliesPage({super.key});

  static Route<void> route() => MaterialPageRoute<void>(builder: (_) => const TavernQuickRepliesPage());

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final replies = ref.watch(tavernQuickRepliesProvider);
    final store = ref.read(tavernQuickRepliesProvider.notifier);
    Future<void> add() async {
      final text = await _editReply(context, '');
      if (text != null) await store.add(text);
    }

    return AppPage.list(
      title: l10n.tavernQuickReplies,
      children: [
        if (replies.isEmpty)
          EmptyView(
            icon: AppIcons.reply,
            title: l10n.tavernQuickRepliesEmpty,
            message: l10n.tavernQuickRepliesNote,
            actionLabel: l10n.tavernQuickReplyAdd,
            onAction: () => unawaited(add()),
          )
        else
          SettingsSection(
            footer: Text(l10n.tavernQuickRepliesNote),
            children: [
              for (final (i, reply) in replies.indexed)
                SettingsTile(
                  key: ValueKey('tavern-qr-row-$i'),
                  title: reply,
                  trailing: IconButton(
                    key: ValueKey('tavern-qr-delete-$i'),
                    tooltip: l10n.commonDelete,
                    icon: Icon(AppIcons.delete, size: 18, color: DshColors.of(context).textTertiary),
                    onPressed: () {
                      Feel.thud();
                      unawaited(store.removeAt(i));
                    },
                  ),
                  onTap: () async {
                    final text = await _editReply(context, reply);
                    if (text != null) await store.replaceAt(i, text);
                  },
                ),
              SettingsTile(
                key: const ValueKey('tavern-qr-add'),
                icon: AppIcons.add,
                tinted: false,
                title: l10n.tavernQuickReplyAdd,
                chevron: false,
                onTap: () => unawaited(add()),
              ),
            ],
          ),
      ],
    );
  }
}

/// The line as written, or null when cancelled or left blank.
Future<String?> _editReply(BuildContext context, String initial) {
  final l10n = context.l10n;
  return askTavernText(
    context,
    title: initial.isEmpty ? l10n.tavernQuickReplyAdd : l10n.commonEdit,
    action: l10n.commonSave,
    hint: l10n.tavernQuickReplyHint,
    fieldKey: const ValueKey('tavern-qr-field'),
    actionKey: const ValueKey('tavern-qr-save'),
    initial: initial,
    maxLines: 4,
  );
}

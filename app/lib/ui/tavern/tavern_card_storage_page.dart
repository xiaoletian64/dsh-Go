// A shelf-independent way to find and remove an oversized or unreadable card.
import 'dart:async';
import 'dart:io';

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/attachments.dart' show formatBytes;
import '../../tavern/tavern_provider.dart';
import '../../tavern/tavern_storage.dart';
import '../common/brief_notice.dart';
import '../features/feature_kit.dart';
import '../files/workspace_browser.dart' show WorkspaceCardSliver;
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import 'tavern_backup.dart';
import 'tavern_widgets.dart';

final _cards = FutureProvider.autoDispose<List<TavernCardStorage>>(
  (ref) => ref.watch(tavernProvider).characterStorage(),
  retry: (_, _) => null,
);

class TavernCardStoragePage extends ConsumerWidget {
  const TavernCardStoragePage({super.key});

  static Route<void> route() => MaterialPageRoute<void>(builder: (_) => const TavernCardStoragePage());

  Future<void> _remove(BuildContext context, WidgetRef ref, TavernCharacter card) async {
    final l10n = context.l10n;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      if (await deleteTavernCharacter(context, ref, card) && context.mounted) {
        ref.invalidate(_cards);
        ref.invalidate(tavernStorageProvider);
      }
    } on FileSystemException {
      messenger?.showSnackBar(SnackBar(content: Text(l10n.tavernCardStorageFileFailed)));
    } on Object catch (error) {
      messenger?.showBriefNotice(
        error is TavernGroupException && error.code == TavernGroupError.hostInUse
            ? l10n.tavernGroupErrorHostInUse
            : l10n.commonFailedTryAgain,
      );
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final rows = ref.watch(_cards);
    final cards = rows.value;
    return AppPage(
      title: l10n.tavernCardStorage,
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.tavernCardStorageHint),
          Wrap(
            children: [
              TextButton.icon(
                icon: const Icon(AppIcons.archive),
                label: Text(l10n.tavernBackup),
                onPressed: () => unawaited(backupTavern(context, ref)),
              ),
              TextButton.icon(
                icon: const Icon(AppIcons.history),
                label: Text(l10n.tavernRestore),
                onPressed: () => unawaited(restoreTavern(context, ref)),
              ),
            ],
          ),
        ],
      ),
      slivers: [
        if (cards == null && rows.hasError)
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyView(
              title: l10n.tavernOpenFailed,
              actionLabel: l10n.commonRetry,
              onAction: () => ref.invalidate(_cards),
            ),
          )
        else if (cards == null)
          const SliverToBoxAdapter(child: QuietSpinner())
        else if (cards.isEmpty)
          SliverFillRemaining(hasScrollBody: false, child: EmptyView(title: l10n.tavernEmptyTitle))
        else
          WorkspaceCardSliver(
            count: cards.length,
            itemBuilder: (_, index) {
              final (:character, :bytes) = cards[index];
              return SettingsTile(
                title: character.name,
                titleMaxLines: 2,
                subtitle: character.id == character.name ? null : character.id,
                value: Text(formatBytes(bytes)),
                trailing: IconButton(
                  key: ValueKey('tavern-remove-card-${character.id}'),
                  icon: const Icon(AppIcons.delete),
                  tooltip: l10n.tavernDeleteCharacter,
                  onPressed: () => unawaited(_remove(context, ref, character)),
                ),
              );
            },
          ),
      ],
    );
  }
}

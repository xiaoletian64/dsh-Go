import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/plugins/market_bookmarks.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_icons.dart';
import '../workspace/text_prompt.dart';

class MarketBookmarkButton extends ConsumerWidget {
  const MarketBookmarkButton({super.key, required this.package});

  final String package;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final saved = ref.watch(marketBookmarksProvider).value?.containsKey(package) ?? false;
    return SheetIconButton(
      icon: saved ? AppIcons.bookmarkActive : AppIcons.bookmark,
      tooltip: context.l10n.marketBookmarks,
      onPressed: () => unawaited(_choose(context, ref)),
    );
  }

  Future<void> _choose(BuildContext context, WidgetRef ref) async {
    final l10n = context.l10n;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final saved = await ref.read(marketBookmarksProvider.future);
      if (!context.mounted) return;
      final current = saved[package];
      final choice = await showAppSheet<({String? folder})>(
        context,
        builder: (sheet) => SafeArea(
          top: false,
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            children: [
              SheetHeader(l10n.marketBookmarks),
              for (final folder in {'', ...saved.values})
                SettingsTile(
                  title: folder.isEmpty ? l10n.marketBookmarkDefault : folder,
                  icon: AppIcons.folder,
                  trailing: current == folder ? const Icon(AppIcons.done) : null,
                  chevron: false,
                  onTap: () => Navigator.pop(sheet, (folder: folder)),
                ),
              SettingsTile(
                title: l10n.marketBookmarkNew,
                icon: AppIcons.newFolder,
                onTap: () async {
                  final name = await showTextPrompt(
                    sheet,
                    title: l10n.marketBookmarkNew,
                    hint: l10n.commonName,
                    validate: (text) => text.isEmpty ? l10n.featuresNameRequired : null,
                  );
                  if (sheet.mounted && name != null) Navigator.pop(sheet, (folder: name));
                },
              ),
              if (current != null)
                SettingsTile(
                  title: l10n.marketBookmarkRemove,
                  icon: AppIcons.bookmark,
                  chevron: false,
                  onTap: () => Navigator.pop(sheet, (folder: null)),
                ),
            ],
          ),
        ),
      );
      if (choice == null || choice.folder == current || !context.mounted) return;
      await ref.read(marketBookmarksProvider.notifier).put(package, choice.folder);
    } catch (_) {
      if (context.mounted) messenger?.showBriefNotice(l10n.commonSaveFailedRetry);
    }
  }
}

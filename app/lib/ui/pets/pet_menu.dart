// The pet's long-press menu shares the message menu sheet.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../pets/pet_pack.dart';
import '../../pets/pet_prefs.dart';
import '../../pets/pet_signals.dart';
import '../../state/agent_backend_state.dart' show activeAgentBackendProvider;
import '../../state/hosts_state.dart' show activeHostProvider;
import '../../state/sessions_state.dart' show currentSessionProvider;
import '../chat/widgets/message_menu.dart' show MenuItem, MenuSheet;
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../plugins/native/chat_plugins_sheet.dart';
import '../theme/app_icons.dart';
import 'pet_picker.dart';
import 'pet_settings_page.dart';

/// What the menu offers, in its order.
enum PetMenuAction {
  swap,
  hide,
  plugins,
  settings;

  String get label => switch (this) {
    swap => appL10n.botsPetChange,
    hide => appL10n.botsPetHideHour,
    plugins => appL10n.plugslotsChatEntry,
    settings => appL10n.botsPetSettings,
  };

  IconData get icon => switch (this) {
    swap => AppIcons.swap,
    hide => AppIcons.hideSecret,
    plugins => AppIcons.plugin,
    settings => AppIcons.settings,
  };
}

/// How long 「藏起来」 lasts.
const petHideFor = Duration(hours: 1);

Future<void> showPetMenu(BuildContext context, {required PetPack pack}) async {
  final container = ProviderScope.containerOf(context);
  final session = container.read(currentSessionProvider);
  final host = container.read(activeHostProvider);
  final action = await showAppSheet<PetMenuAction>(
    context,
    isScrollControlled: true,
    builder: (sheet) => Consumer(
      builder: (context, ref, _) {
        final plugins =
            session != null &&
            ref.watch(activeHostProvider) == host &&
            ref.watch(currentSessionProvider) == session &&
            ref.watch(activeAgentBackendProvider) == null &&
            ref.watch(chatPluginsHaveContentProvider(session));
        MenuItem item(PetMenuAction action) =>
            MenuItem(icon: action.icon, label: action.label, onTap: () => Navigator.pop(sheet, action));
        return MenuSheet(
          preview: _MenuPreview(pack: pack),
          groups: [
            [item(PetMenuAction.swap), item(PetMenuAction.hide)],
            [if (plugins) item(PetMenuAction.plugins), item(PetMenuAction.settings)],
          ],
        );
      },
    ),
  );
  if (action == null || !context.mounted) return;
  switch (action) {
    case PetMenuAction.swap:
      await showAppSheet<void>(
        context,
        isScrollControlled: true,
        builder: (sheet) => SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar(context.l10n.botsPetChange),
              // Brought pets add rows: past the sheet's height the grid
              // scrolls under the title instead of pushing 不显示 off.
              Flexible(
                child: SingleChildScrollView(
                  child: PetPicker(
                    padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 8, SheetTitleBar.inset, 24),
                    onPicked: (_) => Navigator.pop(sheet),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    case PetMenuAction.hide:
      final now = container.read(petClockProvider)();
      unawaited(container.read(petPrefsProvider.notifier).hideUntil(now.add(petHideFor)));
    case PetMenuAction.plugins:
      // A host or session switch can finish while the menu is closing.
      if (session != null &&
          container.read(activeHostProvider) == host &&
          container.read(currentSessionProvider) == session &&
          container.read(activeAgentBackendProvider) == null) {
        await showChatPluginsSheet(context, sessionId: session);
      }
    case PetMenuAction.settings:
      await PetSettingsPage.open(context);
  }
}

class _MenuPreview extends StatelessWidget {
  const _MenuPreview({required this.pack});

  final PetPack pack;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        SizedBox.square(dimension: 56, child: PetPreview(pack: pack, side: 56)),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            pack.name,
            style: theme.textTheme.titleMedium?.copyWith(color: theme.colorScheme.onSurface),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

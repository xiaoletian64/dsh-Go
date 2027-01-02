import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/platform.dart';
import '../../desktop/ui/desktop_layout_state.dart';
import '../../l10n/l10n.dart';
import '../../state/agent_backend_state.dart';
import '../../state/agents_state.dart' show selectConversation;
import '../../state/hive_state.dart';
import '../../state/hosts_state.dart';
import '../../state/sessions_state.dart';
import 'hive_key.dart' show hiveConversationRoute;

/// Shows the conversation [cell] works in, or a new one with it when it has none: its Host
/// becomes the App's, its agent the chat's. It is laid over the page it was asked from
/// ([from], as that page is called), which stays as it was to come back to; a computer's
/// window shows it in its own part.
Future<void> openHiveSession(
  WidgetRef ref,
  NavigatorState navigator,
  HiveModel model,
  HiveCell cell, {
  required String from,
}) async {
  final session = cell.session, host = model.devices[cell.device];
  if (cell.agent == 'dsh-desktop') {
    final context = ref.context;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(context.l10n.hiveDesktopChat)));
    return;
  }
  if (!host.direct) return;
  if (ref.read(activeHostProvider) != host.host) ref.read(activeHostProvider.notifier).select(host.host);
  final choice = ref.read(agentBackendChoiceProvider.notifier);
  final dsh = cell.agent == 'dsh';
  final current = ref.read(currentSessionProvider.notifier);
  final revision = current.selectionRevision;
  final selecting = choice.select(dsh ? null : cell.agent, temporary: true);
  final choiceRevision = choice.selectionRevision;
  void leave() => choice.endVisit(choiceRevision);
  await selecting;
  if (!ref.context.mounted ||
      ref.read(activeHostProvider) != host.host ||
      current.selectionRevision != revision ||
      choice.selectionRevision != choiceRevision ||
      !navigator.mounted) {
    leave();
    return;
  }
  void show() {
    if (isDesktop) {
      final container = ProviderScope.containerOf(ref.context, listen: false);
      navigator.popUntil((route) => route.isFirst);
      container.read(desktopSectionProvider.notifier).show(DesktopSection.chat);
      late final ProviderSubscription<DesktopSection> visit;
      visit = container.listen(desktopSectionProvider, (_, section) {
        if (section == DesktopSection.chat) return;
        visit.close();
        leave();
      });
    } else {
      final route = hiveConversationRoute(from);
      unawaited(navigator.push(route));
      unawaited(route.completed.whenComplete(leave));
    }
  }

  if (session == null) {
    if (dsh) {
      ref.read(currentSessionProvider.notifier).select(null);
    } else {
      unawaited(ref.read(agentChatProvider.notifier).newChat());
    }
    show();
    return;
  }
  final id = session.substring(session.indexOf('/') + 1);
  final summary = host.view.sessions.where((each) => each.key == session).firstOrNull;
  if (dsh) {
    selectConversation(ref, id);
  } else {
    unawaited(
      ref
          .read(agentChatProvider.notifier)
          .resume(AgentSessionSummary(id: id, title: summary?.title ?? '', cwd: summary?.cwd ?? '')),
    );
  }
  show();
}

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../plugins/native/native_model.dart';
import '../../../state/chat_state.dart';
import '../../../state/connection_state.dart';
import '../../../state/hosts_state.dart';
import '../../../state/read_list_identity.dart';
import '../../../state/sessions_state.dart';
import '../../common/app_dialog.dart';
import '../../common/confirm_dialog.dart';
import '../plugin_widgets.dart' show CodeWell;
import '../../common/brief_notice.dart';

/// A Features panel has no conversation of its own. Show the exact command
/// and create only on confirmation, without borrowing a background session.
Future<void> runNewChatCommand(
  BuildContext context,
  WidgetRef ref,
  NativePlugin plugin,
  String line,
  bool Function()? stillCurrent,
  VoidCallback? onReveal,
) async {
  final l = context.l10n;
  // An SSH reconnect can retain the previous client under the same host id.
  HostConnection? connection() => readListConnection(ref.read(activeConnectionProvider), ref.read(activeHostProvider));
  final conn = connection();
  if (conn == null) {
    showBriefNotice(context, l.chatConnectToSend);
    return;
  }
  final panel = ModalRoute.of(context);
  final generation = conn.client.mux.generation;
  bool current() =>
      context.mounted &&
      ref.context.mounted &&
      panel?.isCurrent != false &&
      stillCurrent?.call() != false &&
      identical(connection()?.client, conn.client) &&
      conn.client.mux.generation == generation;
  final confirmed = await showAppDialog<bool>(
    context: context,
    builder: (_) => ConfirmDialog(
      title: l.plugslotsNewCommandTitle,
      body: '${plugin.package} · ${conn.label}',
      content: CodeWell(line),
      action: l.plugslotsNewCommandRun,
    ),
  );
  if (confirmed != true || !current()) return;
  final String id;
  try {
    id = await ref.read(sessionsProvider.notifier).createForConnection(conn, isCurrent: current);
  } catch (_) {
    if (context.mounted && current()) showBriefNotice(context, l.chatCreateFailed);
    return;
  }
  if (!context.mounted || !current()) return;
  final controller = ref.read(chatProvider(id).notifier);
  final sessions = ref.read(currentSessionProvider.notifier);
  Navigator.of(context).popUntil((route) => route.isFirst);
  onReveal?.call();
  sessions.select(id);
  await controller.runCommand(line);
}

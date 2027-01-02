// 「传文件到电脑」 atop the 「文件」 tab on a Remote computer: files picked on
// the phone go straight into the conversation's workspace on the computer
// (ds-harness-remote `workspace.upload.v1`), without sending a message.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show DshClient;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/attachments.dart';
import '../../state/chat_error_text.dart';
import '../../state/connection_state.dart';
import '../../state/workspace_state.dart';
import '../common/brief_notice.dart';
import '../common/list_page_row.dart';
import '../theme/app_icons.dart';

/// One row, shown only while the live connection is a Remote Host whose
/// plugin declared `workspace.upload.v1`. Files keep their original bytes
/// (the system file picker, not the gallery's downscaling); the Host puts
/// them at the workspace root and picks the final name on a clash.
class WorkspaceUploadRow extends ConsumerWidget {
  const WorkspaceUploadRow({super.key, required this.sessionId});

  final String sessionId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final client = ref.watch(activeConnectionProvider.select((c) => c.asData?.value?.client));
    if (client == null) return const SizedBox.shrink();
    // A picker or an upload on the previous Host must not occupy the new
    // workspace or show its file name there while the last response arrives.
    return _UploadTarget(key: ValueKey((sessionId, client)), sessionId: sessionId, client: client);
  }
}

class _UploadTarget extends ConsumerStatefulWidget {
  const _UploadTarget({required super.key, required this.sessionId, required this.client});

  final String sessionId;
  final DshClient client;

  @override
  ConsumerState<_UploadTarget> createState() => _WorkspaceUploadRowState();
}

class _WorkspaceUploadRowState extends ConsumerState<_UploadTarget> {
  int _done = 0;
  int? _percent;
  bool _picking = false;
  int _total = 0;
  String? _current;

  bool get _busy => _total > 0;

  Future<void> _pickAndSend() async {
    final l10n = context.l10n;
    // The system picker can outlive either the conversation or the Host.
    final client = widget.client;
    final sessionId = widget.sessionId;
    bool sameTarget() => mounted && identical(ref.read(activeConnectionProvider).asData?.value?.client, client);
    if (_picking || _busy || !sameTarget() || !client.supportsWorkspaceUpload) return;
    final PickedAttachments picked;
    _picking = true;
    try {
      picked = await ref.read(attachmentPickerProvider).pickFiles();
    } on PlatformException catch (e) {
      if (!mounted || !sameTarget()) return;
      showBriefNotice(
        context,
        e.code.contains('denied') || e.code.contains('permission')
            ? l10n.chatAttachmentPermission
            : chatErrorText(e, action: l10n.chatOpenAttachmentFailed),
      );
      return;
    } on Object catch (e) {
      if (mounted && sameTarget()) showBriefNotice(context, chatErrorText(e, action: l10n.chatReadFailed));
      return;
    } finally {
      _picking = false;
    }
    if (!mounted || !sameTarget()) return;
    final files = picked.attachments;
    if (files.isEmpty) {
      if (picked.problem case final problem?) showBriefNotice(context, problem);
      return;
    }
    if (!client.supportsWorkspaceUpload) {
      showBriefNotice(context, l10n.fileUploadFailed);
      return;
    }
    setState(() {
      _done = 0;
      _total = files.length;
    });
    final sent = <String>[];
    String? failure;
    for (final file in files) {
      if (!sameTarget()) break;
      setState(() {
        _current = file.name;
        _percent = null;
      });
      try {
        final result = await client.uploadWorkspaceFile(
          sessionId,
          file.bytes,
          name: file.name,
          onProgress: (received) {
            if (!sameTarget() || file.bytes.isEmpty) return;
            final percent = received * 100 ~/ file.bytes.length;
            if (percent != _percent) setState(() => _percent = percent);
          },
        );
        sent.add(result.name);
      } on Object catch (e) {
        failure = chatErrorText(e, action: l10n.fileUploadFailed);
        break;
      }
      if (!mounted) return;
      setState(() => _done++);
    }
    if (!mounted) return;
    setState(() {
      _total = 0;
      _current = null;
    });
    // Another Host took over meanwhile: its folder and its page are not
    // where these files went.
    if (!sameTarget()) return;
    if (sent.isNotEmpty) {
      unawaited(ref.read(workspaceDirProvider((sessionId, '')).notifier).refresh());
    }
    final notice = [if (sent.isNotEmpty) l10n.fileUploadDone(sent.join('、')), ?failure, ?picked.problem].join('\n');
    if (notice.isNotEmpty) showBriefNotice(context, notice);
  }

  @override
  Widget build(BuildContext context) {
    final client = widget.client;
    // The Host may gain or lose the capability on a reconnect in place, which
    // keeps the same client, and a dropped link has none: look again on every
    // connection state change.
    return StreamBuilder<Object?>(
      stream: client.mux.states,
      builder: (context, _) => client.supportsWorkspaceUpload || _busy ? _row(context) : const SizedBox.shrink(),
    );
  }

  Widget _row(BuildContext context) {
    final l10n = context.l10n;
    final name = _current ?? '';
    final percent = _percent;
    return ListPageCard(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      children: [
        ListPageRow(
          icon: AppIcons.uploadToHost,
          title: l10n.fileUploadToHost,
          subtitle: _busy
              ? l10n.fileUploadProgress(
                  (_done + 1).clamp(1, _total),
                  _total,
                  percent == null ? name : l10n.fileUploadPercent(percent, name),
                )
              : l10n.fileUploadToHostHint,
          trailing: _busy
              ? SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2, value: percent == null ? null : percent / 100),
                )
              : null,
          chevron: !_busy,
          onTap: _busy ? null : () => unawaited(_pickAndSend()),
        ),
      ],
    );
  }
}

import 'dart:async';

import 'package:flutter/material.dart';

import '../../companion/companion_memory_embeddings.dart';
import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../common/app_sheet.dart';
import '../common/expand_reveal.dart';
import '../common/sheet_title_bar.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_icons.dart';

Future<void> showCompanionMemoryModelDialog(BuildContext context, CompanionMemoryEmbeddings embeddings) async {
  await showAppSheet<void>(
    context,
    isScrollControlled: true,
    builder: (_) => _MemoryModelDialog(embeddings: embeddings),
  );
}

class _MemoryModelDialog extends StatefulWidget {
  const _MemoryModelDialog({required this.embeddings});
  final CompanionMemoryEmbeddings embeddings;

  @override
  State<_MemoryModelDialog> createState() => _MemoryModelDialogState();
}

class _MemoryModelDialogState extends State<_MemoryModelDialog> {
  late CompanionMemoryModelStatus _status = widget.embeddings.status;

  @override
  void initState() {
    super.initState();
    widget.embeddings.addListener(_changed);
    // Inspect/load an existing local model; this never initiates a download.
    unawaited(widget.embeddings.ensureReady().catchError((Object _) => false));
  }

  void _changed() {
    final was = _status;
    _status = widget.embeddings.status;
    // The download in this dialog finished: ready to search.
    if (was == CompanionMemoryModelStatus.downloading && _status == CompanionMemoryModelStatus.ready) Feel.finished();
    if (mounted) setState(() {});
  }

  Future<void> _download() async {
    try {
      await widget.embeddings.download();
    } catch (_) {
      // The owner exposes a localized status, not native paths or exceptions.
    }
  }

  @override
  void dispose() {
    widget.embeddings.removeListener(_changed);
    // Closing this view leaves an explicitly requested download with its
    // process owner. Cancel stops work before the atomic install commit point.
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final embeddings = widget.embeddings;
    final state = embeddings.status;
    final downloading = state == CompanionMemoryModelStatus.downloading;
    final (icon, line) = switch (state) {
      CompanionMemoryModelStatus.unavailable => (AppIcons.info, l10n.companionMemorySearchUnavailable),
      CompanionMemoryModelStatus.downloading => (AppIcons.download, l10n.companionMemorySearchDownloading),
      CompanionMemoryModelStatus.ready => (AppIcons.selected, l10n.companionMemorySearchReady),
      CompanionMemoryModelStatus.failed => (AppIcons.warning, l10n.companionMemorySearchFailed),
      CompanionMemoryModelStatus.notDownloaded => (AppIcons.search, null),
    };
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetTitleBar(l10n.companionMemorySearchTitle),
          SheetGroup(
            children: [
              SettingsTile(
                icon: icon,
                tinted: false,
                title: line ?? l10n.companionMemorySearchDescription,
                subtitle: line == null || state == CompanionMemoryModelStatus.ready
                    ? null
                    : l10n.companionMemorySearchDescription,
              ),
              ExpandReveal(
                open: downloading,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(SettingsMetrics.inset, 4, SettingsMetrics.inset, 12),
                  child: LinearProgressIndicator(value: embeddings.progress),
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 10, SheetTitleBar.inset, 16),
            child: downloading
                ? OutlinedButton(
                    style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                    onPressed: embeddings.canCancelDownload ? embeddings.cancelDownload : null,
                    child: Text(l10n.commonCancel),
                  )
                : embeddings.supported && state != CompanionMemoryModelStatus.ready
                ? FilledButton(
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                    onPressed: () => unawaited(_download()),
                    child: Text(l10n.companionMemorySearchDownload),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

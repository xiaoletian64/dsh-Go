import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../diagnostics/redact.dart';
import '../../l10n/l10n.dart';
import '../../state/app_info.dart';
import '../../state/star_prompt.dart' show starLinkOpenerProvider;
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/discard_guard.dart';
import '../common/list_page_row.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// A local, editable template. No diagnostic logs, account or host details
/// are attached, and no GitHub credentials are needed.
class IssueDraftRow extends ConsumerWidget {
  const IssueDraftRow({super.key, required this.platform});

  final String platform;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    return ListPageRow(
      icon: AppIcons.feedback,
      title: l10n.diagnosticsIssueDraft,
      subtitle: l10n.diagnosticsIssueDraftHint,
      onTap: () async {
        final open = await showAppSheet<bool>(
          context,
          isScrollControlled: true,
          builder: (_) => _IssueDraftSheet(platform: platform),
        );
        if (open == null || !context.mounted) return;
        // The draft stays on the clipboard. No title, body or other user
        // information goes into the URL or the browser history.
        final opened =
            !open || await ref.read(starLinkOpenerProvider)(Uri.parse('${AppInfo.officialRepoUrl}/issues/new'));
        if (context.mounted) {
          showBriefNotice(
            context,
            opened ? l10n.commonCopied : '${l10n.commonCopied} · ${l10n.stateBrowserOpenFailed}',
          );
        }
      },
    );
  }
}

/// Pops true to open GitHub after copying, false for a copy alone.
class _IssueDraftSheet extends StatefulWidget {
  const _IssueDraftSheet({required this.platform});

  final String platform;

  @override
  State<_IssueDraftSheet> createState() => _IssueDraftSheetState();
}

class _IssueDraftSheetState extends State<_IssueDraftSheet> {
  late final _initial =
      '${appL10n.diagnosticsIssueDraftTemplate}\n${AppInfo.name} ${AppInfo.version} · ${widget.platform}';
  late final _draft = TextEditingController(text: _initial);
  bool _failed = false;

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  Future<void> _copy({required bool open}) async {
    final submitted = _draft.text;
    try {
      await Clipboard.setData(ClipboardData(text: redactDiagnostics(submitted, truncateLongLines: false)));
    } on PlatformException {
      if (mounted) setState(() => _failed = true);
      return;
    }
    if (mounted && _draft.text == submitted && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop(open);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final ink = theme.colorScheme.onSurface;
    const size = Size.fromHeight(48), padding = EdgeInsets.symmetric(horizontal: 12);
    return DiscardGuard(
      listenable: _draft,
      isDirty: () => _draft.text != _initial,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(0, 0, 0, MediaQuery.viewInsetsOf(context).bottom),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetHeader(l10n.diagnosticsIssueDraft),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: kSheetGutter),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 12,
                    children: [
                      Text(
                        AppInfo.officialRepo,
                        style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                      ),
                      TextField(
                        controller: _draft,
                        minLines: 8,
                        maxLines: 14,
                        decoration: InputDecoration(errorText: _failed ? l10n.commonFailedTryAgain : null),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(kSheetGutter, 16, kSheetGutter, 12),
                child: Row(
                  spacing: 12,
                  children: [
                    Expanded(
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          minimumSize: size,
                          padding: padding,
                          foregroundColor: ink,
                          backgroundColor: ink.withValues(alpha: 0.06),
                        ),
                        onPressed: () => _copy(open: false),
                        child: Text(l10n.commonCopy, textAlign: TextAlign.center),
                      ),
                    ),
                    Expanded(
                      child: FilledButton(
                        style: FilledButton.styleFrom(minimumSize: size, padding: padding),
                        onPressed: () => _copy(open: true),
                        child: Text(l10n.diagnosticsIssueCopyAndOpen, textAlign: TextAlign.center),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// What the room's model menu opens: a new name for one of her moves, and having her fitted.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../companion/companion_adapt.dart';
import '../../l10n/l10n.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../settings/settings_widgets.dart';
import '../theme/semantic_colors.dart';

/// 适配这个模型: what to tell her AI, and whether new models are fitted on
/// their own. The sheet owns its field.
class CompanionAdaptSheet extends StatefulWidget {
  const CompanionAdaptSheet({super.key, required this.adapted, required this.onRun, required this.onUndo});

  final bool adapted;
  final ValueChanged<String> onRun;
  final VoidCallback onUndo;

  @override
  State<CompanionAdaptSheet> createState() => _CompanionAdaptSheetState();
}

class _CompanionAdaptSheetState extends State<CompanionAdaptSheet> {
  final _note = TextEditingController();
  bool? _auto;

  @override
  void initState() {
    super.initState();
    unawaited(
      companionAdaptAuto().then((on) {
        if (mounted) setState(() => _auto = on);
      }),
    );
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    const inset = EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar(l10n.companionMenuAdapt),
              Padding(
                padding: inset,
                child: Text(
                  l10n.companionAdaptHint,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                ),
              ),
              Padding(
                padding: inset,
                child: TextField(
                  controller: _note,
                  minLines: 1,
                  maxLines: 3,
                  decoration: InputDecoration(
                    labelText: l10n.companionAdaptNote,
                    hintText: l10n.companionAdaptNoteHint,
                  ),
                ),
              ),
              SheetGroup(
                margin: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
                children: [
                  SettingsSwitchTile(
                    title: l10n.companionAdaptAuto,
                    value: _auto ?? true,
                    onChanged: _auto == null
                        ? null
                        : (on) {
                            setState(() => _auto = on);
                            unawaited(companionAdaptSetAuto(on));
                          },
                  ),
                  if (widget.adapted)
                    SettingsTile(title: l10n.companionAdaptUndo, chevron: false, onTap: widget.onUndo),
                ],
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 16),
                child: FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                  onPressed: () => widget.onRun(_note.text),
                  child: Text(l10n.companionAdaptRun),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

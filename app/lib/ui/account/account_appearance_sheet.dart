import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/account_appearance_state.dart';
import '../../state/account_state.dart';
import '../../state/agent_avatar_state.dart' show avatarThumbnail;
import '../common/app_sheet.dart';
import '../common/discard_guard.dart';
import '../providers/provider_widgets.dart' show FormFieldBlock, FormFieldLabel;
import '../theme/theme.dart';
import 'account_widgets.dart';

Future<void> editAccountAppearance(BuildContext context, AccountProfile profile, AccountAppearance appearance) =>
    showAppSheet<void>(context, isScrollControlled: true, builder: (_) => _AccountAppearanceSheet(profile, appearance));

class _AccountAppearanceSheet extends ConsumerStatefulWidget {
  const _AccountAppearanceSheet(this.profile, this.initial);
  final AccountAppearance initial;
  final AccountProfile profile;

  @override
  ConsumerState<_AccountAppearanceSheet> createState() => _AccountAppearanceSheetState();
}

class _AccountAppearanceSheetState extends ConsumerState<_AccountAppearanceSheet> {
  late final _appearance = accountAppearanceProvider(widget.profile.id!);
  late final _nickname = TextEditingController(text: widget.initial.nickname);
  late Uint8List? _avatar = widget.initial.avatar;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _nickname.dispose();
    super.dispose();
  }

  Future<void> _pick() async {
    setState(() => _busy = true);
    try {
      final file = await FilePicker.pickFile(type: FileType.image);
      if (file == null || !mounted) return;
      _avatar = await avatarThumbnail(await file.readAsBytes());
      _error = null;
    } catch (_) {
      if (mounted) _error = context.l10n.agentCustomAvatarFailed;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    final name = _nickname.text.trim();
    try {
      await ref
          .read(_appearance.notifier)
          .save(AccountAppearance(nickname: name.isEmpty ? null : name, avatar: _avatar));
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = context.l10n.commonSaveFailedRetry;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context), colors = DshColors.of(context);
    return DiscardGuard(
      listenable: _nickname,
      isDirty: () => _nickname.text != (widget.initial.nickname ?? '') || !identical(_avatar, widget.initial.avatar),
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SheetHeader(l10n.engineAccountAppearance),
                const SizedBox(height: 4),
                Center(
                  child: AccountAvatar(
                    profile: widget.profile,
                    appearance: AccountAppearance(avatar: _avatar),
                    size: 80,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  alignment: WrapAlignment.center,
                  children: [
                    TextButton(onPressed: _busy ? null : _pick, child: Text(l10n.agentCustomAvatarPick)),
                    if (_avatar != null)
                      TextButton(
                        onPressed: _busy ? null : () => setState(() => _avatar = null),
                        child: Text(l10n.agentCustomAvatarReset),
                      ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(kSheetGutter, 10, kSheetGutter, 0),
                  child: FormFieldBlock(
                    label: l10n.engineAccountNickname,
                    helper: l10n.engineAccountAppearanceHint,
                    child: TextField(
                      controller: _nickname,
                      enabled: !_busy,
                      decoration: InputDecoration(hintText: widget.profile.displayName),
                    ),
                  ),
                ),
                if (_error case final error?)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(kSheetGutter + FormFieldLabel.indent, 0, kSheetGutter, 12),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(error, style: theme.textTheme.bodySmall?.copyWith(color: colors.danger)),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(kSheetGutter, 4, kSheetGutter, 16),
                  child: FilledButton(onPressed: _busy ? null : _save, child: Text(l10n.commonSave)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

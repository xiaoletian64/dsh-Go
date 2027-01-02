import 'package:dsh_remote/dsh_remote.dart' show normalizeGatewayRelayUrl;
import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../state/computers_state.dart';
import '../common/app_sheet.dart';
import '../common/discard_guard.dart';
import '../providers/provider_widgets.dart' show FormFieldBlock, FormSmallButton;
import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// What the sheet was left with; null when it was closed.
class EditComputerResult {
  const EditComputerResult.save({
    required this.name,
    this.relay,
    this.clearRelay = false,
    this.relayToken,
    this.clearToken = false,
  }) : remove = false;

  const EditComputerResult.remove()
    : remove = true,
      name = '',
      relay = null,
      clearRelay = false,
      relayToken = null,
      clearToken = false;

  final bool remove;
  final String name;
  final String? relay;
  final bool clearRelay;
  final String? relayToken;
  final bool clearToken;
}

/// A paired computer's name and self-hosted relay, and the way to remove it.
Future<EditComputerResult?> showEditComputerSheet(
  BuildContext context,
  PairedComputer computer, {
  required bool hasToken,
}) => showAppSheet<EditComputerResult>(
  context,
  isScrollControlled: true,
  builder: (_) => _EditComputerSheet(computer: computer, hasToken: hasToken),
);

class _EditComputerSheet extends StatefulWidget {
  const _EditComputerSheet({required this.computer, required this.hasToken});

  final PairedComputer computer;
  final bool hasToken;

  @override
  State<_EditComputerSheet> createState() => _EditComputerSheetState();
}

class _EditComputerSheetState extends State<_EditComputerSheet> {
  late final _name = TextEditingController(text: widget.computer.name);
  late final _url = TextEditingController(text: widget.computer.relay ?? '');
  final _token = TextEditingController();
  late final _edits = Listenable.merge([_name, _url, _token]);
  bool _obscureToken = true;
  bool _clearToken = false;
  String? _urlError;

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  bool get _dirty =>
      _clearToken ||
      _token.text.isNotEmpty ||
      _name.text != widget.computer.name ||
      _url.text != (widget.computer.relay ?? '');

  void _save() {
    final rawUrl = _url.text.trim();
    String? normalized;
    if (rawUrl.isNotEmpty) {
      try {
        normalized = normalizeGatewayRelayUrl(rawUrl);
      } on ArgumentError {
        setState(() => _urlError = context.l10n.desktopRelayInvalidUrl);
        return;
      }
    }
    final rawToken = _token.text.trim();
    Navigator.pop(
      context,
      EditComputerResult.save(
        name: _name.text,
        relay: normalized,
        clearRelay: normalized == null,
        relayToken: rawToken.isNotEmpty ? rawToken : null,
        clearToken: _clearToken && rawToken.isEmpty,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return DiscardGuard(
      listenable: _edits,
      isDirty: () => _dirty,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SheetHeader(widget.computer.name),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: kSheetGutter),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      FormFieldBlock(
                        label: l10n.computerRename,
                        child: TextField(
                          key: const ValueKey('computer-edit-name'),
                          controller: _name,
                          textInputAction: TextInputAction.next,
                        ),
                      ),
                      FormFieldBlock(
                        label: l10n.computerRelayUrlLabel,
                        helper: l10n.computerRelayUrlHelp,
                        error: _urlError,
                        child: TextField(
                          key: const ValueKey('computer-edit-relay-url'),
                          controller: _url,
                          keyboardType: TextInputType.url,
                          autocorrect: false,
                          enableSuggestions: false,
                          textInputAction: TextInputAction.next,
                          style: AppType.mono(size: 14),
                          onChanged: (_) {
                            if (_urlError != null) setState(() => _urlError = null);
                          },
                          decoration: InputDecoration(
                            hintText: l10n.desktopRelayUrlHint,
                            error: _urlError == null ? null : const SizedBox.shrink(),
                          ),
                        ),
                      ),
                      FormFieldBlock(
                        label: l10n.computerRelayTokenLabel,
                        trailing: widget.hasToken && !_clearToken
                            ? FormSmallButton(
                                key: const ValueKey('computer-edit-relay-token-clear'),
                                label: l10n.desktopRelayTokenClear,
                                onPressed: () => setState(() {
                                  _clearToken = true;
                                  _token.clear();
                                }),
                              )
                            : null,
                        child: TextField(
                          key: const ValueKey('computer-edit-relay-token'),
                          controller: _token,
                          obscureText: _obscureToken,
                          autocorrect: false,
                          enableSuggestions: false,
                          onChanged: (value) {
                            if (value.isNotEmpty && _clearToken) setState(() => _clearToken = false);
                          },
                          onSubmitted: (_) => _save(),
                          decoration: InputDecoration(
                            hintText: _clearToken
                                ? l10n.desktopRelayTokenWillClear
                                : widget.hasToken
                                ? l10n.desktopRelayTokenKeepHint
                                : l10n.desktopRelayTokenHint,
                            suffixIcon: IconButton(
                              tooltip: _obscureToken ? l10n.remoteShow : l10n.commonHide,
                              icon: Icon(_obscureToken ? AppIcons.showSecret : AppIcons.hideSecret, size: 20),
                              onPressed: () => setState(() => _obscureToken = !_obscureToken),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(kSheetGutter, 4, kSheetGutter, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 6,
                    children: [
                      FilledButton(
                        key: const ValueKey('computer-edit-save'),
                        onPressed: _save,
                        child: Text(l10n.commonSave),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(foregroundColor: DshColors.of(context).danger),
                        onPressed: () => Navigator.pop(context, const EditComputerResult.remove()),
                        child: Text(l10n.computerRemove),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

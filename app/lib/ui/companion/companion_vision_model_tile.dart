import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../notify/chat_alerts.dart' show companionHostKey;
import '../../state/hosts_state.dart';
import '../../state/models_state.dart';
import '../../state/read_list_identity.dart';
import '../chat/model_sheet.dart';
import '../settings/settings_widgets.dart';

/// The model catalog does not say which routes accept the room's pictures.
/// Check just the saved choice, without sending a picture or running the model.
class CompanionVisionModelTile extends ConsumerStatefulWidget {
  const CompanionVisionModelTile({super.key, required this.current, required this.host, required this.onSelected});

  final ModelSelection? current;
  final Object? host;
  final void Function(ModelSelection selection, String host) onSelected;

  @override
  ConsumerState<CompanionVisionModelTile> createState() => _CompanionVisionModelTileState();
}

class _CompanionVisionModelTileState extends ConsumerState<CompanionVisionModelTile> {
  bool _checking = false;
  Object? _unsupportedScope;

  Future<void> _choose(String host) async {
    final scope = ref.read(modelSelectionScopeProvider);
    ModelSelection? picked;
    await showModelSheet(
      context,
      current: widget.host == host ? widget.current : null,
      confirmSelection: true,
      onSelected: (selection) => picked = selection,
    );
    final selection = picked;
    if (selection == null || !mounted || !identical(scope, ref.read(modelSelectionScopeProvider))) return;
    setState(() => _checking = true);
    bool? supported;
    try {
      final client = ref.read(readListLiveConnectionProvider)?.client;
      supported = (await client?.readCompanionScreenCapability(selection))?.supported;
    } on Object {
      // Offline or older host: preserve the choice and let the observer check again at use.
    }
    if (!mounted) return;
    final current = identical(scope, ref.read(modelSelectionScopeProvider));
    setState(() {
      _checking = false;
      _unsupportedScope = current && supported == false ? scope : null;
    });
    if (current && supported != false) widget.onSelected(selection, host);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final host = companionHostKey(ref.watch(activeHostProvider));
    final selection = widget.host == host ? widget.current : null;
    final unsupported =
        _unsupportedScope != null && identical(_unsupportedScope, ref.watch(modelSelectionScopeProvider));
    final name = selection == null ? l10n.companionScreenVisionChoose : modelShortName(selection, null);
    return SettingsTile(
      tinted: false,
      title: l10n.companionScreenVisionModel,
      subtitle: _checking
          ? l10n.companionScreenVisionChecking
          : unsupported
          ? '${l10n.companionScreenVisionUnsupported}\n$name'
          : name,
      onTap: _checking ? null : () => unawaited(_choose(host)),
    );
  }
}

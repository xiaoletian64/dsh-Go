import 'package:dsh_client/dsh_client.dart' show DshLaunchUrl;
import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../common/field_paste.dart';
import '../theme/app_icons.dart';

/// A deliberate paste. Split the launch URL before putting anything into a
/// visible address field. The person can review the destination before login.
class PasteDshLink extends StatefulWidget {
  const PasteDshLink({super.key, required this.onPaste});

  final ValueChanged<DshLaunchUrl?> onPaste;

  @override
  State<PasteDshLink> createState() => _PasteDshLinkState();
}

class _PasteDshLinkState extends State<PasteDshLink> with FieldPaste<PasteDshLink> {
  Future<void> _paste() async {
    final text = await readClipboard();
    if (!mounted || text == null) return;
    widget.onPaste(DshLaunchUrl.tryParse(text));
  }

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: context.l10n.remotePasteDshLink,
    icon: const Icon(AppIcons.paste, size: 18),
    onPressed: _paste,
  );
}

// What a mini app may ask of the person: its alert / confirm / prompt as the
// App's own dialogs, and a link, opened in the browser only once they agree.

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../l10n/l10n.dart';
import '../../common/app_dialog.dart';
import '../../common/confirm_dialog.dart';
import '../widgets/action_dialog.dart';

/// alert(): one button.
Future<void> dshAppAlert(BuildContext context, String title, String message) => showAppDialog<void>(
  context: context,
  builder: (dialog) => ActionDialog(
    title: title,
    body: message,
    action: dialog.l10n.viewAppOk,
    onAction: () => Navigator.pop(dialog),
    cancel: false,
  ),
);

/// confirm(): true only on OK.
Future<bool> dshAppConfirm(BuildContext context, String title, String message) =>
    showConfirm(context, title: title, body: message, action: context.l10n.viewAppOk);

/// prompt(): the text, or null when cancelled.
Future<String?> dshAppPrompt(BuildContext context, String title, String message, String? initial) =>
    showAppDialog<String>(context: context, builder: (_) => _PromptDialog(title, message, initial ?? ''));

class _PromptDialog extends StatefulWidget {
  const _PromptDialog(this.title, this.message, this.initial);

  final String title;
  final String message;
  final String initial;

  @override
  State<_PromptDialog> createState() => _PromptDialogState();
}

class _PromptDialogState extends State<_PromptDialog> {
  late final _text = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ActionDialog(
      title: widget.title,
      body: widget.message,
      content: TextField(controller: _text, autofocus: true, onSubmitted: (v) => Navigator.pop(context, v)),
      action: context.l10n.viewAppOk,
      onAction: () => Navigator.pop(context, _text.text),
    );
  }
}

/// 「在浏览器打开 example.com？」, then the browser. False when they declined.
Future<bool> dshAppOpenLink(BuildContext context, Uri url) async {
  final ok = await showConfirm(context, title: context.l10n.viewAppOpenLink(url.host), action: context.l10n.commonOpen);
  if (!ok) return false;
  await launchUrl(url, mode: LaunchMode.externalApplication).catchError((_) => false);
  return true;
}

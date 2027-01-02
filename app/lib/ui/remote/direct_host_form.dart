import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/desktop_next.dart' show desktopNextName;
import '../../l10n/l10n.dart';
import '../../remote/direct/direct_host.dart';
import '../../remote/direct/direct_link.dart';
import '../../remote/link_status.dart';
import '../../state/direct_hosts_state.dart';
import '../../state/hosts_state.dart' show HostRef, activeHostProvider;
import '../bots/bot_sheets.dart' show confirmDelete;
import '../providers/provider_widgets.dart' show FormFieldBlock, FormFieldGroup;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import 'paste_dsh_link.dart';

Future<void> connectDesktopNext(BuildContext context, WidgetRef ref) async {
  final saved = await Navigator.of(context).push<DirectHost>(
    MaterialPageRoute(
      builder: (context) =>
          DirectHostFormPage(initialName: desktopNextName, instructions: context.l10n.desktopNextIntro),
    ),
  );
  if (saved != null && context.mounted) ref.read(activeHostProvider.notifier).select(HostRef.direct(saved.id));
}

class DirectHostFormPage extends ConsumerStatefulWidget {
  const DirectHostFormPage({super.key, this.existing, this.initialName, this.instructions});

  final DirectHost? existing;
  final String? initialName;
  final String? instructions;

  @override
  ConsumerState<DirectHostFormPage> createState() => _DirectHostFormPageState();
}

class _DirectHostFormPageState extends ConsumerState<DirectHostFormPage> {
  late final _name = TextEditingController(text: widget.existing?.name ?? widget.initialName);
  late final _address = TextEditingController(text: widget.existing?.url.toString());
  final _token = TextEditingController();
  Uri? _pastedAddress;
  bool _saving = false;
  bool _badAddress = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _address.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final url = DirectHost.parseUrl(_address.text);
    if (url == null) {
      setState(() => _badAddress = true);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final session = await directLogin(url, _token.text.trim());
      if (!mounted || ModalRoute.of(context)?.isActive == false) return;
      final host = await ref
          .read(directHostsProvider.notifier)
          .saveSession(name: _name.text, url: url, session: session, existing: widget.existing);
      if (mounted && ModalRoute.of(context)?.isCurrent == true) Navigator.pop(context, host);
    } catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = error is HostLinkError ? error.message : context.l10n.commonFailedTryAgain;
        });
      }
    }
  }

  Future<void> _remove() async {
    final l10n = context.l10n;
    final host = widget.existing!;
    final confirmed = await confirmDelete(
      context,
      title: l10n.remoteDeleteHostTitle(host.name),
      body: l10n.remoteDirectRemove,
    );
    if (!mounted || !confirmed) return;
    setState(() => _saving = true);
    try {
      await ref.read(directHostsProvider.notifier).remove(host);
      if (mounted && ModalRoute.of(context)?.isCurrent == true) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = l10n.featuresDeleteFailed;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final editing = widget.existing != null;
    return AppPage.list(
      title: editing ? l10n.remoteEditHost : l10n.remoteDirectAdd,
      subtitle: Text(widget.instructions ?? l10n.remoteDirectIntro),
      children: [
        FormFieldGroup(
          children: [
            FormFieldBlock(
              label: l10n.commonName,
              child: TextField(
                controller: _name,
                enabled: !_saving,
                decoration: InputDecoration(hintText: l10n.remoteHostNameHint),
                textInputAction: TextInputAction.next,
              ),
            ),
            FormFieldBlock(
              label: l10n.remoteServerAddress,
              trailing: editing || _saving
                  ? null
                  : PasteDshLink(
                      onPaste: (link) {
                        final url = link == null ? null : DirectHost.parseUrl(link.baseUri.toString());
                        setState(() {
                          _badAddress = url == null;
                          if (url != null) {
                            _pastedAddress = url;
                            _address.text = url.toString();
                            _token.text = link!.token;
                            _error = null;
                          }
                        });
                      },
                    ),
              error: _badAddress ? l10n.remoteDirectAddress : null,
              child: TextField(
                key: const ValueKey('direct-address'),
                controller: _address,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.next,
                autocorrect: false,
                enableSuggestions: false,
                readOnly: editing,
                enabled: !_saving,
                decoration: const InputDecoration(hintText: 'https://example.com/dsh'),
                onChanged: (input) {
                  if (_pastedAddress != null && _pastedAddress != DirectHost.parseUrl(input)) {
                    _token.clear();
                    _pastedAddress = null;
                  }
                  if (_badAddress) setState(() => _badAddress = false);
                },
              ),
            ),
            FormFieldBlock(
              label: l10n.remoteDshToken,
              helper: l10n.remoteDirectTokenHint,
              error: _error,
              child: TextField(
                key: const ValueKey('direct-token'),
                controller: _token,
                onChanged: (_) => _pastedAddress = null,
                enabled: !_saving,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
              ),
            ),
            const SizedBox(height: 12),
            ListenableBuilder(
              listenable: _token,
              builder: (context, _) => FilledButton.icon(
                onPressed: _saving || _token.text.trim().isEmpty ? null : _save,
                icon: _saving
                    ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(AppIcons.link),
                label: Text(l10n.remoteDirectSave),
              ),
            ),
            if (editing)
              TextButton(
                onPressed: _saving ? null : _remove,
                child: Text(l10n.remoteRemoveHost, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ),
          ],
        ),
      ],
    );
  }
}

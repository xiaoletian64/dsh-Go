part of 'skydive_lab_page.dart';

void _pickService(BuildContext context) =>
    unawaited(showAppSheet<void>(context, isScrollControlled: true, builder: (_) => const _GatewaySheet()));

class _GatewaySheet extends ConsumerStatefulWidget {
  const _GatewaySheet();

  @override
  ConsumerState<_GatewaySheet> createState() => _GatewaySheetState();
}

class _GatewaySheetState extends ConsumerState<_GatewaySheet> {
  late final _saved = ref.read(skydiveStateProvider).savedGateway;
  late final _address = TextEditingController(text: _saved?.endpoint.toString());
  late final _model = TextEditingController(text: _saved?.model);
  final _key = TextEditingController();
  SkydiveGateway? _review;
  String? _error;
  bool _deleting = false;
  bool _busy = false;

  @override
  void dispose() {
    _address.dispose();
    _key.dispose();
    _model.dispose();
    super.dispose();
  }

  void _check() {
    FocusScope.of(context).unfocus();
    final gateway = SkydiveGateway.configure(address: _address.text, key: _key.text, model: _model.text, saved: _saved);
    setState(() {
      _review = gateway;
      _error = gateway == null ? context.l10n.skydiveInvalidGateway : null;
    });
  }

  Future<void> _save(SkydiveGateway? gateway) async {
    if (_busy) return;
    setState(() => _busy = true);
    final ok = await ref.read(skydiveStateProvider.notifier).selectGateway(gateway);
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context);
    } else {
      setState(() {
        _busy = false;
        _error = context.l10n.commonSaveFailed;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final review = _review;
    final bad = ref.watch(skydiveStateProvider.select((s) => s.gatewayUnreadable));
    final sheet = SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom + 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetHeader(_deleting ? l.commonDelete : l.skydiveService),
            if (review == null && !_deleting)
              SheetGroup(
                children: [
                  ListPageRow(
                    title: 'ChatGPT',
                    chevron: false,
                    trailing: _saved?.enabled != true && !bad ? const Icon(AppIcons.selected) : null,
                    onTap: _saved?.enabled == true ? () => _save(_saved!.disabled()) : null,
                  ),
                ],
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: kSheetGutter + 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  Text(l.skydiveCompatible, style: Theme.of(context).textTheme.titleMedium),
                  if (review != null || _deleting) ...[
                    if ((review ?? _saved) case final destination?)
                      Text(destination.endpoint.toString(), textDirection: TextDirection.ltr),
                    if (!_deleting) Text(l.skydiveGatewayConsent),
                    _WideKey(
                      key: const ValueKey('skydive-gateway-confirm'),
                      label: _deleting ? l.commonDelete : l.skydiveGatewayTrust,
                      filled: true,
                      onTap: () => _save(review),
                    ),
                    TextButton(
                      onPressed: () => setState(() {
                        _deleting = false;
                        _review = null;
                        _error = null;
                      }),
                      child: Text(l.commonCancel),
                    ),
                  ] else ...[
                    TextField(
                      key: const ValueKey('skydive-gateway-endpoint'),
                      controller: _address,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      decoration: InputDecoration(labelText: l.skydiveEndpoint, hintText: 'https://…/realtime/sd'),
                    ),
                    TextField(
                      key: const ValueKey('skydive-gateway-key'),
                      controller: _key,
                      obscureText: true,
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration(
                        labelText: l.searchApiKey,
                        helperText: _saved == null ? null : l.skydiveSavedKey,
                        helperMaxLines: 3,
                      ),
                    ),
                    TextField(
                      key: const ValueKey('skydive-gateway-model'),
                      controller: _model,
                      autocorrect: false,
                      decoration: InputDecoration(labelText: l.skydiveModelSlug, hintText: 'sd-fast'),
                    ),
                    Text(l.skydiveLocalCheck, style: Theme.of(context).textTheme.bodySmall),
                    _WideKey(
                      key: const ValueKey('skydive-gateway-check'),
                      label: l.commonContinue,
                      filled: true,
                      onTap: _check,
                    ),
                    if (_saved != null || bad)
                      TextButton(
                        onPressed: () => setState(() {
                          _deleting = true;
                          _error = null;
                        }),
                        child: Text(l.commonDelete),
                      ),
                  ],
                  if (_error case final error?) Text(error, style: TextStyle(color: DshColors.of(context).danger)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return DiscardGuard(
      listenable: Listenable.merge([_address, _key, _model]),
      isDirty: () =>
          _address.text != (_saved?.endpoint.toString() ?? '') ||
          _model.text != (_saved?.model ?? '') ||
          _key.text.isNotEmpty,
      child: sheet,
    );
  }
}

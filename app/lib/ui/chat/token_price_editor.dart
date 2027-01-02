import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/hosts_state.dart';
import '../../state/token_prices.dart';
import '../../state/usage_state.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/discard_guard.dart';
import '../common/segmented_pill.dart';
import '../settings/settings_widgets.dart' show SettingsTile, settingsTitleStyle;
import '../theme/theme.dart';

TokenPricing? watchTokenPrice(WidgetRef ref, TurnTrace turn) => _watchPrice(ref, measuredTokenRoute([turn]));

TokenPricing? _watchPrice(WidgetRef ref, ({String provider, String model})? route) {
  if (route == null) return null;
  final key = (host: ref.watch(activeHostProvider), provider: route.provider, model: route.model);
  return ref.watch(tokenPriceProvider(key)).asData?.value;
}

/// Let the user edit the rate actually used by the estimate even after a
/// model change. Until there is a complete route, offer the selected model.
({TokenPricing? pricing, ModelSelection? editable}) watchSessionPrice(
  WidgetRef ref,
  Iterable<TurnTrace> turns,
  SessionUsage usage,
  ModelSelection? selected,
) {
  final route = measuredTokenRoute(turns, session: usage);
  return (
    pricing: _watchPrice(ref, route),
    editable: route == null ? selected : ModelSelection(provider: route.provider, model: route.model),
  );
}

class TokenPriceButton extends ConsumerWidget {
  const TokenPriceButton({super.key, required this.model});

  final ModelSelection model;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final key = (host: ref.watch(activeHostProvider), provider: model.provider, model: model.model);
    final price = ref.watch(tokenPriceProvider(key));
    return SheetGroup(
      children: [
        SettingsTile(
          title: context.l10n.activityTokenPricing,
          onTap: price.isLoading ? null : () => unawaited(_edit(context, ref, key, price.asData?.value)),
        ),
      ],
    );
  }

  Future<void> _edit(BuildContext context, WidgetRef ref, TokenPriceKey route, TokenPricing? initial) async {
    final choice = await showAppSheet<({TokenPricing? price})>(
      context,
      isScrollControlled: true,
      builder: (_) => _PriceSheet(route: route, initial: initial),
    );
    if (choice == null || !context.mounted || ref.read(activeHostProvider) != route.host) return;
    final saved = await saveTokenPrice(route, choice.price);
    if (!context.mounted) return;
    if (saved) {
      ref.invalidate(tokenPriceProvider(route));
    } else {
      showBriefNotice(context, context.l10n.commonSaveFailedRetry);
    }
  }
}

/// The model's three rates and their currency; pops the price to keep (null inside: cleared).
class _PriceSheet extends StatefulWidget {
  const _PriceSheet({required this.route, required this.initial});

  final TokenPriceKey route;
  final TokenPricing? initial;

  @override
  State<_PriceSheet> createState() => _PriceSheetState();
}

class _PriceSheetState extends State<_PriceSheet> {
  final _form = GlobalKey<FormState>();
  late String _currency = widget.initial?.currency ?? 'CNY';
  late final _amounts = [
    for (final amount in [
      widget.initial?.inputPerMillion,
      widget.initial?.cacheHitPerMillion,
      widget.initial?.outputPerMillion,
    ])
      TextEditingController(text: amount?.toString()),
  ];
  late final _opened = [for (final amount in _amounts) amount.text];

  @override
  void dispose() {
    for (final amount in _amounts) {
      amount.dispose();
    }
    super.dispose();
  }

  static double? _parse(String? raw) {
    final n = double.tryParse((raw ?? '').trim().replaceAll(',', '.'));
    return n != null && n.isFinite && n >= 0 ? n : null;
  }

  bool _dirty() {
    if (_currency != (widget.initial?.currency ?? 'CNY')) return true;
    return _amounts.indexed.any((entry) => entry.$2.text.trim() != _opened[entry.$1]);
  }

  void _save() {
    if (!_form.currentState!.validate()) return;
    final [input, cacheHit, output] = [for (final amount in _amounts) _parse(amount.text)!];
    final price = TokenPricing(
      currency: _currency,
      inputPerMillion: input,
      cacheHitPerMillion: cacheHit,
      outputPerMillion: output,
    );
    Navigator.pop(context, (price: price));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final quiet = theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary);
    final labels = [l10n.activityTokenPriceMiss, l10n.activityCacheHit, l10n.activityOutput];
    return DiscardGuard(
      listenable: Listenable.merge(_amounts),
      isDirty: _dirty,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetHeader(
                l10n.activityTokenPricing,
                actions: [
                  if (widget.initial != null)
                    TextButton(onPressed: () => Navigator.pop(context, (price: null)), child: Text(l10n.commonClear)),
                ],
              ),
              Flexible(
                child: SingleChildScrollView(
                  child: Form(
                    key: _form,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 12),
                          child: Text('${widget.route.provider}/${widget.route.model}', style: quiet),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 6),
                          child: SegmentedPill<String>(
                            segments: const [PillSegment('CNY', 'CNY'), PillSegment('USD', 'USD')],
                            selected: _currency,
                            onChanged: (value) => setState(() => _currency = value),
                          ),
                        ),
                        SheetGroup(
                          children: [
                            for (final (i, label) in labels.indexed)
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 16),
                                child: Row(
                                  spacing: 12,
                                  children: [
                                    Expanded(child: Text(label, style: settingsTitleStyle(context))),
                                    Expanded(
                                      child: Semantics(
                                        label: label,
                                        child: TextFormField(
                                          controller: _amounts[i],
                                          textAlign: TextAlign.end,
                                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                          decoration: const InputDecoration(
                                            hintText: '0',
                                            filled: false,
                                            border: InputBorder.none,
                                            enabledBorder: InputBorder.none,
                                            focusedBorder: InputBorder.none,
                                            errorBorder: InputBorder.none,
                                            focusedErrorBorder: InputBorder.none,
                                            contentPadding: EdgeInsets.symmetric(vertical: 14),
                                            errorMaxLines: 2,
                                          ),
                                          validator: (raw) =>
                                              _parse(raw) == null ? l10n.activityTokenPriceInvalid : null,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(kSheetGutter + 8, 2, kSheetGutter + 8, 0),
                          child: Text(l10n.activityTokenPricingHint, style: quiet),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(kSheetGutter, 14, kSheetGutter, 16),
                child: FilledButton(onPressed: _save, child: Text(l10n.commonSave)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

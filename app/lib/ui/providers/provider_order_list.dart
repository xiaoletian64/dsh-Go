import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/provider_order_state.dart';

/// The whole row is a long-press handle, leaving a normal tap for details.
class ProviderOrderList<T> extends ConsumerWidget {
  const ProviderOrderList({super.key, this.route, required this.items, required this.id, required this.row});

  final String? route;
  final List<T> items;
  final String Function(T) id;
  final Widget Function(int, T) row;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (items.length == 1) return row(0, items.first);
    final provider = providerOrderProvider(route);
    final ordered = inProviderOrder(items, ref.watch(provider), id);
    return ReorderableListView.builder(
      shrinkWrap: true,
      primary: false,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      buildDefaultDragHandles: false,
      itemCount: ordered.length,
      onReorderStart: (_) => Feel.press(),
      onReorderItem: (from, to) {
        if (from == to) return;
        final ids = ordered.map(id).toList();
        ids.insert(to, ids.removeAt(from));
        unawaited(ref.read(provider.notifier).save(ids));
      },
      itemBuilder: (context, i) => ReorderableDelayedDragStartListener(
        key: ValueKey(id(ordered[i])),
        index: i,
        child: Tooltip(
          message: context.l10n.shellDragToReorder,
          triggerMode: TooltipTriggerMode.manual,
          child: row(i, ordered[i]),
        ),
      ),
    );
  }
}

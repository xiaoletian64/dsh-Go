// Display preferences only. Never reorder the catalog or the saved profile:
// their first entries can be used for automatic model selection.

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'host_display_order.dart';

/// Null orders the custom channels; a route id orders models within that channel.
final providerOrderProvider = NotifierProvider.family<ProviderOrder, List<String>, String?>(ProviderOrder.new);

/// A per-host display preference. Search and automatic model selection still
/// see the complete catalog.
final hiddenModelsProvider = NotifierProvider.family<HostDisplayOrder, List<String>, String>(
  (route) => HostDisplayOrder('hidden_models', route: route),
);

class ProviderOrder extends HostDisplayOrder {
  ProviderOrder(String? route) : super('provider_order', route: route);
}

List<T> inProviderOrder<T>(List<T> items, List<String> order, String Function(T) id) =>
    inDisplayOrder(items, order, id);

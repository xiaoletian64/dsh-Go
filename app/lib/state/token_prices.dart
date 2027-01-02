import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hosts_state.dart';
import 'usage_state.dart';

typedef TokenPriceKey = ({HostRef host, String provider, String model});

/// The selected model may change mid-chat. Estimate only if every billed
/// request has a known, consistent route and the loaded history covers the
/// Host's counters. In particular, do not price older pages at today's model.
({String provider, String model})? measuredTokenRoute(Iterable<TurnTrace> turns, {SessionUsage? session}) {
  ({String provider, String model})? route;
  var sum = const TraceUsage();
  for (final turn in turns) {
    for (final span in turn.spans) {
      if (span.kind != TraceKind.model) continue;
      final provider = span.provider;
      final model = span.model;
      if (provider == null || provider.isEmpty || model == null || model.isEmpty || span.usage == null) return null;
      final current = (provider: provider, model: model);
      if (route != null && current != route) return null;
      route = current;
    }
    sum += turn.usage;
  }
  if (session != null &&
      (session.uncachedInput != sum.uncachedInput ||
          session.cacheRead != sum.cacheRead ||
          session.cacheWrite != sum.cacheWrite ||
          session.output != sum.output)) {
    return null;
  }
  return route;
}

String _key(TokenPriceKey route) =>
    'token_pricing.${jsonEncode([route.host.kind.name, route.host.id, route.provider, route.model])}';

final tokenPriceProvider = FutureProvider.autoDispose.family<TokenPricing?, TokenPriceKey>((ref, route) async {
  final prefs = await SharedPreferences.getInstance();
  if (prefs.getStringList(_key(route)) case [final currency, final input, final hit, final output]) {
    return TokenPricing(
      currency: currency,
      inputPerMillion: double.parse(input),
      cacheHitPerMillion: double.parse(hit),
      outputPerMillion: double.parse(output),
    );
  }
  return knownPricing['${route.provider}/${route.model}'];
});

Future<bool> saveTokenPrice(TokenPriceKey route, TokenPricing? price) async {
  final prefs = await SharedPreferences.getInstance();
  if (price == null) return prefs.remove(_key(route));
  return prefs.setStringList(_key(route), [
    price.currency,
    price.inputPerMillion.toString(),
    price.cacheHitPerMillion.toString(),
    price.outputPerMillion.toString(),
  ]);
}

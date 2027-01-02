import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hosts_state.dart';

/// Orders UI entries on one host, without changing the source catalog.
class HostDisplayOrder extends Notifier<List<String>> {
  HostDisplayOrder(this._namespace, {this.route, this.keepMissing = false});

  final String _namespace;
  final String? route;
  final bool keepMissing;
  late String _key;
  int _revision = 0;
  Future<void> _pending = Future.value();

  @override
  List<String> build() {
    final host = ref.watch(activeHostProvider);
    final key = _key = '$_namespace.${jsonEncode([host.kind.name, host.id, route])}';
    final revision = ++_revision;
    _pending = _pending.then((_) async {
      try {
        final ids = (await SharedPreferences.getInstance()).getStringList(key);
        if (ref.mounted && revision == _revision && ids != null) state = ids;
      } catch (_) {
        // Keep the original order if preferences are unavailable.
      }
    });
    return const [];
  }

  /// A temporarily unavailable plugin keeps its place when its neighbors move.
  List<String> _merge(List<String> ids, List<String> previous) {
    if (!keepMissing || ids.isEmpty || previous.isEmpty) return ids;
    final visible = ids.toSet();
    var i = 0;
    return [for (final key in previous.toSet()) visible.contains(key) ? ids[i++] : key, ...ids.skip(i)];
  }

  Future<void> save(List<String> ids) {
    final key = _key;
    final revision = ++_revision;
    final order = List<String>.unmodifiable(ids);
    state = _merge(order, state);
    // Persist in gesture order. A host change can occur before the write
    // finishes, so use the captured key and never restore into another host.
    return _pending = _pending.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final next = keepMissing ? _merge(order, prefs.getStringList(key) ?? const []) : order;
        if (keepMissing && ref.mounted && revision == _revision && !listEquals(state, next)) state = next;
        await prefs.setStringList(key, next);
      } catch (_) {
        // The new order still works for this session.
      }
    });
  }
}

/// New entries keep their original positions. Absent entries are skipped.
List<T> inDisplayOrder<T>(List<T> items, List<String> order, String Function(T) id) {
  if (order.isEmpty) return items;
  final rank = {for (final (i, key) in order.indexed) key: i};
  final sorted = items.where((item) => rank.containsKey(id(item))).toList()
    ..sort((a, b) => rank[id(a)]!.compareTo(rank[id(b)]!));
  var i = 0;
  return [for (final item in items) rank.containsKey(id(item)) ? sorted[i++] : item];
}

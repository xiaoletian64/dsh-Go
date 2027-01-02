import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Local package names only. Listings, versions and trust labels always come
/// from the current catalog. An empty folder means saved without a group.
final marketBookmarksProvider =
    AsyncNotifierProvider<MarketBookmarks, Map<String, String>>(MarketBookmarks.new);

class MarketBookmarks extends AsyncNotifier<Map<String, String>> {
  static const _key = 'market.bookmarks.v1';

  @override
  Future<Map<String, String>> build() async {
    final raw = (await SharedPreferences.getInstance()).getString(_key);
    if (raw == null) return const {};
    return Map<String, String>.from(jsonDecode(raw) as Map);
  }

  Future<void> put(String package, String? folder) async {
    final prefs = await SharedPreferences.getInstance();
    final next = {...state.requireValue};
    if (folder == null) {
      next.remove(package);
    } else {
      next[package] = folder;
    }
    if (!await prefs.setString(_key, jsonEncode(next))) throw StateError('Failed to save bookmarks');
    if (ref.mounted) state = AsyncData(next);
  }
}

// Phone shortcuts and local display settings for the chat drawer.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'drawer_destination.dart';

class QuickPanelPrefs {
  const QuickPanelPrefs({
    this.swipe = true,
    this.items = defaultItems,
    this.showFeaturesButton = true,
    this.smallGroupIcons = false,
  });

  /// What an install that never chose anything lists.
  static const defaultItems = [DrawerDestination.plugins, DrawerDestination.engine, DrawerDestination.settings];

  /// A left swipe over the chat opens the panel.
  final bool swipe;

  /// What the panel lists, in order.
  final List<DrawerDestination> items;

  /// The separate 全部功能 shortcut at the bottom of the phone drawer.
  final bool showFeaturesButton;

  /// Shrink only the leading glyph in a folder, project or pinned group.
  final bool smallGroupIcons;

  /// There is a panel to pull: the swipe is on and it would list something.
  bool get available => swipe && items.isNotEmpty;

  QuickPanelPrefs copyWith({
    bool? swipe,
    List<DrawerDestination>? items,
    bool? showFeaturesButton,
    bool? smallGroupIcons,
  }) => QuickPanelPrefs(
    swipe: swipe ?? this.swipe,
    items: items ?? this.items,
    showFeaturesButton: showFeaturesButton ?? this.showFeaturesButton,
    smallGroupIcons: smallGroupIcons ?? this.smallGroupIcons,
  );
}

class QuickPanelController extends Notifier<QuickPanelPrefs> {
  static const swipeKey = 'quick_panel_swipe';
  static const itemsKey = 'quick_panel_items';
  static const featuresButtonKey = 'drawer_features_button';
  static const smallGroupIconsKey = 'drawer_small_group_icons';

  late Future<void> _loaded;

  @override
  QuickPanelPrefs build() {
    _loaded = _load();
    return const QuickPanelPrefs();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted) return;
      final stored = prefs.getStringList(itemsKey);
      state = QuickPanelPrefs(
        swipe: prefs.getBool(swipeKey) ?? true,
        showFeaturesButton: prefs.getBool(featuresButtonKey) ?? true,
        smallGroupIcons: prefs.getBool(smallGroupIconsKey) ?? false,
        // An id no destination answers to (one that was removed) is dropped.
        items: stored == null
            ? QuickPanelPrefs.defaultItems
            : {for (final id in stored) ?DrawerDestination.values.asNameMap()[id]}.toList(),
      );
    } catch (_) {
      // No preferences backend: the defaults, for this run.
    }
  }

  Future<void> setSwipe(bool on) => _setSwitch(swipeKey, on, () => state.copyWith(swipe: on));

  Future<void> setShowFeaturesButton(bool on) =>
      _setSwitch(featuresButtonKey, on, () => state.copyWith(showFeaturesButton: on));

  Future<void> setSmallGroupIcons(bool on) =>
      _setSwitch(smallGroupIconsKey, on, () => state.copyWith(smallGroupIcons: on));

  /// Applies after the stored values are in, so a late load can't undo a
  /// change made right after launch.
  Future<void> _setSwitch(String key, bool on, QuickPanelPrefs Function() update) async {
    await _loaded;
    if (!ref.mounted) return;
    state = update();
    try {
      await (await SharedPreferences.getInstance()).setBool(key, on);
    } catch (_) {
      // Kept for this run only.
    }
  }

  Future<void> setItems(List<DrawerDestination> items) async {
    await _loaded;
    if (!ref.mounted) return;
    state = state.copyWith(items: List.unmodifiable(items));
    try {
      await (await SharedPreferences.getInstance()).setStringList(itemsKey, [for (final d in items) d.name]);
    } catch (_) {
      // Kept for this run only.
    }
  }
}

final quickPanelProvider = NotifierProvider<QuickPanelController, QuickPanelPrefs>(QuickPanelController.new);

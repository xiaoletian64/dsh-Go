// What the person chose about the wide-screen columns (sidebar unfolded,
// detail panel shown), kept across launches, and the one 对话详情 tab shared
// by the page, the sheet and the panel.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'session_tab.dart';

/// Only the initial state is fixed. The panel can still be toggled in a chat.
enum DetailPanelStart {
  remember,
  expanded,
  collapsed;

  bool resolve(bool last) => switch (this) {
    remember => last,
    expanded => true,
    collapsed => false,
  };
}

/// The person's choices for wide windows. Both start unfolded.
class LayoutPrefs {
  const LayoutPrefs({
    this.sidebarOpen = true,
    this.panelOpen = true,
    this.panelStart = DetailPanelStart.remember,
    this.compactColumns = false,
    this.loaded = false,
  });

  /// The conversation list unfolds into a sidebar when it fits.
  final bool sidebarOpen;

  /// 对话详情 stays open beside the chat.
  final bool panelOpen;
  final DetailPanelStart panelStart;
  final bool compactColumns;

  /// The stored values are in (until then, the defaults show).
  final bool loaded;

  LayoutPrefs copyWith({
    bool? sidebarOpen,
    bool? panelOpen,
    DetailPanelStart? panelStart,
    bool? compactColumns,
    bool? loaded,
  }) => LayoutPrefs(
    sidebarOpen: sidebarOpen ?? this.sidebarOpen,
    panelOpen: panelOpen ?? this.panelOpen,
    panelStart: panelStart ?? this.panelStart,
    compactColumns: compactColumns ?? this.compactColumns,
    loaded: loaded ?? this.loaded,
  );

  @override
  bool operator ==(Object other) =>
      other is LayoutPrefs &&
      other.sidebarOpen == sidebarOpen &&
      other.panelOpen == panelOpen &&
      other.panelStart == panelStart &&
      other.compactColumns == compactColumns &&
      other.loaded == loaded;

  @override
  int get hashCode => Object.hash(sidebarOpen, panelOpen, panelStart, compactColumns, loaded);
}

class LayoutPrefsController extends Notifier<LayoutPrefs> {
  static const sidebarKey = 'layout_sidebar_open';
  static const panelStartKey = 'layout_detail_panel_start';
  static const panelKey = 'layout_detail_panel_open';
  static const compactColumnsKey = 'layout_compact_columns';

  late Future<void> _loaded;

  @override
  LayoutPrefs build() {
    _loaded = _load();
    return const LayoutPrefs();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted) return;
      final start = DetailPanelStart.values.asNameMap()[prefs.getString(panelStartKey)] ?? DetailPanelStart.remember;
      state = LayoutPrefs(
        sidebarOpen: prefs.getBool(sidebarKey) ?? true,
        panelOpen: start.resolve(prefs.getBool(panelKey) ?? true),
        panelStart: start,
        compactColumns: prefs.getBool(compactColumnsKey) ?? false,
        loaded: true,
      );
    } catch (_) {
      // No preferences backend: the defaults, for this run.
      if (ref.mounted) state = state.copyWith(loaded: true);
    }
  }

  // Resolve against the latest state, including other taps queued during startup.
  Future<void> _change(
    LayoutPrefs Function(LayoutPrefs) apply,
    Future<void> Function(SharedPreferences, LayoutPrefs) persist,
  ) async {
    await _loaded;
    if (!ref.mounted) return;
    final next = apply(state);
    state = next;
    try {
      await persist(await SharedPreferences.getInstance(), next);
    } catch (_) {
      // Kept for this run only.
    }
  }

  Future<void> setCompactColumns(bool on) =>
      _change((s) => s.copyWith(compactColumns: on), (prefs, s) => prefs.setBool(compactColumnsKey, s.compactColumns));

  Future<void> setSidebarOpen(bool open) =>
      _change((s) => s.copyWith(sidebarOpen: open), (prefs, s) => prefs.setBool(sidebarKey, s.sidebarOpen));

  Future<void> _setPanel([bool? open]) =>
      _change((s) => s.copyWith(panelOpen: open ?? !s.panelOpen), (prefs, s) => prefs.setBool(panelKey, s.panelOpen));

  Future<void> setPanelOpen(bool open) => _setPanel(open);

  Future<void> togglePanel() => _setPanel();

  Future<void> setPanelStart(DetailPanelStart start) => _change(
    (s) => s.copyWith(panelStart: start),
    (prefs, s) => Future.wait([
      prefs.setString(panelStartKey, start.name),
      if (start == DetailPanelStart.remember) prefs.setBool(panelKey, s.panelOpen),
    ]),
  );

  void enterConversation() {
    final open = state.panelStart.resolve(state.panelOpen);
    if (open != state.panelOpen) state = state.copyWith(panelOpen: open);
  }
}

final layoutPrefsProvider = NotifierProvider<LayoutPrefsController, LayoutPrefs>(LayoutPrefsController.new);

/// The 对话详情 tab on screen. One value for every form the detail takes, so
/// folding a sheet into the panel, or reopening the panel, keeps the tab.
class SessionDetailTabController extends Notifier<SessionTab> {
  @override
  SessionTab build() => SessionTab.trajectory;

  void select(SessionTab tab) {
    if (state != tab) state = tab;
  }
}

final sessionDetailTabProvider = NotifierProvider<SessionDetailTabController, SessionTab>(
  SessionDetailTabController.new,
);

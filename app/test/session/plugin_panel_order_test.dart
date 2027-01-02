import 'package:dsh_app/plugins/native/native_model.dart';
import 'package:dsh_app/plugins/native/native_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/plugins/native/native_panel.dart';
import 'package:dsh_app/ui/session/conversation_panel.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';

class _Host extends ActiveHostController {
  @override
  HostRef build() => const HostRef.ssh('same');
  @override
  void select(HostRef host) => state = host;
}

class _Plugins extends ConversationPaneController {
  @override
  String build() => ConversationPanel.plugins;
}

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('rapid reorders before loading preserve hidden panels and a switch does not borrow the old order', () async {
    SharedPreferences.setMockInitialValues({
      'plugin_panel_order.["ssh","same",null]': ['a', 'hidden', 'b', 'c'],
    });
    ProviderContainer start() => ProviderContainer.test(overrides: [activeHostProvider.overrideWith(_Host.new)]);
    final app = start();
    final order = conversationPluginOrderProvider;
    final first = app.read(order.notifier).save(['b', 'c', 'a']);
    final last = app.read(order.notifier).save(['c', 'a', 'b']);
    app.read(activeHostProvider.notifier).select(const HostRef.relay('same'));
    expect(app.read(order), isEmpty);
    await Future.wait([first, last]);
    expect(app.read(order), isEmpty);
    final restarted = start();
    restarted.read(order);
    await Future<void>.delayed(Duration.zero);
    expect(restarted.read(order), ['c', 'hidden', 'a', 'b']);
    await restarted.read(order.notifier).save([]);
    expect(restarted.read(order), isEmpty);
  });

  testWidgets('long press orders the plugin chips per host without switching the selected panel', (t) async {
    const all = [
      NativePanel(package: 'a', id: 'qa', title: '验收', placement: {DshGoPanel.chatPanel}),
      NativePanel(package: 'a', id: 'tasks', title: '任务', placement: {DshGoPanel.sessionTab}),
      NativePanel(package: 'b', id: 'qa', title: '成本', placement: {DshGoPanel.features}),
    ];
    var panels = all;
    Future<ProviderContainer> open() async {
      await t.pumpWidget(
        testApp(
          Scaffold(
            body: ConversationPanel(sessionId: 's1', onOpen: (_) {}),
          ),
          overrides: [
            ...ChatHarness(session: 's1').overrides,
            activeHostProvider.overrideWith(_Host.new),
            nativeBridgeProvider.overrideWithValue(null),
            nativePanelsProvider.overrideWith((ref) => panels),
            conversationPaneProvider.overrideWith(_Plugins.new),
          ],
        ),
      );
      await pumpFrames(t);
      return ProviderScope.containerOf(t.element(find.byType(ConversationPanel)));
    }

    Finder chip(String label) => find.byWidgetPredicate((w) => w is PanelChip && w.label == label);
    List<String> order() {
      final chips = t.widgetList<PanelChip>(find.byType(PanelChip)).toList();
      chips.sort((a, b) => t.getCenter(chip(a.label)).dx.compareTo(t.getCenter(chip(b.label)).dx));
      return [for (final item in chips) item.label];
    }

    Future<void> moveBefore(String from, String to) async {
      final start = t.getCenter(chip(from));
      final step = (t.getCenter(chip(to)) - start) / 12;
      final finger = await t.startGesture(start);
      await t.pump(const Duration(milliseconds: 650));
      for (var i = 0; i < 12; i++) {
        await finger.moveBy(step);
        await t.pump(const Duration(milliseconds: 16));
      }
      await finger.up();
      await pumpFrames(t);
    }

    final container = await open();
    expect(order(), ['验收', '任务', '成本']);
    await moveBefore('成本', '验收');
    expect(order(), ['成本', '验收', '任务']);
    expect(t.widget<NativePanelView>(find.byType(NativePanelView)).panel.id, 'qa');
    expect(t.widget<PanelChip>(chip('验收')).selected, isTrue);
    await t.tap(chip('任务'));
    await pumpFrames(t);
    final selected = t.element(find.byType(NativePanelView));
    panels = [all[1]];
    container.invalidate(nativePanelsProvider);
    await pumpFrames(t);
    expect(find.byType(PanelChip), findsNothing);
    expect(t.element(find.byType(NativePanelView)), same(selected));
    panels = all.skip(1).toList();
    container.invalidate(nativePanelsProvider);
    await pumpFrames(t);
    expect(order(), ['成本', '任务']);
    expect(t.element(find.byType(NativePanelView)), same(selected));
    await moveBefore('任务', '成本');
    expect(order(), ['任务', '成本']);
    panels = all;
    container.invalidate(nativePanelsProvider);
    await pumpFrames(t);
    expect(order(), ['任务', '验收', '成本']);
    expect(t.widget<PanelChip>(chip('任务')).selected, isTrue);
    container.read(activeHostProvider.notifier).select(const HostRef.relay('same'));
    await pumpFrames(t);
    expect(order(), ['验收', '任务', '成本']);
    container.read(activeHostProvider.notifier).select(const HostRef.ssh('same'));
    await pumpFrames(t);
    expect(order(), ['任务', '验收', '成本']);
    await t.pumpWidget(const SizedBox());
    await open();
    expect(order(), ['任务', '验收', '成本']);
  });
}

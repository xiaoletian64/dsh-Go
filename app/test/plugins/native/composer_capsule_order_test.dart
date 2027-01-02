import 'package:dsh_app/plugins/native/native_model.dart';
import 'package:dsh_app/plugins/native/native_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/plugins/native/composer_capsules.dart';
import 'package:dsh_app/ui/settings/interface_page.dart';
import 'package:dsh_app/ui_config/ui_config.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../chat/support/harness.dart';
import '../../engine_settings/support.dart' as engine;
import 'composer_bar_test.dart' show bar, capsuleLabels;
import 'support.dart';

const _quick = [UiQuickAction(label: '模板', action: UiSendAction('text'))];

FakeBridge _bridge({int count = 3}) => FakeBridge(
  contributions([
    for (final label in ['A', 'B', 'C', 'D', 'E', 'F', 'G', 'H'].take(count))
      plugin(
        'tool-${label.toLowerCase()}',
        composer: [
          {'id': 'tap', 'label': label},
        ],
      ),
  ]),
);

Future<ProviderContainer> _show(WidgetTester t, FakeBridge bridge, {List<UiQuickAction> quick = _quick}) async {
  await t.pumpWidget(bar(bridge, quick: quick));
  await pumpFrames(t);
  return ProviderScope.containerOf(t.element(find.byType(ComposerCapsuleRow)));
}

Future<void> _move(WidgetTester t, String from, String to) async {
  final start = t.getCenter(find.text(from));
  final step = (t.getCenter(find.text(to)) - start) / 12;
  final finger = await t.startGesture(start);
  await t.pump(const Duration(milliseconds: 650));
  for (var i = 0; i < 12; i++) {
    await finger.moveBy(step);
    await t.pump(const Duration(milliseconds: 16));
  }
  await finger.up();
  await pumpFrames(t);
}

Future<void> _toggle(WidgetTester tester, String label) async {
  final tile = find.text(label);
  await tester.scrollUntilVisible(tile, 360, scrollable: find.byType(Scrollable).first);
  await tester.pump();
  await tester.tap(tile);
  await pumpFrames(tester);
}

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('drag by stable plugin id, preserve hidden actions and keep ui.json first after a restart', (t) async {
    usePhoneView(t);
    final bridge = _bridge();
    final app = await _show(t, bridge);
    expect(capsuleLabels(t), ['模板', 'A', 'B', 'C']);
    await _move(t, 'C', 'A');
    expect(bridge.invocations, isEmpty);
    expect(capsuleLabels(t), ['模板', 'C', 'A', 'B']);

    final surfaces = app.read(nativeSurfacePrefsProvider.notifier);
    await surfaces.set(HostRef.local, 'tool-a', NativeSurface.composerActions, false);
    await pumpFrames(t);
    expect(capsuleLabels(t), ['模板', 'C', 'B']);
    await _move(t, 'B', 'C');
    await surfaces.set(HostRef.local, 'tool-a', NativeSurface.composerActions, true);
    await pumpFrames(t);
    expect(capsuleLabels(t), ['模板', 'B', 'A', 'C']);
    expect(bridge.invocations, isEmpty);
    await t.tap(find.text('A'));
    await pumpFrames(t);
    expect(bridge.invocations.single.pkg, 'tool-a');
    expect(capsuleLabels(t), ['模板', 'B', 'A', 'C']);

    await t.pumpWidget(const SizedBox.shrink());
    final restarted = await _show(t, _bridge());
    expect(capsuleLabels(t), ['模板', 'B', 'A', 'C']);
    final hosts = restarted.read(activeHostProvider.notifier);
    hosts.select(const HostRef.ssh('other'));
    await pumpFrames(t);
    expect(capsuleLabels(t), ['模板', 'A', 'B', 'C']);
    hosts.select(HostRef.local);
    await pumpFrames(t);
    expect(capsuleLabels(t), ['模板', 'B', 'A', 'C']);
    expect(t.takeException(), isNull);
  });

  testWidgets('an ordinary horizontal swipe scrolls instead of dragging or invoking a button', (t) async {
    usePhoneView(t);
    t.view.physicalSize = const Size(640, 1440);
    final bridge = _bridge(count: 8);
    final app = await _show(t, bridge, quick: const []);
    await t.drag(find.text('D'), const Offset(-155, 0));
    await pumpFrames(t);
    expect(t.getTopLeft(find.text('A')).dx, lessThan(0));
    expect(find.text('H').hitTestable(), findsOneWidget);
    expect(app.read(composerCapsuleOrderProvider), isEmpty);
    expect(bridge.invocations, isEmpty);
  });

  testWidgets('switching hosts during a drag retires the old gesture', (t) async {
    usePhoneView(t);
    final bridge = _bridge();
    final app = await _show(t, bridge);
    final finger = await t.startGesture(t.getCenter(find.text('C')));
    await t.pump(const Duration(milliseconds: 650));
    await finger.moveTo(t.getCenter(find.text('A')));
    await t.pump(const Duration(milliseconds: 150));
    app.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    await pumpFrames(t);
    await finger.up();
    await pumpFrames(t);
    expect(capsuleLabels(t), ['模板', 'A', 'B', 'C']);
    expect(app.read(composerCapsuleOrderProvider), isEmpty);
    expect(bridge.invocations, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('equal widths share the strip with fixed shortcuts and survive a recent-first change', (t) async {
    await engine.pumpPage(
      t,
      const InterfacePage(),
      overrides: engine.engineOverrides(DshClient.withCarrier(engine.FakeSettingsHost())),
    );
    await _toggle(t, '等宽排列快捷胶囊');
    await _toggle(t, '最近用过的插件胶囊靠前');
    await t.pumpWidget(const SizedBox.shrink());
    final app = await _show(t, _bridge(count: 2));
    final row = find.byType(ComposerCapsuleRow);
    final buttons = find.byType(ComposerCapsule);
    expect(buttons, findsNWidgets(3));
    final width = (t.getSize(row).width - 2 * CapsuleMetrics.gap) / 3;
    for (var i = 0; i < 3; i++) {
      expect(t.getSize(buttons.at(i)).width, closeTo(width, 0.1));
    }
    await t.tap(find.text('B'));
    await pumpFrames(t);
    expect(capsuleLabels(t), ['模板', 'B', 'A']);
    app.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    await pumpFrames(t);
    expect(t.getSize(buttons.first).width, lessThan(width));
  });

  testWidgets('recent-first is opt-in and moves only the tapped plugin on this host', (t) async {
    await engine.pumpPage(
      t,
      const InterfacePage(),
      overrides: engine.engineOverrides(DshClient.withCarrier(engine.FakeSettingsHost())),
    );
    await _toggle(t, '最近用过的插件胶囊靠前');
    await t.pumpWidget(const SizedBox.shrink());
    final bridge = _bridge();
    final app = await _show(t, bridge);
    await _move(t, 'C', 'A');
    await t.tap(find.text('B'));
    await pumpFrames(t);
    expect(bridge.invocations.single.pkg, 'tool-b');
    expect(capsuleLabels(t), ['模板', 'B', 'C', 'A']);
    app.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    await pumpFrames(t);
    await t.tap(find.text('C'));
    await pumpFrames(t);
    expect(capsuleLabels(t), ['模板', 'A', 'B', 'C']);
    expect(t.takeException(), isNull);
  });
}

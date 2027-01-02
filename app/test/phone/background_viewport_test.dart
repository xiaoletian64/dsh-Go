import 'package:dsh_app/phone/phone_channel.dart';
import 'package:dsh_app/ui/phone/dnd_mode_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';
import 'support.dart';

Map<String, Object?> viewportStatus({
  Object? version = 1,
  Object? preset = 'portrait',
  bool device = false,
  bool deviceLandscape = false,
}) {
  final base = phoneStatus(a11y: true);
  return {
    ...base,
    'task': {'id': 8, 'active': true, 'app': 'Example'},
    'background': {
      ...(base['background'] as Map),
      'androidOk': true,
      'viewport': {
        'v': version,
        'preset': preset,
        if (device) 'device': true,
        if (deviceLandscape) 'deviceLandscape': true,
      },
    },
  };
}

void main() {
  test('only exact versioned native preset metadata enables the setting', () {
    expect(PhoneBackgroundViewport.fromMap({'v': 1, 'preset': 'landscape'}), PhoneBackgroundViewport.landscape);
    for (final input in <Map<Object?, Object?>>[
      {},
      {'v': 1.0, 'preset': 'landscape'},
      {'v': 2, 'preset': 'portrait'},
      {'v': 1, 'preset': 'square'},
      {'v': 1, 'preset': 'device'},
      {'v': 1, 'preset': 'deviceLandscape', 'device': true},
      {'v': '1', 'preset': 'portrait'},
    ]) {
      expect(PhoneBackgroundViewport.fromMap(input), isNull);
    }
  });

  testWidgets('#2195 a supported main screen viewport is saved for the next display only', (tester) async {
    final h = await pumpPhone(
      tester,
      const PhoneDndPage(),
      native: FakePhoneNative(status: viewportStatus(device: true)),
    );
    h.native!.calls.clear();
    await openPhoneFold(tester, 'phone-dnd-options');
    expect(find.byKey(const ValueKey('phone-viewport-deviceLandscape')), findsNothing);
    final option = find.byKey(const ValueKey('phone-viewport-device'));
    expect(option, findsOneWidget);
    await tester.ensureVisible(option);
    await tester.tap(option);
    await settlePhone(tester);
    expect(h.native!.callsOf('setBackgroundViewport').single.arguments, {'preset': 'device'});
    expect(phoneOf(tester).status.background.viewport?.name, 'device');
    expect(h.native!.methods, ['setBackgroundViewport', 'status']);
    expect(phoneOf(tester).status.task.active, isTrue);
    expect(option, findsOneWidget);
  });

  testWidgets('#620 preview uses the full display and a landscape selection only affects a new screen', (tester) async {
    final h = await pumpPhone(
      tester,
      const PhoneDndPage(),
      native: FakePhoneNative(status: viewportStatus(device: true, deviceLandscape: true)),
    );
    tester.view.display.size = const Size(1200, 2608);
    addTearDown(tester.view.display.resetSize);
    h.native!.calls.clear();
    await openPhoneFold(tester, 'phone-dnd-options');
    expect(find.text('720 × 1600'), findsOneWidget);
    expect(find.text('1600 × 720'), findsOneWidget);
    expect(find.text('≈ 1080 × 2347'), findsOneWidget);
    expect(find.text('≈ 2347 × 1080'), findsOneWidget);
    tester.view.display.size = const Size(2608, 1200);
    await settlePhone(tester);
    expect(find.text('≈ 2347 × 1080'), findsNWidgets(2));
    expect(h.native!.calls, isEmpty);
    final option = find.byKey(const ValueKey('phone-viewport-deviceLandscape'));
    await tester.ensureVisible(option);
    await tester.tap(option);
    await settlePhone(tester);
    expect(h.native!.callsOf('setBackgroundViewport').single.arguments, {'preset': 'deviceLandscape'});
    expect(phoneOf(tester).status.background.viewport, PhoneBackgroundViewport.deviceLandscape);
    expect(h.native!.methods, ['setBackgroundViewport', 'status']);
    expect(phoneOf(tester).status.task.active, isTrue);
  });

  testWidgets('only explicit selection saves and does not operate the running background task', (tester) async {
    final h = await pumpPhone(tester, const PhoneDndPage(), native: FakePhoneNative(status: viewportStatus()));
    expect(h.native!.methods, ['status', 'getPolicies', 'actionLog']);
    h.native!.calls.clear();
    expect(h.native!.callsOf('setBackgroundViewport'), isEmpty);
    await openPhoneFold(tester, 'phone-dnd-options');
    await tester.tap(find.byKey(const ValueKey('phone-viewport-landscape')));
    await settlePhone(tester);
    expect(h.native!.callsOf('setBackgroundViewport').single.arguments, {'preset': 'landscape'});
    expect(phoneOf(tester).status.background.viewport, PhoneBackgroundViewport.landscape);
    expect(h.native!.methods, ['setBackgroundViewport', 'status']);
    await tester.pump();
    expect(h.native!.callsOf('setBackgroundViewport'), hasLength(1));
    expect(find.byKey(const ValueKey('phone-viewport-device')), findsNothing);
    expect(phoneOf(tester).status.task.active, isTrue);
  });

  testWidgets('failed persistence leaves the old preset selected', (tester) async {
    final native = FakePhoneNative(status: viewportStatus())
      ..results['setBackgroundViewport'] = {'ok': false, 'reason': 'Viewport save refused'};
    final h = await pumpPhone(tester, const PhoneDndPage(), native: native);
    await openPhoneFold(tester, 'phone-dnd-options');
    await tester.tap(find.byKey(const ValueKey('phone-viewport-landscape')));
    await settlePhone(tester);
    expect(h.native!.callsOf('setBackgroundViewport'), hasLength(1));
    expect(phoneOf(tester).status.background.viewport, PhoneBackgroundViewport.portrait);
    expect(find.text('Viewport save refused'), findsOneWidget);
  });

  testWidgets('old native modules have no preset controls and receive no setter calls', (tester) async {
    final h = await pumpPhone(tester, const PhoneDndPage(), native: FakePhoneNative(status: phoneStatus(a11y: true)));
    await openPhoneFold(tester, 'phone-dnd-options');
    expect(find.byKey(const ValueKey('phone-viewport-portrait')), findsNothing);
    expect(find.byKey(const ValueKey('phone-viewport-landscape')), findsNothing);
    expect(h.native!.callsOf('setBackgroundViewport'), isEmpty);
  });
}

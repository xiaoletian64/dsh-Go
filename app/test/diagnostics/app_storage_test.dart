import 'package:dsh_app/diagnostics/diagnostics_channel.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/ui/settings/app_storage_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart';

void main() {
  const native = MethodChannel('dsh/diagnostics');
  const phone = MethodChannel('dsh/phone');
  Widget page(String os) => goldenApp(
    home: Scaffold(body: ListView(children: const [AppStorageSection()])),
    brightness: Brightness.light,
    overrides: [
      operatingSystemProvider.overrideWithValue(os),
      diagnosticsChannelProvider.overrideWithValue(const DiagnosticsChannel(native)),
    ],
  );

  testWidgets('open deleted files are an estimate and never added to the Android total', (tester) async {
    var held = 128 << 20;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(native, (call) async {
      expect(call.method, 'appStorage');
      return {'appBytes': 512 << 20, 'dataBytes': 1 << 30, 'cacheBytes': 4096, 'openDeletedBytes': held};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(native, null));
    await tester.pumpWidget(page('android'));
    await tester.pumpAndSettle();
    expect(find.textContaining('1.5 GiB'), findsOneWidget);
    expect(find.text('4.0 KiB'), findsOneWidget);
    expect(find.text('128.0 MiB'), findsOneWidget);
    expect(find.text(appL10n.diagnosticsStorageOpenDeleted), findsOneWidget);
    expect(find.textContaining(appL10n.diagnosticsStorageOpenDeletedHint), findsOneWidget);

    held = 0;
    await tester.tap(find.byTooltip(appL10n.pluginsRefresh));
    await tester.pumpAndSettle();
    expect(find.text(appL10n.diagnosticsStorageOpenDeleted), findsNothing);
    expect(find.textContaining(appL10n.diagnosticsStorageOpenDeletedHint), findsNothing);
  });

  testWidgets('Android storage includes cache once and opens app details only on tap', (tester) async {
    tester.view.physicalSize = const Size(320, 670);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final calls = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(native, (call) async {
      calls.add(call.method);
      expect(call.arguments, isNull);
      return {'appBytes': 512 << 20, 'dataBytes': 1 << 30, 'cacheBytes': 256 << 20};
    });
    messenger.setMockMethodCallHandler(phone, (call) async {
      calls.add(call.method);
      return true;
    });
    await tester.pumpWidget(page('android'));
    await tester.pumpAndSettle();
    expect(find.textContaining('1.5 GiB'), findsOneWidget);
    expect(find.text('512.0 MiB'), findsOneWidget);
    expect(find.text('1.0 GiB'), findsOneWidget);
    expect(find.text('256.0 MiB'), findsOneWidget);
    expect(find.text(appL10n.diagnosticsStorageOpenDeleted), findsNothing);
    expect(calls, ['appStorage']);
    await tester.tap(find.text(appL10n.phoneRestrictedOpenInfo));
    await tester.pumpAndSettle();
    expect(calls, ['appStorage', 'openAppDetails']);
    messenger.setMockMethodCallHandler(native, (call) async => throw PlatformException(code: 'unavailable'));
    await tester.tap(find.byTooltip(appL10n.pluginsRefresh));
    await tester.pumpAndSettle();
    expect(find.textContaining('1.5 GiB'), findsNothing);
    expect(find.text(appL10n.remoteUnavailable), findsOneWidget);
    expect(find.text(appL10n.phoneRestrictedOpenInfo), findsOneWidget);
  });

  testWidgets('other platforms do not call Android-only methods', (tester) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(native, (call) async {
      calls.add(call.method);
      return null;
    });
    for (final os in ['ios', 'ohos', 'windows', 'macos', 'linux']) {
      await tester.pumpWidget(page(os));
      await tester.pumpAndSettle();
      expect(find.byTooltip(appL10n.pluginsRefresh), findsNothing);
      expect(find.text(appL10n.phoneRestrictedOpenInfo), findsNothing);
    }
    expect(calls, isEmpty);
  });
}

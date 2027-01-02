import 'package:dsh_app/diagnostics/diagnostics_channel.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/ui/settings/diagnostics_page.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart';

void main() {
  const native = MethodChannel('dsh/diagnostics');

  Widget page(String os) => goldenApp(
    home: Scaffold(body: ListView(children: const [AppProcessMemorySection(), SizedBox(height: 1800)])),
    brightness: Brightness.light,
    overrides: [
      operatingSystemProvider.overrideWithValue(os),
      diagnosticsChannelProvider.overrideWithValue(const DiagnosticsChannel(native)),
    ],
  );

  testWidgets('one current Android sample, no polling and no stale totals after refresh', (tester) async {
    tester.view.physicalSize = const Size(320, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(native, (call) async {
      calls.add(call.method);
      return switch (calls.length) {
        1 => {
          'rssKb': 40960,
          'pssKb': 32768,
          'javaHeapKb': 2048,
          'nativeHeapKb': 1024,
          'graphicsKb': 0,
          'engineRssKb': 524288,
          'helpersRssKb': 20480,
        },
        2 => {'rssKb': 20480},
        _ => throw PlatformException(code: 'unavailable'),
      };
    });
    await tester.pumpWidget(page('android'));
    await tester.pumpAndSettle();
    expect(find.textContaining('PSS 32.0 MiB · RSS 40.0 MiB'), findsOneWidget);
    expect(find.textContaining('${appL10n.diagnosticsMemoryJava} 2.0 MiB'), findsOneWidget);
    expect(find.widgetWithText(InfoRow, appL10n.diagnosticsEngineRss), findsOneWidget);
    expect(find.text('512.0 MiB'), findsOneWidget);
    expect(find.widgetWithText(InfoRow, appL10n.diagnosticsHelpersRss), findsOneWidget);
    expect(find.text('20.0 MiB'), findsOneWidget);
    await tester.pump(const Duration(minutes: 1));
    await tester.drag(find.byType(ListView), const Offset(0, -1200));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, 2000));
    await tester.pumpAndSettle();
    expect(calls, ['appProcessMemory']);
    await tester.tap(find.byTooltip(appL10n.pluginsRefresh));
    await tester.pumpAndSettle();
    expect(find.text('RSS 20.0 MiB'), findsOneWidget);
    expect(find.textContaining('PSS 32.0'), findsNothing);
    expect(find.textContaining(appL10n.diagnosticsMemoryJava), findsNothing);
    expect(find.textContaining(appL10n.diagnosticsEngineRss), findsNothing);
    expect(find.textContaining(appL10n.diagnosticsHelpersRss), findsNothing);
    await tester.tap(find.byTooltip(appL10n.pluginsRefresh));
    await tester.pumpAndSettle();
    expect(find.text(appL10n.remoteUnavailable), findsOneWidget);
    expect(find.text('RSS 20.0 MiB'), findsNothing);
    expect(calls, hasLength(3));
  });

  testWidgets('other platforms do not query Android; a missing plugin reports no measurements', (tester) async {
    var calls = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(native, (call) async {
      calls++;
      throw MissingPluginException();
    });
    await tester.pumpWidget(page('ios'));
    await tester.pumpAndSettle();
    expect(calls, 0);
    expect(find.text(appL10n.diagnosticsMemoryTitle), findsNothing);
    expect(await const DiagnosticsChannel(native).appProcessMemory(), isEmpty);
  });
}

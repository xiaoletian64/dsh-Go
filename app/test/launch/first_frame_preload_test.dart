import 'dart:async';

import 'package:dsh_app/app_platform.dart';
import 'package:dsh_app/launch/launch_state.dart';
import 'package:dsh_app/launch/startup_trace.dart';
import 'package:dsh_app/main.dart' show preloadFirstFrame;
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/unknown_results.dart';
import 'package:dsh_app/wallpaper/wallpaper_import.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const hap = bool.fromEnvironment('DSH_OHOS_BUILD');

  testWidgets('a slow launch reply cannot block startup or cover the first page later', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final previous = StartupTrace.limit;
    final messenger = tester.binding.defaultBinaryMessenger;
    const launch = MethodChannel('dsh/launch');
    const runtime = MethodChannel('dsh/runtime');
    StartupTrace.limit = const Duration(milliseconds: 100);
    addTearDown(() {
      messenger.setMockMethodCallHandler(launch, null);
      if (hap) messenger.setMockMethodCallHandler(runtime, null);
      StartupTrace.limit = previous;
      StartupTrace.reset();
      LaunchController.resetGaveUp();
      LaunchController.active.value = null;
    });
    final reply = Completer<Map<String, Object?>>();
    var called = false;
    var releases = 0;
    messenger.setMockMethodCallHandler(launch, (call) async {
      if (call.method == 'done') releases++;
      if (call.method != 'begin') return null;
      called = true;
      return reply.future;
    });
    if (hap) {
      messenger.setMockMethodCallHandler(runtime, (call) => Completer<String>().future);
    }
    var started = false;
    final preload = preloadFirstFrame().then((_) => started = true);
    await tester.pump();
    expect(called, isTrue);
    expect(started, isFalse);
    await tester.pump(StartupTrace.limit);
    expect(started, isTrue);
    await preload;
    if (!hap && defaultTargetPlatform == TargetPlatform.android) expect(releases, 1);
    reply.complete({'active': true, 'sdk': 26, 'iconPx': 4, 'background': 0xFFFFFFFF});
    await tester.pump();
    expect(LaunchController.active.value, isNull);
  }, variant: TargetPlatformVariant({TargetPlatform.android, if (!hap) TargetPlatform.iOS}));

  if (hap) {
    test('a HAP reporting a Linux VM still uses HarmonyOS feature paths', () {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      expect(appOperatingSystem, 'ohos');
      expect(c.read(durableCallsHostProvider), isTrue);
      expect(c.read(attachmentPickerProvider), isA<OhosAttachmentPicker>());
      expect(WallpaperImport.videosHere, isFalse);
    });
  }
}

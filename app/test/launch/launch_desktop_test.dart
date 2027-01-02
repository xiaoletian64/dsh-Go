import 'dart:async';
import 'dart:io';

import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/launch/custom_launch.dart';
import 'package:dsh_app/launch/launch_state.dart';
import 'package:dsh_app/plugins/native/native_file_platform.dart';
import 'package:dsh_app/state/launch_screen_state.dart';
import 'package:dsh_app/state/wallpaper_state.dart';
import 'package:dsh_app/wallpaper/custom_wallpaper.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    final original = debugDesktop;
    debugDesktop = true;
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('desktop-launch-');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => dir.path);
    addTearDown(() async {
      LaunchController.active.value?.gone();
      debugDesktop = original;
      messenger.setMockMethodCallHandler(channel, null);
      await dir.delete(recursive: true);
    });
  });

  test('desktop accepts pictures only, mobile retains its native media picker', () {
    for (final desktop in [true, false]) {
      debugDesktop = desktop;
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final launch = container.read(launchImportProvider);
      expect(launch.platform, desktop ? isA<DesktopNativeFilePlatform>() : isA<MethodNativeFilePlatform>());
      expect(launch.videos, !desktop);
      expect(launch.maxPictureBytes, CustomLaunch.maxImageBytes);
      expect(container.read(wallpaperImportProvider).videos, !desktop);
    }
  });

  test('desktop stores selected media, displays an enabled launch picture and preserves choices on failure', () async {
    var file = File('test/wallpaper/fixtures/landscape.png');
    int? length;
    var cancel = false;
    final platform = DesktopNativeFilePlatform(
      picker: ({required multiple, required images}) async {
        expect(multiple, isFalse);
        expect(images, isTrue);
        if (cancel) return [];
        return [
          DesktopPickedFile(
            name: file.uri.pathSegments.last,
            path: file.path,
            length: length ?? file.lengthSync(),
            openRead: file.openRead,
          ),
        ];
      },
    );
    final container = ProviderContainer(overrides: [nativeFilePlatformProvider.overrideWithValue(platform)]);
    addTearDown(container.dispose);
    expect(await LaunchController.begin(), isNull);
    await container.read(customLaunchProvider.future);
    final launch = container.read(customLaunchProvider.notifier);
    expect(await launch.choose(), isNull);
    final saved = (await CustomLaunch.load())!;
    expect(saved.kind, LaunchMediaKind.image);
    expect(File(saved.path).readAsBytesSync(), file.readAsBytesSync());
    final active = (await LaunchController.begin())!;
    expect(active.native, isFalse);
    expect(active.snapshot.systemSplash, isFalse);
    expect(active.custom, saved);
    final opened = Completer<void>();
    if (active.media == null && !active.mediaFailed) {
      active.addListener(opened.complete);
      await opened.future;
      active.removeListener(opened.complete);
    }
    expect(active.media, isNotNull);
    active.firstFrame();
    expect(active.phase, LaunchPhase.playing);
    active.gone();

    file = File('test/wallpaper/fixtures/two_frames.gif');
    final wallpaper = container.read(customWallpaperProvider.notifier);
    expect(await wallpaper.choose(), isNull);
    final kept = (await CustomWallpaper.load())!;
    expect(kept.animated, isTrue);
    expect(File(kept.path).readAsBytesSync(), file.readAsBytesSync());
    length = CustomLaunch.maxImageBytes + 1;
    expect(await launch.choose(), LaunchImportProblem.tooLarge);
    length = CustomWallpaper.maxBytes + 1;
    expect(await wallpaper.choose(), LaunchImportProblem.tooLarge);
    cancel = true;
    expect(await launch.choose(), LaunchImportProblem.cancelled);
    expect(await wallpaper.choose(), LaunchImportProblem.cancelled);
    expect(await CustomLaunch.load(), saved);
    expect(await CustomWallpaper.load(), kept);
    await launch.use(false);
    expect(await LaunchController.begin(), isNull);
    await launch.use(true);
    debugDesktop = false;
    expect(await LaunchController.begin(), isNull);
  });
}

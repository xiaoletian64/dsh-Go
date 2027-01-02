import 'dart:io' show Platform;

/// The HAP target is known at build time, even when its Dart VM reports Linux.
String get appOperatingSystem => const bool.fromEnvironment('DSH_OHOS_BUILD') ? 'ohos' : Platform.operatingSystem;

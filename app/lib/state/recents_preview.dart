import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'android_features.dart';

/// Null when the OS has no separate Recents snapshot control.
final recentsPreviewHiddenProvider = AsyncNotifierProvider.autoDispose<RecentsVisibility, bool?>(
  () => RecentsVisibility('recentsPreviewHidden'),
);
final recentsTaskHiddenProvider = AsyncNotifierProvider.autoDispose<RecentsVisibility, bool?>(
  () => RecentsVisibility('recentsTaskHidden'),
);

class RecentsVisibility extends AsyncNotifier<bool?> {
  RecentsVisibility(this._method);
  final String _method;
  static const _app = OptionalMethodChannel('dsh/app');

  @override
  Future<bool?> build() async {
    if (ref.watch(operatingSystemProvider) != 'android') return null;
    return _app.invokeMethod<bool>(_method);
  }

  Future<bool> setHidden(bool hidden) async {
    try {
      final saved = await _app.invokeMethod<bool>(_method, hidden);
      if (saved != hidden) return false;
      if (ref.mounted) state = AsyncData(saved);
      return true;
    } on PlatformException {
      return false;
    }
  }
}

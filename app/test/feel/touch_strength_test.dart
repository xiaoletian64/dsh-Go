import 'package:dsh_app/feel/feel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('dsh/feel');

  setUp(() {
    SharedPreferences.setMockInitialValues({'feel.sounds': false});
    Feel.debugReset();
  });
  tearDown(() {
    Feel.debugReset();
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  test('strength reloads the native patterns and leaves unrelated feedback alone', () async {
    final patterns = <Map>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'patterns') patterns.add(call.arguments as Map);
      return call.method == 'probe' ? {'haptics': true, 'sounds': false} : null;
    });
    await Feel.load();
    final normal = patterns.single;
    for (final h in Haptic.values) {
      expect(normal[h.name], [for (final b in h.beats) b.wire]);
    }
    num tap() => ((patterns.last['tap'] as List).single as List)[1] as num;
    expect(tap(), .55);
    await Feel.set(Feel.prefs.value.copyWith(touchStrength: TouchStrength.light));
    expect(tap(), lessThan(.42));
    await Feel.set(Feel.prefs.value.copyWith(touchStrength: TouchStrength.strong));
    expect(tap(), greaterThanOrEqualTo(.85));
    for (final name in ['launch', 'stream', 'toolStart', 'question', 'success']) {
      expect(patterns.last[name], isNotNull);
      expect(patterns.last[name], normal[name]);
    }
    for (final pattern in patterns.last.values) {
      for (final beat in pattern as List) {
        expect((beat as List)[1], inInclusiveRange(0, 1));
      }
    }
    await Feel.set(Feel.prefs.value.copyWith(haptics: false));
    expect(patterns, hasLength(3), reason: 'changing the master switch keeps the cached patterns');
    Feel.debugReset();
    await Feel.load();
    expect(Feel.prefs.value.haptics, isFalse);
    expect(Feel.prefs.value.touchStrength, TouchStrength.strong);
    expect(patterns.last, patterns[2]);
  });

  test('phones without native patterns use the closest system feedback', () async {
    final vibrations = <Object?>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') vibrations.add(call.arguments);
      return null;
    });
    for (final strength in TouchStrength.values) {
      await Feel.set(FeelPrefs(touchStrength: strength, sounds: false));
      Feel.tap();
    }
    await Feel.set(Feel.prefs.value.copyWith(haptics: false));
    Feel.tap();
    expect(vibrations, [
      'HapticFeedbackType.selectionClick',
      'HapticFeedbackType.lightImpact',
      'HapticFeedbackType.heavyImpact',
    ]);
  });
}

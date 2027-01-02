import 'dart:convert';

import 'package:dsh_app/companion/companion_mind.dart';
import 'package:dsh_app/companion/companion_voice_source.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final failure in [true, false]) {
    test('#4413 setup finishes with ${failure ? 'an unavailable store' : 'one damaged companion record'}', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      SharedPreferences.setMockInitialValues({});
      const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      final data = {
        'deepseek_api_key': 'fixture',
        'provider_key_service': 'secondary',
        'companion_mind': failure ? '{}' : '{',
        'companion_mind_typed': jsonEncode(const CompanionMind.deepseek(apiKey: 'typed').toJson()),
      };
      var unavailable = failure;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        final args = call.arguments as Map;
        expect((args['options'] as Map)['resetOnError'], 'false');
        if (unavailable) throw PlatformException(code: 'InvalidKeyException');
        return call.method == 'readAll' ? Map.of(data) : data[args['key']];
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
      });
      final scope = ProviderContainer();
      addTearDown(scope.dispose);
      final controller = scope.read(settingsProvider.notifier);
      await controller.ready;
      expect(scope.read(settingsProvider).loaded, isTrue);
      if (failure) {
        expect(scope.read(settingsProvider).hasApiKey, isFalse);
        expect(calls, ['readAll', 'read']);
        unavailable = false;
        await controller.reloadCredentials();
      }
      final current = scope.read(settingsProvider);
      expect(current.apiKey, 'fixture');
      expect(current.customProviderIds, {'service'});
      expect(current.companionPicked, isNull);
      expect(current.companionTyped?.apiKey, 'typed');
      data.remove('companion_mind_typed');
      await controller.reloadCredentials();
      expect(scope.read(settingsProvider).companionTyped, isNull);
      expect(calls, failure ? ['readAll', 'read', 'readAll', 'readAll'] : ['readAll', 'readAll']);
    });
  }

  test('Android credentials and voice settings opt out of destructive recovery', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final operations = <(String, Object?)>[];
    var unavailable = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final options = (call.arguments as Map)['options'] as Map;
      operations.add((call.method, options['resetOnError']));
      if (unavailable) throw PlatformException(code: 'fixture-unavailable');
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    });

    final store = SecureSecretStore();
    await expectLater(store.read('fixture'), throwsA(isA<PlatformException>()));
    unavailable = false;
    await store.write('fixture', 'fixture');
    await store.read('fixture');
    await store.delete('fixture');
    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final voice = scope.read(companionVoiceSettingsProvider.notifier);
    final settings = await voice.ready();
    await voice.update(settings.copyWith(customHeaders: 'fixture'));
    expect(operations.map((op) => op.$1), ['read', 'write', 'read', 'delete', 'read', 'read', 'read', 'write']);
    expect(operations.map((op) => op.$2), everyElement('false'));
  });
}

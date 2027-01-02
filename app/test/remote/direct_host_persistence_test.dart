import 'package:dsh_app/remote/direct/direct_host.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/direct_hosts_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Vault extends MemorySecretStore {
  bool unavailable = false;

  @override
  Future<void> write(String key, String value) async {
    if (unavailable) throw StateError('vault unavailable');
    await super.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    if (unavailable) throw StateError('vault unavailable');
    await super.delete(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/shared_preferences');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final url = Uri.parse('https://fixture.invalid/dsh');
  late _Vault vault;
  late bool refuse;
  late ProviderContainer scope;
  DirectHosts hosts() => scope.read(directHostsProvider.notifier);

  Future<DirectHost> save(String name, {DirectHost? existing}) => hosts().saveSession(
    name: name,
    url: url,
    session: DshCookie(name: 'dummy', value: name, authority: url.authority),
    existing: existing,
  );

  setUp(() async {
    SharedPreferences.resetStatic();
    final stored = <String, Object>{};
    refuse = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getAll' || call.method == 'getAllWithParameters') return Map<String, Object>.of(stored);
      final args = call.arguments as Map;
      final key = args['key'] as String;
      if (refuse && key == 'flutter.${DirectHosts.prefsKey}') return false;
      if (call.method.startsWith('set')) {
        stored[key] = args['value'] as Object;
      } else if (call.method == 'remove') {
        stored.remove(key);
      } else {
        throw StateError(call.method);
      }
      return true;
    });
    vault = _Vault();
    scope = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(vault)]);
    await scope.read(directHostsProvider.future);
  });

  tearDown(() {
    scope.dispose();
    messenger.setMockMethodCallHandler(channel, null);
    SharedPreferences.resetStatic();
  });

  test('failed creation never reappears in the cached host list or on disk', () async {
    refuse = true;
    await expectLater(save('unlisted'), throwsStateError);
    expect(vault.values, isEmpty);
    scope.invalidate(directHostsProvider);
    expect(await scope.read(directHostsProvider.future), isEmpty);
    refuse = false;
    vault.unavailable = true;
    await expectLater(save('no session'), throwsStateError);
    await (await SharedPreferences.getInstance()).reload();
    scope.invalidate(directHostsProvider);
    expect(await scope.read(directHostsProvider.future), isEmpty);
  });

  for (final failure in ['preferences', 'vault']) {
    test('a $failure failure leaves the original login, active host and saved list usable', () async {
      final host = await save('original');
      final original = vault.values.values.single;
      final active = scope.read(activeHostProvider.notifier);
      await active.ready;
      active.select(HostRef.direct(host.id));
      refuse = failure == 'preferences';
      vault.unavailable = failure == 'vault';

      await expectLater(save('replacement', existing: host), throwsStateError);
      expect(vault.values.values.single == original, isTrue);
      await expectLater(hosts().remove(host), throwsStateError);
      expect(vault.values.values.single == original, isTrue);
      expect(scope.read(activeHostProvider), HostRef.direct(host.id));
      expect(scope.read(directHostsProvider).requireValue.single, same(host));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList(DirectHosts.prefsKey), hasLength(1));
      await prefs.reload();
      scope.invalidate(directHostsProvider);
      final restored = (await scope.read(directHostsProvider.future)).single;
      expect(restored.name, host.name);
      expect(restored.id, host.id);

      refuse = false;
      vault.unavailable = false;
      final edited = await save('retry', existing: restored);
      expect(edited.id, host.id);
      expect(vault.values.values.single != original, isTrue);
      await hosts().remove(edited);
      expect(scope.read(activeHostProvider), HostRef.local);
      expect(vault.values, isEmpty);
    });
  }
}

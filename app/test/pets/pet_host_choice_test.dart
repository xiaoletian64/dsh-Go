import 'package:dsh_app/pets/pet_pack.dart';
import 'package:dsh_app/pets/pet_prefs.dart';
import 'package:dsh_app/pets/pet_signals.dart';
import 'package:dsh_app/pets/pet_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui_config/ui_config.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Imported extends Fake implements PetPack {
  @override
  String get id => 'user-bird';
}

class _Packs extends UserPetsController {
  @override
  Future<List<PetPack>> build() async => [_Imported()];

  void uninstall() => state = const AsyncData([]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const keys = PetPrefsController.keys;

  Future<ProviderContainer> launch() async {
    final container = ProviderContainer(
      overrides: [
        uiOverridesProvider.overrideWith((ref) {
          final host = ref.watch(activeHostProvider);
          final id = switch (host.id) {
            'built' => 'pink-fish',
            'imported' => 'user-bird',
            'missing' => 'user-missing',
            'hide' => noPetId,
            _ => null,
          };
          return UiOverrides(
            host: host,
            config: UiConfig(pet: UiPetSpec(id: id, quiet: false)),
          );
        }),
        userPetsProvider.overrideWith(_Packs.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(petPrefsProvider.notifier).ready;
    await container.read(activeHostProvider.notifier).ready;
    return container;
  }

  test('only an opted-in installed suggestion changes the displayed pet (#4598)', () async {
    SharedPreferences.setMockInitialValues({keys.pack: defaultPetId, keys.quiet: true, keys.autoTuck: false});
    final c = await launch();
    final hosts = c.read(activeHostProvider.notifier);
    final prefs = c.read(petPrefsProvider.notifier);
    hosts.select(const HostRef.ssh('built'));
    expect(c.read(displayedPetIdProvider), defaultPetId);
    await prefs.setFollowHost(true);
    expect(c.read(displayedPetIdProvider), 'pink-fish');
    expect(c.read(petPrefsProvider).packId, defaultPetId);
    expect(c.read(petPrefsProvider).quiet, isTrue);
    expect(c.read(petPrefsProvider).autoTuck, isFalse);
    await prefs.setFollowHost(false);
    expect(c.read(displayedPetIdProvider), defaultPetId);
    await prefs.setFollowHost(true);
    hosts.select(const HostRef.ssh('imported'));
    await c.read(userPetsProvider.future);
    expect(c.read(displayedPetIdProvider), 'user-bird');
    (c.read(userPetsProvider.notifier) as _Packs).uninstall();
    expect(c.read(displayedPetIdProvider), defaultPetId);
    for (final host in [const HostRef.ssh('missing'), const HostRef.ssh('hide'), HostRef.local]) {
      hosts.select(host);
      expect(c.read(displayedPetIdProvider), defaultPetId);
    }
  });

  test('a manual choice cancels following, including after a cold start', () async {
    SharedPreferences.setMockInitialValues({
      keys.pack: defaultPetId,
      keys.followHost: true,
      ActiveHostController.prefsKey: const HostRef.ssh('built').encode(),
    });
    final c = await launch();
    expect(c.read(displayedPetIdProvider), 'pink-fish');
    await c.read(petPrefsProvider.notifier).setPack('whale-girl');
    expect(c.read(displayedPetIdProvider), 'whale-girl');
    final restored = await launch();
    expect(restored.read(petPrefsProvider).followHost, isFalse);
    expect(restored.read(displayedPetIdProvider), 'whale-girl');
    await restored.read(petPrefsProvider.notifier).setPack(noPetId);
    await restored.read(petPrefsProvider.notifier).setFollowHost(true);
    expect(restored.read(displayedPetIdProvider), noPetId);
  });
}

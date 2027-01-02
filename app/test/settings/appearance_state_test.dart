import 'package:dsh_app/state/appearance_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('selecting a theme during startup preserves the stored palette underneath it', () async {
    SharedPreferences.setMockInitialValues({'appearance.preset': 'amber', 'appearance.custom_color': 0xff446677});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(appearanceProvider.notifier).selectThemePack('paper');
    final appearance = container.read(appearanceProvider);
    expect(appearance.themePackId, 'paper');
    expect(appearance.presetId, 'amber');
    expect(appearance.customColor, 0xff446677);
  });

  test('concurrent color and theme changes agree with a fresh launch', () async {
    SharedPreferences.setMockInitialValues({});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final appearance = container.read(appearanceProvider.notifier);
    await Future.wait([appearance.selectCustom(0xff446677), appearance.selectThemePack('paper')]);

    final current = container.read(appearanceProvider);
    expect(current.source, AccentSource.custom);
    expect(current.customColor, 0xff446677);
    expect(current.themePackId, 'paper');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('appearance.accent_source'), current.source.name);
    expect(prefs.getInt('appearance.custom_color'), current.customColor);
    expect(prefs.getString('appearance.theme_pack'), current.themePackId);
  });

  test('late plugin cleanup leaves the next selected theme intact', () async {
    SharedPreferences.setMockInitialValues({});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final appearance = container.read(appearanceProvider.notifier);
    const previous = 'plugin:sample:blue';
    await appearance.selectThemePack(previous);
    await Future.wait([
      appearance.selectThemePack('paper'),
      appearance.clearStalePluginTheme(previous, clearSelection: true),
    ]);
    expect(container.read(appearanceProvider).themePackId, 'paper');
    expect((await SharedPreferences.getInstance()).getString('appearance.theme_pack'), 'paper');
  });
}

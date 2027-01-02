import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/provider_order_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Host extends ActiveHostController {
  @override
  HostRef build() => const HostRef.ssh('A');

  @override
  void select(HostRef host) => state = host;
}

void main() {
  test('unknown channels keep their places and archived ids are ignored', () {
    const items = ['official', 'one', 'fresh', 'two', 'three'];
    expect(inProviderOrder(items, const [], (s) => s), same(items));
    expect(inProviderOrder(items, const ['three', 'old', 'two', 'one'], (s) => s), [
      'official',
      'three',
      'fresh',
      'two',
      'one',
    ]);
  });

  test('the previous channel and model preference keys remain readable', () async {
    SharedPreferences.setMockInitialValues({
      'provider_order.["ssh","A",null]': ['secondary', 'primary'],
      'provider_order.["ssh","A","primary"]': ['large', 'small'],
    });
    final app = ProviderContainer.test(overrides: [activeHostProvider.overrideWith(_Host.new)]);
    final channels = providerOrderProvider(null);
    final models = providerOrderProvider('primary');
    app.read(channels);
    app.read(models);
    await Future<void>.delayed(Duration.zero);
    expect(app.read(channels), ['secondary', 'primary']);
    expect(app.read(models), ['large', 'small']);
  });

  test('order survives host changes and restart, even for matching route names', () async {
    SharedPreferences.setMockInitialValues({});
    ProviderContainer start() => ProviderContainer.test(overrides: [activeHostProvider.overrideWith(_Host.new)]);
    final app = start();
    final routes = providerOrderProvider(null);
    final models = providerOrderProvider('shared');
    final hidden = hiddenModelsProvider('shared');
    await app.read(hidden.notifier).save(['two']);
    expect(app.read(hiddenModelsProvider('other')), isEmpty);
    await app.read(routes.notifier).save(['shared', 'other']);
    await app.read(models.notifier).save(['two', 'one']);
    expect(app.read(providerOrderProvider('other')), isEmpty);
    app.read(activeHostProvider.notifier).select(const HostRef.relay('A'));
    expect(app.read(routes), isEmpty);
    expect(app.read(models), isEmpty);
    expect(app.read(hidden), isEmpty);
    await app.read(models.notifier).save(['one', 'two']);
    app.read(activeHostProvider.notifier).select(const HostRef.ssh('A'));
    for (final container in [app, start()]) {
      container.read(routes);
      container.read(models);
      container.read(hidden);
      await Future<void>.delayed(Duration.zero);
      expect(container.read(routes), ['shared', 'other']);
      expect(container.read(models), ['two', 'one']);
      expect(container.read(hidden), ['two']);
    }
  });
}

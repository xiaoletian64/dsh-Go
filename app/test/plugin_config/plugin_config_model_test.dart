import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/plugin_config/plugin_config_state.dart';
import 'package:dsh_app/ui/plugins/config/plugin_config_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart' show testCatalog;
import '../engine_settings/support.dart';
import 'plugin_config_memory.dart';
import 'support.dart';

MemoryPluginConfigApi _withPair({bool live = false, bool hidden = false}) => MemoryPluginConfigApi([
  MemoryPluginEntry(
    ns: 'translator',
    schema: fields({
      'verify': fields({
        'service': {
          'type': 'string',
          'meta': {'volatile': live, 'hidden': hidden},
        },
        'languageModel': {
          'type': 'string',
          'meta': {
            'volatile': live,
            'extra': {
              'dsh-go/model': {'providerField': 'service'},
            },
          },
        },
      }),
      'model': str(),
      'provider': str(),
    }),
    base: {
      'verify': {'service': 'legacy', 'languageModel': 'older'},
    },
  ),
]);

Future<ProviderContainer> _open(WidgetTester tester, MemoryPluginConfigApi api) async {
  await pumpPage(
    tester,
    const PluginConfigPage(ns: 'translator'),
    overrides: [...configOverrides(api), modelCatalogProvider.overrideWith((ref) async => testCatalog)],
    height: 1300,
  );
  return ProviderScope.containerOf(tester.element(find.byType(PluginConfigPage)));
}

void main() {
  testWidgets('a declared pair stages together, cancel is inert and reset restores both', (tester) async {
    final container = await _open(tester, _withPair());
    final row = find.text('选择模型');
    expect(row, findsOneWidget);
    PluginConfigState state() => container.read(pluginConfigProvider).requireValue!;
    final service = translator(['verify', 'service']);
    final model = translator(['verify', 'languageModel']);
    final calls = <int>[];
    final watcher = container.listen(pluginConfigProvider, (_, next) {
      calls.add(next.value!.draftOf('translator').length);
    });
    addTearDown(watcher.close);
    await tester.tap(row);
    await tester.pumpAndSettle();
    await tester.tap(find.text('V4 Pro'));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(state().draftOf('translator'), isEmpty);
    await tester.tap(row);
    await tester.pumpAndSettle();
    await tester.tap(find.text('V4 Pro'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存').last);
    await tester.pumpAndSettle();
    expect(state().settingsFor('translator').valueOf(service), 'deepseek-official');
    expect(state().settingsFor('translator').valueOf(model), 'deepseek-v4-pro');
    expect(state().draftOf('translator'), hasLength(2));
    await tester.tap(find.byKey(const ValueKey('plugin-model-reset:verify.languageModel')));
    await tester.pumpAndSettle();
    expect(state().draftOf('translator'), isEmpty);
    expect(state().settingsFor('translator').valueOf(service), 'legacy');
    expect(state().settingsFor('translator').valueOf(model), 'older');
    expect(calls, isNot(contains(1)));
  });

  testWidgets('a live pair is applied in a single request with no pending draft', (tester) async {
    final api = _withPair(live: true);
    final container = await _open(tester, api);
    await tester.tap(find.text('选择模型'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('V4 Pro'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存').last);
    await tester.pumpAndSettle();

    expect(api.calls.where((call) => call.$1 == 'apply'), [('apply', 'translator')]);
    final state = container.read(pluginConfigProvider).requireValue!;
    final settings = state.settingsFor('translator');
    expect(settings.valueOf(translator(['verify', 'service'])), 'deepseek-official');
    expect(settings.valueOf(translator(['verify', 'languageModel'])), 'deepseek-v4-pro');
    expect(state.draftOf('translator'), isEmpty);
  });

  testWidgets('a hidden provider is never written through the picker', (tester) async {
    await _open(tester, _withPair(hidden: true));
    expect(find.text('选择模型'), findsNothing);
    expect(find.text('older'), findsOneWidget);
  });
}

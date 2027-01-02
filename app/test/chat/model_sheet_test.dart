// The model sheet: channel filter, model cards, the capsule effort selector.
// Behaviour, geometry (insets, equal cards, one dismissal handle) and goldens
// (light + dark). Regenerate with
// `flutter test --update-goldens test/chat/model_sheet_test.dart`.

import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/provider_order_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/empty_state.dart';
import 'package:dsh_app/ui/chat/model_sheet.dart';
import 'package:dsh_app/ui/chat/widgets/whale_tail.dart';
import 'package:dsh_app/ui/common/app_sheet.dart';
import 'package:dsh_app/ui/common/segmented_pill.dart';
import 'package:dsh_app/ui/common/sheet_title_bar.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';

const _off = ReasoningEffort('off', 'Off', null);
const _high = ReasoningEffort('high', 'High', null);

/// DeepSeek (two models with efforts) + OpenRouter (one without efforts).
final multiCatalog = ModelCatalog(
  defaultSelection: testCatalog.defaultSelection,
  routableProviders: const ['deepseek-official', 'openrouter'],
  groups: [
    ...testCatalog.groups,
    const ProviderGroup('openrouter', 'OpenRouter', [
      ModelInfo(provider: 'openrouter', id: 'moonshotai/kimi-k2', name: 'Kimi-K2', description: '长上下文，擅长写代码'),
      ModelInfo(
        provider: 'openrouter',
        id: 'z-ai/glm-4.6',
        name: 'GLM-4.6',
        description: '智谱的通用模型',
        efforts: [_off, _high],
        defaultEffort: 'high',
      ),
      ModelInfo(provider: 'openrouter', id: 'qwen/qwen3-coder', name: 'Qwen3-Coder', description: '阿里的代码模型'),
    ]),
  ],
  failures: const [],
);

const _low = ReasoningEffort('low', 'Low', null);
const _medium = ReasoningEffort('medium', 'Medium', null);
const _max = ReasoningEffort('max', 'Max', null);

/// DeepSeek + a custom provider whose models think but name no default
/// effort (what the pi-ai adapter lists for a hand-declared model).
final customCatalog = ModelCatalog(
  defaultSelection: testCatalog.defaultSelection,
  routableProviders: const ['deepseek-official', 'custom-mygw'],
  groups: [
    ...testCatalog.groups,
    const ProviderGroup('custom-mygw', 'My Gateway', [
      ModelInfo(provider: 'custom-mygw', id: 'qwen3-coder', name: 'Qwen3 Coder', efforts: [_off, _low, _medium, _high]),
      ModelInfo(provider: 'custom-mygw', id: 'glm-4.6', name: 'GLM 4.6', efforts: [_off, _high, _max]),
    ]),
  ],
  failures: const [],
);

/// More channels than one capsule row holds.
final crowdedCatalog = ModelCatalog(
  defaultSelection: testCatalog.defaultSelection,
  routableProviders: const [],
  groups: [
    ...multiCatalog.groups,
    for (final (id, name) in const [('siliconflow', 'SiliconFlow'), ('volcengine', '火山引擎方舟'), ('aliyun', '阿里云百炼')])
      ProviderGroup(id, name, [ModelInfo(provider: id, id: '$id-ds', name: 'DeepSeek-V4-Pro')]),
  ],
  failures: const [],
);

/// A third-party channel whose long names the user saw cut ("GPT 5.6 ···").
/// The name lane is only ~109 dp on a 390 dp phone: 16 on one line does not fit.
const longNameCatalog = ModelCatalog(
  defaultSelection: ModelSelection(provider: 'chatgpt', model: 'gpt-6-astra-pro'),
  routableProviders: ['chatgpt'],
  groups: [
    ProviderGroup('chatgpt', 'ChatGPT', [
      ModelInfo(provider: 'chatgpt', id: 'gpt-5.6-terra', name: 'GPT-5.6 Terra', description: '长上下文，擅长复杂推理'),
      ModelInfo(provider: 'chatgpt', id: 'gpt-6-astra', name: 'GPT-6 Astra', description: '新一代旗舰'),
      ModelInfo(provider: 'chatgpt', id: 'gpt-5.6-mini', name: 'GPT-5.6 Mini', description: '轻量快速'),
      ModelInfo(provider: 'chatgpt', id: 'gpt-6-astra-pro', name: 'GPT-6 Astra Pro', description: '代理与工具调用'),
    ]),
  ],
  failures: [],
);

/// #1627: a gateway's display names carry the price ("GLM-5.3 · x0.79"), a
/// custom channel's may be the full model id.
const priceTagCatalog = ModelCatalog(
  defaultSelection: ModelSelection(provider: 'gw', model: 'glm-5.3'),
  routableProviders: ['gw'],
  groups: [
    ProviderGroup('gw', 'Gateway', [
      ModelInfo(provider: 'gw', id: 'glm-5.3', name: 'GLM-5.3 · x0.79'),
      ModelInfo(provider: 'gw', id: 'qwen3-coder-480b', name: 'Qwen3-Coder-480B-A35B-Instruct · x1.20'),
    ]),
  ],
  failures: [],
);

ChatHarness _harness(ModelCatalog catalog, {ModelSelection? model}) => ChatHarness(
  session: model == null ? null : 's1',
  states: {if (model != null) 's1': ChatState(loading: false, model: model)},
  catalog: catalog,
);

Future<ChatHarness> _openSheet(
  WidgetTester tester,
  ChatHarness harness, {
  Brightness brightness = Brightness.light,
}) async {
  usePhoneView(tester);
  mockClipboard(tester);
  await tester.pumpWidget(testApp(const ChatScreen(), brightness: brightness, overrides: harness.overrides));
  await pumpFrames(tester, 6);
  await tester.tap(find.byType(TextField));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await tester.tap(find.byKey(const ValueKey('composer-model')));
  await pumpFrames(tester, 8);
  return harness;
}

/// Opens the sheet from a bare page, so a large-text test measures the sheet
/// itself rather than the chat shell behind it.
Future<void> _openSheetAlone(WidgetTester tester, ModelCatalog catalog, {double textScale = 1}) async {
  usePhoneView(tester);
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  mockClipboard(tester);
  await tester.pumpWidget(
    testApp(
      Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => showModelSheet(context, current: catalog.defaultSelection, onSelected: (_) {}),
              child: const Text('打开模型'),
            ),
          ),
        ),
      ),
      overrides: _harness(catalog).overrides,
    ),
  );
  await pumpFrames(tester, 4);
  await tester.tap(find.text('打开模型'));
  await pumpFrames(tester, 8);
}

Finder _card(String name) => find.ancestor(of: find.text(name), matching: find.byType(GlassSurface)).first;

ModelSelection? _picked(WidgetTester tester, ChatHarness harness) {
  final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
  return harness.session == null ? container.read(pendingModelProvider) : harness.controllers['s1']!.models.lastOrNull;
}

void main() {
  setUpAll(() async {
    await loadTestFonts();
    await WhaleSprites.load();
    chatClock = () => DateTime(2026, 10, 23, 15, 20);
  });

  testWidgets('a phone\'s model row keeps complete actionable speech', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.reset);
    final semantics = tester.ensureSemantics();
    final harness = ChatHarness(
      session: 's1',
      states: {'s1': const ChatState(loading: false, title: '修复登录页重复提交并补上连点测试')},
    );
    await tester.pumpWidget(testApp(const ChatScreen(), overrides: harness.overrides));
    await pumpFrames(tester);
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      tester.getSemantics(find.bySemanticsLabel('模型：V4 Pro，思考深度高')),
      isSemantics(isButton: true, hasTapAction: true),
    );
    semantics.dispose();
  });

  test('starting effort: the model\'s default, else 中, else the lowest that thinks', () {
    ModelInfo model(List<ReasoningEffort> efforts, {String? defaultEffort}) =>
        ModelInfo(provider: 'p', id: 'm', name: 'M', efforts: efforts, defaultEffort: defaultEffort);
    expect(startingEffort(model(const [])), isNull);
    expect(startingEffort(model(const [_off, _low, _high, _max], defaultEffort: 'high')), 'high');
    expect(startingEffort(model(const [_off, _low, _medium, _high])), 'medium');
    expect(startingEffort(model(const [_off, _high, _max])), 'high');
    expect(startingEffort(model(const [_low, _high])), 'low');
    expect(startingEffort(model(const [_off])), 'off');
    expect(
      startingEffort(model(const [_off, _medium], defaultEffort: 'max')),
      'medium',
      reason: 'a default the model does not list is ignored',
    );
  });

  test('short names drop the DeepSeek prefix', () {
    expect(shortModelName('DeepSeek-V4-Pro'), 'V4 Pro');
    expect(shortModelName('deepseek_v41_flash'), 'V41 Flash');
    expect(shortModelName('GLM-4.6'), 'GLM 4.6');
    expect(shortModelName('DeepSeek'), 'DeepSeek');
    // A relay's vendor/model id keeps only the model's own name.
    expect(shortModelName('deepseek/deepseek-v4.1-flash-1017-free'), 'V4.1 Flash 1017 Free');
    // Another vendor's path stays: two vendors' same-named models still read apart.
    expect(shortModelName('vendor-a/shared'), isNot(shortModelName('vendor-b/shared')));
  });

  group('behaviour', () {
    testWidgets('one route split across groups has one tab and all distinct models remain selectable', (tester) async {
      final catalog = ModelCatalog(
        defaultSelection: testCatalog.defaultSelection,
        routableProviders: testCatalog.routableProviders,
        groups: [
          ...testCatalog.groups,
          ProviderGroup('deepseek-official', 'DeepSeek', [
            testCatalog.groups.first.models.first,
            const ModelInfo(provider: 'deepseek-official', id: 'extra', name: 'Extra'),
          ]),
        ],
        failures: const [],
      );
      final harness = await _openSheet(tester, _harness(catalog));
      expect(find.text('DeepSeek'), findsOneWidget);
      expect(find.text('V4 Pro'), findsOneWidget);
      await tester.tap(find.text('Extra'));
      await pumpFrames(tester, 4);
      expect(_picked(tester, harness)?.model, 'extra');
      expect(catalog.groups, hasLength(2));
    });

    testWidgets('equal channel names with different route ids are distinguishable', (tester) async {
      final catalog = ModelCatalog(
        defaultSelection: testCatalog.defaultSelection,
        routableProviders: const ['a', 'b'],
        groups: [
          for (final route in ['a', 'b'])
            ProviderGroup(route, 'Proxy', [ModelInfo(provider: route, id: 'demo', name: 'Demo')]),
        ],
        failures: const [],
      );
      final harness = await _openSheet(tester, _harness(catalog));
      expect(find.text('Proxy · a'), findsOneWidget);
      await tester.tap(find.text('Proxy · b'));
      await pumpFrames(tester, 4);
      await tester.tap(find.text('Demo'));
      await pumpFrames(tester, 4);
      expect(_picked(tester, harness)?.provider, 'b');
    });

    testWidgets('hide and restore a model from search without changing the chat selection', (tester) async {
      final harness = await _openSheet(tester, _harness(multiCatalog));
      final before = _picked(tester, harness);
      Future<void> toggle(String action) async {
        await tester.tap(find.byTooltip('搜索模型'));
        await pumpFrames(tester, 4);
        await tester.enterText(find.byKey(const ValueKey('model-search')), 'V41');
        await tester.pump();
        expect(find.text('V41 Flash'), findsOneWidget);
        await tester.tap(find.byTooltip(action));
        await tester.pump();
        await tester.tap(find.byTooltip('返回'));
        await pumpFrames(tester, 5);
        expect(_picked(tester, harness), before);
      }

      await toggle('在模型列表中隐藏');
      expect(find.text('V41 Flash'), findsNothing);
      expect(find.text('V4 Pro'), findsOneWidget);
      await toggle('在模型列表中显示');
      expect(find.text('V41 Flash'), findsOneWidget);
    });

    testWidgets('model-first visibility is route-specific and the last hidden model can be restored', (tester) async {
      SharedPreferences.setMockInitialValues({});
      addTearDown(() => SharedPreferences.setMockInitialValues({}));
      final catalog = ModelCatalog(
        defaultSelection: testCatalog.defaultSelection,
        routableProviders: const ['deepseek-official', 'mirror'],
        groups: [
          ...testCatalog.groups,
          const ProviderGroup('mirror', 'Mirror', [
            ModelInfo(provider: 'mirror', id: 'deepseek-v4-pro', name: 'DeepSeek-V4-Pro'),
          ]),
        ],
        failures: const [],
      );
      final harness = await _openSheet(tester, _harness(catalog));
      final original = _picked(tester, harness);
      final app = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      await tester.tap(find.text('Mirror'));
      await pumpFrames(tester, 5);
      await tester.tap(find.byTooltip('搜索模型'));
      await pumpFrames(tester, 4);
      await tester.tap(find.text('按模型'));
      await pumpFrames(tester, 4);
      await tester.tap(find.text('DeepSeek-V4-Pro'));
      await pumpFrames(tester, 6);
      expect(find.byTooltip('在模型列表中隐藏'), findsNWidgets(2));
      await tester.tap(find.byTooltip('在模型列表中隐藏').last);
      await tester.pump();
      expect(app.read(hiddenModelsProvider('mirror')), ['deepseek-v4-pro']);
      expect(app.read(hiddenModelsProvider('deepseek-official')), isEmpty);
      await tester.tap(find.byTooltip('返回'));
      await pumpFrames(tester, 6);
      await tester.tap(find.text('在搜索中找回已隐藏的模型'));
      await pumpFrames(tester, 6);
      await tester.enterText(find.byKey(const ValueKey('model-search')), 'mirror');
      await tester.pump();
      await tester.tap(find.byTooltip('在模型列表中显示'));
      await tester.tap(find.byTooltip('返回'));
      await pumpFrames(tester, 6);
      expect(app.read(hiddenModelsProvider('mirror')), isEmpty);
      expect(find.text('V4 Pro'), findsOneWidget);
      expect(_picked(tester, harness), original);
    });

    testWidgets('search spans channels, clears and returns to the browsed channel without picking', (tester) async {
      final harness = await _openSheet(tester, _harness(multiCatalog));
      await tester.tap(find.text('OpenRouter'));
      await pumpFrames(tester, 4);
      await tester.tap(find.byTooltip('搜索模型'));
      await pumpFrames(tester, 4);
      final search = find.byKey(const ValueKey('model-search'));
      expect(tester.testTextInput.isVisible, isTrue);
      tester.view.viewInsets = const FakeViewPadding(bottom: 620);
      await tester.enterText(search, '  OFFICIAL   V41  ');
      await tester.pump();
      expect(find.text('V41 Flash'), findsOneWidget);
      expect(find.text('V4 Pro'), findsNothing);
      expect(find.text('Kimi K2'), findsNothing);
      expect(tester.getBottomLeft(find.text('V41 Flash')).dy, lessThan(844 - 310));
      await tester.enterText(search, 'not-a-model');
      await tester.pump();
      expect(find.text('没有匹配的模型'), findsOneWidget);
      await tester.tap(find.byTooltip('清除'));
      await tester.pump();
      expect(find.text('V4 Pro'), findsOneWidget);
      expect(find.text('Kimi K2'), findsOneWidget);
      await tester.tap(find.byTooltip('返回'));
      await pumpFrames(tester, 4);
      expect(search, findsNothing);
      expect(find.text('Kimi K2'), findsOneWidget);
      expect(find.text('V4 Pro'), findsNothing);
      expect(_picked(tester, harness), isNull);
    });

    testWidgets('search by model id selects across channels and keeps the supported effort', (tester) async {
      final harness = await _openSheet(tester, _harness(multiCatalog));
      await tester.tap(find.byTooltip('搜索模型'));
      await pumpFrames(tester, 4);
      await tester.enterText(find.byKey(const ValueKey('model-search')), 'Z-AI/GLM');
      await tester.pump();
      expect(find.text('OpenRouter · z-ai/glm-4.6'), findsOneWidget);
      expect(find.text('Kimi K2'), findsNothing);
      await tester.tap(find.text('GLM 4.6'));
      await pumpFrames(tester, 4);
      expect(tester.testTextInput.isVisible, isFalse);
      expect(find.text('思考深度'), findsOneWidget);
      expect(_picked(tester, harness)?.provider, 'openrouter');
      expect(_picked(tester, harness)?.model, 'z-ai/glm-4.6');
      expect(_picked(tester, harness)?.reasoningEffort, 'high');
    });

    testWidgets('search keeps same-name models distinct and matches localized channel names', (tester) async {
      final harness = await _openSheet(tester, _harness(crowdedCatalog));
      await tester.tap(find.byTooltip('搜索模型'));
      await pumpFrames(tester, 4);
      final search = find.byKey(const ValueKey('model-search'));
      await tester.enterText(search, 'v4 pro');
      await tester.pump();
      expect(find.text('V4 Pro'), findsNWidgets(4));
      await tester.enterText(search, '方舟 pro');
      await tester.pump();
      expect(find.text('V4 Pro'), findsOneWidget);
      await tester.tap(find.text('V4 Pro'));
      await pumpFrames(tester, 4);
      expect(_picked(tester, harness)?.provider, 'volcengine');
      expect(_picked(tester, harness)?.model, 'volcengine-ds');
    });

    testWidgets('model-first search fits a short phone above the keyboard and keeps the query after rotation', (
      tester,
    ) async {
      await _openSheetAlone(tester, multiCatalog);
      await tester.tap(find.byTooltip('搜索模型'));
      await pumpFrames(tester, 4);
      final search = find.byKey(const ValueKey('model-search'));
      await tester.enterText(search, 'glm');
      tester.view.physicalSize = const Size(1688, 780);
      tester.view.padding = const FakeViewPadding(top: 48);
      tester.view.viewInsets = const FakeViewPadding(bottom: 530);
      await pumpFrames(tester, 5);
      expect(tester.takeException(), isNull);
      expect(tester.getBottomLeft(search).dy, lessThanOrEqualTo(125));

      tester.view.physicalSize = const Size(780, 1688);
      tester.view.viewInsets = const FakeViewPadding();
      await pumpFrames(tester, 5);
      await tester.tap(find.text('按模型'));
      await pumpFrames(tester, 5);
      expect(tester.widget<TextField>(search).controller!.text, 'glm');
      expect(find.byType(ExpansionTile), findsOneWidget);
    });

    testWidgets('model-first browsing groups names in natural order without merging provider routes', (tester) async {
      const catalog = ModelCatalog(
        defaultSelection: ModelSelection(provider: 'a', model: 'a-ten', reasoningEffort: 'high'),
        routableProviders: ['a', 'b', 'c'],
        groups: [
          ProviderGroup('a', 'Proxy', [
            ModelInfo(provider: 'a', id: 'a-ten', name: 'Atlas-10', efforts: [_high]),
            ModelInfo(provider: 'a', id: 'a-two', name: 'Atlas-2', efforts: [_low, _high], defaultEffort: 'high'),
          ]),
          ProviderGroup('b', 'Proxy', [ModelInfo(provider: 'b', id: 'gateway/b-2', name: 'Atlas-2')]),
          ProviderGroup('c', 'Other', [ModelInfo(provider: 'c', id: 'nova', name: 'Nova-1')]),
        ],
        failures: [],
      );
      final harness = await _openSheet(tester, _harness(catalog));
      Future<void> browse() async {
        await tester.tap(find.byTooltip('搜索模型'));
        await pumpFrames(tester, 4);
        await tester.tap(find.text('按模型'));
        await pumpFrames(tester, 5);
        expect(find.text('Atlas-2'), findsOneWidget);
        expect(tester.getTopLeft(find.text('Atlas-2')).dy, lessThan(tester.getTopLeft(find.text('Atlas-10')).dy));
        expect(tester.getTopLeft(find.text('Atlas-10')).dy, lessThan(tester.getTopLeft(find.text('Nova-1')).dy));
        await tester.tap(find.text('Atlas-2'));
        await pumpFrames(tester, 7);
        expect(find.text('a-two'), findsOneWidget);
        expect(find.text('gateway/b-2'), findsOneWidget);
        expect(find.text('a-ten'), findsNothing);
        expect(find.text('nova'), findsNothing);
      }

      final before = _picked(tester, harness);
      await browse();
      expect(_picked(tester, harness), before);
      await tester.tap(find.text('a-two'));
      await pumpFrames(tester, 6);
      final first = _picked(tester, harness)!;
      expect((first.provider, first.model, first.reasoningEffort), ('a', 'a-two', 'high'));
      expect(find.text('思考深度'), findsOneWidget);
      await browse();
      await tester.tap(find.text('gateway/b-2'));
      await pumpFrames(tester, 8);
      final second = _picked(tester, harness)!;
      expect((second.provider, second.model, second.reasoningEffort), ('b', 'gateway/b-2', null));
      expect(find.text('思考深度'), findsNothing);
      expect(catalog.groups.first.models.first.id, 'a-ten');
    });

    testWidgets('model-first search keeps its filter and distinct raw ids on one channel', (tester) async {
      const catalog = ModelCatalog(
        defaultSelection: ModelSelection(provider: 'custom', model: 'v1'),
        routableProviders: ['custom', 'backup'],
        groups: [
          ProviderGroup('custom', 'Relay', [
            ModelInfo(provider: 'custom', id: 'v1', name: 'Shared'),
            ModelInfo(provider: 'custom', id: 'v2', name: 'Shared'),
          ]),
          ProviderGroup('backup', 'Backup', [ModelInfo(provider: 'backup', id: 'v3', name: 'Shared')]),
        ],
        failures: [],
      );
      final harness = await _openSheet(tester, _harness(catalog));
      await tester.tap(find.byTooltip('搜索模型'));
      await pumpFrames(tester, 4);
      await tester.enterText(find.byKey(const ValueKey('model-search')), 'relay shared');
      await tester.tap(find.text('按模型'));
      await pumpFrames(tester, 5);
      await tester.tap(find.descendant(of: find.byType(ExpansionTile), matching: find.text('Shared')));
      await pumpFrames(tester, 7);
      expect(find.text('v1'), findsOneWidget);
      expect(find.text('v2'), findsOneWidget);
      expect(find.text('v3'), findsNothing);
      await tester.tap(find.text('v2'));
      await pumpFrames(tester, 5);
      expect(_picked(tester, harness)?.model, 'v2');
    });

    testWidgets('one channel: a label, no filter; cards and efforts', (tester) async {
      await _openSheet(tester, _harness(testCatalog));
      expect(find.text('选择模型'), findsOneWidget);
      expect(find.text('DeepSeek'), findsOneWidget);
      expect(find.text('V4 Pro'), findsOneWidget);
      expect(find.text('V41 Flash'), findsOneWidget);
      expect(find.text('思考深度'), findsOneWidget);
      // Only the effort selector is a segmented pill.
      expect(find.byType(SegmentedPill<String?>), findsOneWidget);
      for (final label in ['默认', '不思考', '低', '高', '最高']) {
        expect(find.text(label), findsOneWidget);
      }
    });

    testWidgets('the picker follows the local channel and model order without picking', (tester) async {
      SharedPreferences.setMockInitialValues({});
      addTearDown(() => SharedPreferences.setMockInitialValues({}));
      final harness = await _openSheet(
        tester,
        _harness(
          multiCatalog,
          model: const ModelSelection(provider: 'openrouter', model: 'z-ai/glm-4.6', reasoningEffort: 'off'),
        ),
      );
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      await container.read(providerOrderProvider(null).notifier).save(['openrouter', 'deepseek-official']);
      await container.read(providerOrderProvider('openrouter').notifier).save(['z-ai/glm-4.6', 'moonshotai/kimi-k2']);
      await pumpFrames(tester, 5);
      expect(tester.getCenter(find.text('OpenRouter')).dx, lessThan(tester.getCenter(find.text('DeepSeek')).dx));
      expect(tester.getCenter(find.text('GLM 4.6')).dx, lessThan(tester.getCenter(find.text('Kimi K2')).dx));
      expect(_picked(tester, harness), isNull);
      expect(multiCatalog.groups.last.models.first.id, 'moonshotai/kimi-k2');
    });

    testWidgets('the filter opens on the current channel and only filters', (tester) async {
      final harness = await _openSheet(
        tester,
        _harness(
          multiCatalog,
          model: const ModelSelection(provider: 'openrouter', model: 'z-ai/glm-4.6', reasoningEffort: 'off'),
        ),
      );
      expect(find.byType(SegmentedPill<String>), findsOneWidget);
      expect(find.byType(SegmentedPill<String?>), findsOneWidget);
      expect(find.text('GLM 4.6'), findsOneWidget);
      expect(find.text('V4 Pro'), findsNothing);

      await tester.tap(find.text('DeepSeek'));
      await pumpFrames(tester, 4);
      expect(find.text('V4 Pro'), findsOneWidget);
      expect(find.text('GLM 4.6'), findsNothing);
      expect(harness.controllers['s1']!.models, isEmpty, reason: 'filter');
      // The selected model's efforts stay on screen while browsing.
      expect(find.text('思考深度'), findsOneWidget);

      await tester.tap(find.text('V41 Flash'));
      await pumpFrames(tester, 4);
      final picked = _picked(tester, harness)!;
      expect(picked.provider, 'deepseek-official');
      expect(picked.model, 'deepseek-flash');
      expect(picked.reasoningEffort, 'off', reason: 'supported: kept');
      expect(find.text('选择模型'), findsOneWidget, reason: 'stays open');
    });

    testWidgets('a model without efforts folds the effort selector away', (tester) async {
      final harness = await _openSheet(tester, _harness(multiCatalog));
      await tester.tap(find.text('OpenRouter'));
      await pumpFrames(tester, 4);
      await tester.tap(find.text('Kimi K2'));
      await pumpFrames(tester, 6);
      final picked = _picked(tester, harness)!;
      expect(picked.model, 'moonshotai/kimi-k2');
      expect(picked.reasoningEffort, isNull);
      expect(find.text('思考深度'), findsNothing);

      // Let the model decide instead of pinning today's default to the chat.
      await tester.tap(find.text('GLM 4.6'));
      await pumpFrames(tester, 6);
      expect(find.text('思考深度'), findsOneWidget);
      expect(_picked(tester, harness)!.reasoningEffort, isNull);
    });

    testWidgets('model default clears a pinned effort without sending a synthetic value', (tester) async {
      final harness = await _openSheet(tester, _harness(testCatalog, model: testCatalog.defaultSelection));
      await tester.tap(find.text('默认'));
      await tester.pump();
      final picked = _picked(tester, harness)!;
      expect(picked.model, testCatalog.defaultSelection!.model);
      expect(picked.toJson(), isNot(contains('reasoningEffort')));
      await pumpFrames(tester, 8);
      expect(find.text('思考深度'), findsNothing);
    });

    testWidgets('model default stays unpinned when switching to another model with efforts', (tester) async {
      final harness = await _openSheet(
        tester,
        _harness(
          testCatalog,
          model: const ModelSelection(provider: 'deepseek-official', model: 'deepseek-v4-pro'),
        ),
      );
      final pill = find.byType(SegmentedPill<String?>);
      expect(tester.widget<SegmentedPill<String?>>(pill).selected, isNull);
      await tester.tap(find.text('V41 Flash'));
      await pumpFrames(tester, 5);
      expect(tester.widget<SegmentedPill<String?>>(pill).selected, isNull);
      expect(_picked(tester, harness)!.reasoningEffort, isNull);
    });

    testWidgets('even a model with one explicit effort can return to its default', (tester) async {
      const selected = ModelSelection(provider: 'custom', model: 'solo', reasoningEffort: 'high');
      const catalog = ModelCatalog(
        defaultSelection: selected,
        routableProviders: ['custom'],
        groups: [
          ProviderGroup('custom', 'Gateway', [
            ModelInfo(provider: 'custom', id: 'solo', name: 'Solo', efforts: [_high]),
          ]),
        ],
        failures: [],
      );
      final harness = await _openSheet(tester, _harness(catalog, model: selected));
      await tester.tap(find.text('默认'));
      await tester.pump();
      expect(_picked(tester, harness)!.reasoningEffort, isNull);
      await pumpFrames(tester, 8);
    });

    testWidgets('a custom model with no default starts at 中, else its lowest thinking level', (tester) async {
      final harness = await _openSheet(
        tester,
        _harness(
          customCatalog,
          model: const ModelSelection(provider: 'deepseek-official', model: 'deepseek-v4-pro', reasoningEffort: 'max'),
        ),
      );
      await tester.tap(find.text('My Gateway'));
      await pumpFrames(tester, 4);
      await tester.tap(find.text('Qwen3 Coder'));
      await pumpFrames(tester, 6);
      expect(_picked(tester, harness)!.reasoningEffort, 'medium', reason: 'not 不思考');
      expect(tester.widget<SegmentedPill<String?>>(find.byType(SegmentedPill<String?>)).selected, 'medium');

      await tester.tap(find.text('GLM 4.6'));
      await pumpFrames(tester, 6);
      expect(_picked(tester, harness)!.reasoningEffort, 'high', reason: 'no 中: the lowest that thinks');
    });

    testWidgets('effort follows a drag anywhere on the track and commits the last move before a frame', (tester) async {
      final harness = await _openSheet(tester, _harness(testCatalog, model: testCatalog.defaultSelection));
      final gesture = await tester.startGesture(tester.getCenter(find.text('不思考')));
      await gesture.moveBy(const Offset(24, 0));
      await tester.pump();
      expect(_picked(tester, harness), isNull);
      await gesture.moveTo(tester.getCenter(find.text('低')));
      await gesture.up();
      await tester.pump();
      expect(harness.controllers['s1']!.models.map((m) => m.reasoningEffort), ['low']);
      await pumpFrames(tester, 8);
      expect(find.text('思考深度'), findsNothing);
    });

    testWidgets('a cancelled effort drag leaves the current choice in place', (tester) async {
      final harness = await _openSheet(tester, _harness(testCatalog, model: testCatalog.defaultSelection));
      final gesture = await tester.startGesture(tester.getCenter(find.text('高')));
      await gesture.moveTo(tester.getCenter(find.text('不思考')));
      await tester.pump();
      await gesture.cancel();
      await pumpFrames(tester, 4);
      expect(_picked(tester, harness), isNull);
      expect(tester.widget<SegmentedPill<String?>>(find.byType(SegmentedPill<String?>)).selected, 'high');
    });

    testWidgets('a drag begun on one model cannot set the level of another', (tester) async {
      final harness = await _openSheet(tester, _harness(testCatalog, model: testCatalog.defaultSelection));
      final gesture = await tester.startGesture(tester.getCenter(find.text('高')));
      await gesture.moveTo(tester.getCenter(find.text('不思考')));
      await tester.pump();
      await tester.tap(find.text('V41 Flash'));
      await pumpFrames(tester, 3);
      await gesture.up();
      await pumpFrames(tester, 3);
      final picked = harness.controllers['s1']!.models.single;
      expect((picked.model, picked.reasoningEffort), ('deepseek-flash', 'high'));
      expect(find.text('思考深度'), findsOneWidget);
    });

    testWidgets('an effort applies at once, then the sheet closes', (tester) async {
      final harness = await _openSheet(tester, _harness(testCatalog));
      await tester.tap(find.text('最高'));
      await tester.pump();
      expect(_picked(tester, harness)!.reasoningEffort, 'max');
      expect(find.text('思考深度'), findsOneWidget, reason: 'thumb first');
      await pumpFrames(tester, 8);
      expect(find.text('思考深度'), findsNothing);
      expect(find.text('V4 Pro 最高'), findsOneWidget);
    });

    testWidgets('cards read as selectable buttons to a screen reader', (tester) async {
      final semantics = tester.ensureSemantics();
      final harness = await _openSheet(tester, _harness(testCatalog));
      expect(
        tester.getSemantics(find.bySemanticsLabel('V4 Pro，更强的推理与编码')),
        isSemantics(isButton: true, isSelected: true, hasTapAction: true),
      );
      final flash = find.bySemanticsLabel('V41 Flash，更快、更省');
      expect(tester.getSemantics(flash), isSemantics(isButton: true, isSelected: false, hasTapAction: true));
      tester.semantics.tap(find.semantics.byLabel('V41 Flash，更快、更省'));
      await pumpFrames(tester, 2);
      expect(_picked(tester, harness)!.model, 'deepseek-flash');
      semantics.dispose();
    });

    testWidgets('opening a crowded picker reveals the active channel without picking', (tester) async {
      SharedPreferences.setMockInitialValues({});
      addTearDown(() => SharedPreferences.setMockInitialValues({}));
      const model = ModelSelection(provider: 'aliyun', model: 'aliyun-ds');
      final harness = await _openSheet(tester, _harness(crowdedCatalog, model: model));
      expect(find.text('阿里云百炼').hitTestable(), findsOneWidget);
      expect(_picked(tester, harness), isNull);
      final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
      await container.read(providerOrderProvider(null).notifier).save(['aliyun', 'openrouter']);
      await pumpFrames(tester, 4);
      expect(find.text('阿里云百炼').hitTestable(), findsOneWidget);
      expect(_picked(tester, harness), isNull);
    });

    testWidgets('crowded channels scroll sideways instead of squeezing', (tester) async {
      await _openSheet(tester, _harness(crowdedCatalog));
      expect(find.byType(SegmentedPill<String?>), findsOneWidget);
      expect(find.text('阿里云百炼').hitTestable(), findsNothing);
      await tester.drag(find.text('DeepSeek'), const Offset(-500, 0));
      await pumpFrames(tester, 8);
      expect(find.text('阿里云百炼').hitTestable(), findsOneWidget);
      await tester.drag(find.text('阿里云百炼'), const Offset(500, 0));
      await pumpFrames(tester, 8);
      await tester.tap(find.text('OpenRouter'));
      await pumpFrames(tester, 4);
      expect(find.text('Kimi K2'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('no key: one line and one button', (tester) async {
      await _openSheet(
        tester,
        ChatHarness(
          settings: const AppSettings(loaded: true),
          catalog: ModelCatalog.fromJson(const {'groups': <Object?>[]}),
        ),
      );
      expect(find.text('需要 API Key'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '填写 API Key'), findsOneWidget);
      // The other way in: a provider with its own Base URL and key.
      expect(find.widgetWithText(TextButton, '添加其他渠道'), findsOneWidget);
    });

    testWidgets('set up but empty: one way to the channels page', (tester) async {
      await _openSheet(
        tester,
        ChatHarness(
          settings: const AppSettings(loaded: true, customProviderIds: {'custom-mygw'}),
          catalog: ModelCatalog.fromJson(const {'groups': <Object?>[]}),
        ),
      );
      expect(find.text('暂无可用模型'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '管理渠道'), findsOneWidget);
      expect(find.text('添加其他渠道'), findsNothing);
    });
  });

  group('long names', () {
    testWidgets('a third-party name shows whole instead of one cut line', (tester) async {
      await _openSheet(tester, _harness(longNameCatalog));
      for (final name in const ['GPT 5.6 Terra', 'GPT 6 Astra']) {
        final text = find.text(name);
        expect(text, findsOneWidget);
        expect(tester.widget<Text>(text).maxLines, 2, reason: 'a long name may use a second line');
        expect(tester.renderObject<RenderParagraph>(text).didExceedMaxLines, isFalse, reason: '$name fits whole');
      }
      // The description keeps its single line, cut with an ellipsis.
      expect(tester.widget<Text>(find.text('长上下文，擅长复杂推理')).maxLines, 1);
      expect(tester.takeException(), isNull);
    });

    for (final scale in [1.0, 1.3]) {
      testWidgets('long names wrap whole and the row stays equal (text ×$scale)', (tester) async {
        await _openSheetAlone(tester, longNameCatalog, textScale: scale);
        for (final name in const ['GPT 5.6 Terra', 'GPT 6 Astra']) {
          final text = find.text(name);
          expect(tester.widget<Text>(text).maxLines, 2);
          expect(tester.renderObject<RenderParagraph>(text).didExceedMaxLines, isFalse, reason: '$name fits whole');
        }
        final terra = tester.getRect(_card('GPT 5.6 Terra'));
        final astra = tester.getRect(_card('GPT 6 Astra'));
        expect(terra.width, moreOrLessEquals(astra.width, epsilon: 0.5));
        expect(
          terra.height,
          moreOrLessEquals(astra.height, epsilon: 0.5),
          reason: 'the row is as tall as its taller name',
        );
        expect(terra.top, moreOrLessEquals(astra.top, epsilon: 0.5));
        expect(astra.left - terra.right, moreOrLessEquals(12, epsilon: 0.5));
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('at 2× text names too long for half a row get the whole row, nothing overflows', (tester) async {
      await _openSheetAlone(tester, longNameCatalog, textScale: 2);
      for (final name in const ['GPT 5.6 Terra', 'GPT 6 Astra']) {
        expect(
          tester.renderObject<RenderParagraph>(find.text(name)).didExceedMaxLines,
          isFalse,
          reason: '$name fits whole',
        );
      }
      final terra = tester.getRect(_card('GPT 5.6 Terra'));
      final astra = tester.getRect(_card('GPT 6 Astra'));
      expect(terra.left, moreOrLessEquals(astra.left, epsilon: 0.5), reason: 'one column');
      expect(terra.width, moreOrLessEquals(astra.width, epsilon: 0.5));
      expect(tester.takeException(), isNull);
    });

    testWidgets('a full-width model card also keeps names longer than two lines', (tester) async {
      const label = 'Gateway Qwen 3 Coder Plus 480B A35B Instruct long context 256K · experimental · X1.20';
      await tester.pumpWidget(
        testApp(
          const Scaffold(
            body: SizedBox(
              width: 222,
              child: ModelCardGrid<String>(
                entries: [(value: 'long', key: ValueKey('long'), name: label, description: null)],
                selected: null,
                onPick: null,
              ),
            ),
          ),
        ),
      );
      expect(tester.renderObject<RenderParagraph>(find.text(label)).didExceedMaxLines, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a name with its price after it gets the whole row (#1627)', (tester) async {
      await _openSheetAlone(tester, priceTagCatalog, textScale: 1.3);
      for (final name in const ['GLM 5.3 · X0.79', 'Qwen3 Coder 480B A35B Instruct · X1.20']) {
        expect(
          tester.renderObject<RenderParagraph>(find.text(name)).didExceedMaxLines,
          isFalse,
          reason: '$name fits whole',
        );
      }
      final glm = tester.getRect(_card('GLM 5.3 · X0.79'));
      final qwen = tester.getRect(_card('Qwen3 Coder 480B A35B Instruct · X1.20'));
      expect(glm.left, moreOrLessEquals(qwen.left, epsilon: 0.5), reason: 'one column');
      expect(tester.takeException(), isNull);
    });
  });

  group('geometry', () {
    for (final scale in [1.0, 1.3]) {
      testWidgets('20 in from both sides, equal cards (text ×$scale)', (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await _openSheet(tester, _harness(multiCatalog));
        final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;

        final pro = tester.getRect(_card('V4 Pro'));
        final flash = tester.getRect(_card('V41 Flash'));
        expect(pro.left, moreOrLessEquals(SheetTitleBar.inset, epsilon: 0.5));
        expect(width - flash.right, moreOrLessEquals(SheetTitleBar.inset, epsilon: 0.5));
        expect(pro.width, moreOrLessEquals(flash.width, epsilon: 0.5));
        expect(pro.height, moreOrLessEquals(flash.height, epsilon: 0.5));
        expect(pro.top, moreOrLessEquals(flash.top, epsilon: 0.5));
        expect(flash.left - pro.right, moreOrLessEquals(12, epsilon: 0.5));

        // Filter and effort pill span exactly the cards' width.
        final pills = find.bySubtype<SegmentedPill<String?>>();
        expect(pills, findsNWidgets(2));
        for (var i = 0; i < pills.evaluate().length; i++) {
          final pill = tester.getRect(pills.at(i));
          expect(pill.left, moreOrLessEquals(pro.left, epsilon: 0.5));
          expect(pill.right, moreOrLessEquals(flash.right, epsilon: 0.5));
        }

        // The only title action is search; dismissal stays on the drag handle.
        final title = tester.getRect(find.text('选择模型'));
        expect(find.byType(SheetDragHandle), findsOneWidget);
        expect(find.byTooltip('关闭'), findsNothing);
        expect(title.left, moreOrLessEquals(SheetTitleBar.inset, epsilon: 0.5));
        final search = tester.getRect(find.byTooltip('搜索模型'));
        expect(title.right, lessThan(search.left));
        expect(width - search.center.dx, moreOrLessEquals(SheetTitleBar.inset + SheetTitleBar.keySize / 2));
        expect(tester.takeException(), isNull);
      });
    }
  });

  for (final brightness in Brightness.values) {
    final suffix = brightness == Brightness.dark ? 'dark' : 'light';

    group('goldens ($suffix)', () {
      testWidgets('two channels, effort shown', (tester) async {
        await _openSheet(
          tester,
          _harness(
            multiCatalog,
            model: const ModelSelection(provider: 'openrouter', model: 'z-ai/glm-4.6', reasoningEffort: 'high'),
          ),
          brightness: brightness,
        );
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/model_sheet_channels_$suffix.png'));
      });

      testWidgets('a model without efforts', (tester) async {
        await _openSheet(
          tester,
          _harness(
            multiCatalog,
            model: const ModelSelection(provider: 'openrouter', model: 'moonshotai/kimi-k2'),
          ),
          brightness: brightness,
        );
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/model_sheet_no_effort_$suffix.png'));
      });

      testWidgets('crowded channels', (tester) async {
        await _openSheet(tester, _harness(crowdedCatalog), brightness: brightness);
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/model_sheet_crowded_$suffix.png'));
      });
    });
  }
}

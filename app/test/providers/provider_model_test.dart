// 模型设置: one custom-provider model's name, context length, max output,
// input type and thinking efforts. Prefilled from the entry with the route's
// defaults behind empty fields; writes only the engine's own fields and keeps
// everything else of the entry; reached from the edit form (saved with it)
// and from the detail page (saved on the spot); the model catalog is re-read
// after a save. Geometry: quick picks and efforts line up with their field
// and switch. Goldens: light, dark, and English.
//
//   flutter test --update-goldens test/providers/provider_model_test.dart

import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/providers_state.dart';
import 'package:dsh_app/ui/common/segmented_pill.dart';
import 'package:dsh_app/ui/providers/provider_detail_page.dart';
import 'package:dsh_app/ui/providers/provider_form_page.dart';
import 'package:dsh_app/ui/providers/provider_model_page.dart';
import 'package:dsh_app/ui/providers/provider_widgets.dart' show FormFieldBlock, FormFieldLabel, SelectionTick;
import 'package:dsh_app/ui/settings/settings_widgets.dart' show SettingsMetrics;
import 'package:dsh_app/ui/theme/glass.dart' show GlassSurface;
import 'package:dsh_client/dsh_client.dart' show DshRemoteException, ModelCatalog, ProviderSettings;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart' show goldenApp, loadGoldenFonts;
import '../support/english_preview.dart';
import 'support.dart';

const _qwen = ProviderModelSpec(
  id: 'qwen3-coder',
  name: 'Qwen3 Coder',
  contextWindow: 262144,
  maxTokens: 65536,
  extra: {
    'reasoningEfforts': {'off': null, 'high': 'high'},
  },
);

/// What a 0.2.1 Host reads back for an entry that set nothing.
const _bare = ProviderModelSpec(
  id: 'kimi-k2-0905',
  input: [],
  extra: {
    'compat': {'chatTemplateKwargs': <String, Object?>{}, 'chatTemplateArgs': <String, Object?>{}},
  },
);

/// Opens the model page from a plain page so the pop result can be read.
class _Opener extends StatefulWidget {
  const _Opener({required this.model, required this.defaults});

  final ProviderModelSpec model;
  final ModelDefaults defaults;

  @override
  State<_Opener> createState() => _OpenerState();
}

class _OpenerState extends State<_Opener> {
  bool returned = false;
  ProviderModelSpec? result;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: TextButton(
        onPressed: () async {
          final r = await Navigator.of(context).push(
            MaterialPageRoute<ProviderModelSpec>(
              builder: (_) => ProviderModelPage(model: widget.model, defaults: widget.defaults),
            ),
          );
          setState(() {
            returned = true;
            result = r;
          });
        },
        child: const Text('open'),
      ),
    ),
  );
}

Future<void> _surface(WidgetTester tester, {double height = 1500}) async {
  await tester.runAsync(loadGoldenFonts);
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = Size(390 * 2, height * 2);
  tester.view.padding = const FakeViewPadding(top: 64, bottom: 48);
  tester.view.viewPadding = const FakeViewPadding(top: 64, bottom: 48);
  addTearDown(tester.view.reset);
}

/// Pushes the page for [model]; returns the opener's state for the result.
Future<_OpenerState> _open(
  WidgetTester tester,
  ProviderModelSpec model, {
  ModelDefaults defaults = const ModelDefaults(),
}) async {
  await _surface(tester);
  await tester.pumpWidget(
    goldenApp(
      home: _Opener(model: model, defaults: defaults),
      brightness: Brightness.light,
      overrides: providerOverrides(FakeProviderBackend()),
    ),
  );
  await tester.tap(find.text('open'));
  await settle(tester);
  return tester.state<_OpenerState>(find.byType(_Opener, skipOffstage: false));
}

Finder _block(String label) => find.ancestor(of: find.text(label), matching: find.byType(FormFieldBlock));

Finder _field(String label) => find.descendant(of: _block(label), matching: find.byType(TextField));

Finder _pick(String label, String preset) =>
    find.descendant(of: _block(label), matching: find.widgetWithText(ChoiceCapsule, preset));

Finder _level(String label) => find.widgetWithText(LevelRow, label);

bool _chosen(WidgetTester tester, Finder chip) => tester.widget<ChoiceCapsule>(chip).selected;

/// The levels ticked, in the page's order.
List<String> _ticked(WidgetTester tester) => [
  for (final row in tester.widgetList<LevelRow>(find.byType(LevelRow, skipOffstage: false)))
    if (row.checked) row.label,
];

String _text(WidgetTester tester, Finder field) => tester.widget<TextField>(field).controller!.text;

String? _hint(WidgetTester tester, Finder field) => tester.widget<TextField>(field).decoration!.hintText;

bool _switchOn(WidgetTester tester) => tester.widget<Switch>(find.byType(Switch)).value;

Future<void> _toggleThinking(WidgetTester tester) => _tap(tester, find.byType(Switch));

bool _imagesChosen(WidgetTester tester) =>
    tester.widget<SegmentedPill<bool>>(find.byType(SegmentedPill<bool>)).selected;

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  await settle(tester);
}

void main() {
  group('token counts', () {
    test('typed as plain numbers or with K / M (decimal, as capacities are quoted)', () {
      final cases = {
        '131072': 131072,
        '128K': 128000,
        '128k': 128000,
        '1M': 1000000,
        '1.5M': 1500000,
        '0.5K': 500,
        ' 200 000 ': 200000,
        '1,048,576': 1048576,
      };
      for (final MapEntry(:key, :value) in cases.entries) {
        expect(parseTokenCount(key), value, reason: key);
        expect(tokenCountError(key), isNull, reason: key);
      }
      for (final bad in ['', 'K', '0', '1.5', '12k3', '-5', '1e6']) {
        expect(parseTokenCount(bad), isNull, reason: bad);
      }
      expect(tokenCountError(''), isNull, reason: 'empty means the default');
      expect(tokenCountError('12k3'), '填写数字，如 128K');
    });

    test('quick picks read as the sizes models are sold in', () {
      expect(contextPresets.map(formatTokens), ['32K', '64K', '128K', '200K', '256K', '1M']);
      expect(maxOutputPresets, [8192, 16384, 32768, 64000, 65536, 131072]);
      for (final value in [...contextPresets, ...maxOutputPresets]) {
        expect(parseTokenCount(editableTokenCount(value)), value);
      }
    });
  });

  group('page', () {
    testWidgets('prefilled from the entry: name, counts, input type, efforts', (tester) async {
      await _open(tester, _qwen);
      expect(find.text('Qwen3 Coder'), findsWidgets);
      expect(find.text('qwen3-coder'), findsWidgets, reason: 'the id under the title, the name field\'s hint');
      expect(_text(tester, _field('名称')), 'Qwen3 Coder');
      expect(_text(tester, _field('上下文长度')), '262144');
      expect(_text(tester, _field('最大输出')), '65536');
      expect(_chosen(tester, _pick('上下文长度', '256K')), isTrue);
      expect(_chosen(tester, _pick('上下文长度', '128K')), isFalse);
      expect(_chosen(tester, _pick('最大输出', '65536')), isTrue);
      expect(_imagesChosen(tester), isFalse);
      expect(_switchOn(tester), isTrue);
      expect(_ticked(tester), ['高'], reason: '不思考 is not a level to tick');
      expect(find.text('不思考'), findsNothing);
    });

    testWidgets('an entry that sets nothing shows the route defaults', (tester) async {
      await _open(
        tester,
        _bare,
        defaults: const ModelDefaults(contextWindow: 131072, maxTokens: 8192, input: ['text', 'image']),
      );
      expect(_text(tester, _field('名称')), '');
      expect(_hint(tester, _field('名称')), 'kimi-k2-0905');
      expect(_text(tester, _field('上下文长度')), '');
      expect(_hint(tester, _field('上下文长度')), '默认 131072');
      expect(_hint(tester, _field('最大输出')), '默认 8192');
      expect(_chosen(tester, _pick('上下文长度', '128K')), isFalse, reason: 'a default is not a choice');
      expect(_imagesChosen(tester), isTrue, reason: 'the route takes images');
      expect(_switchOn(tester), isFalse);
      expect(_level('高').hitTestable(), findsNothing, reason: 'levels fold away while thinking is off');
    });

    testWidgets('完成 with nothing changed hands back the same entry', (tester) async {
      const custom = ProviderModelSpec(
        id: 'gpt-5.2',
        contextWindow: 400000,
        input: [],
        extra: {
          'reasoningEfforts': {'off': 'none', 'medium': 'medium', 'max': 'xhigh'},
          'compat': {'supportsDeveloperRole': false},
        },
      );
      final opener = await _open(tester, custom);
      expect(_text(tester, _field('上下文长度')), '400K');
      await _tap(tester, find.text('完成'));
      expect(opener.returned, isTrue);
      expect(opener.result!.toJson(), custom.toJson());
    });

    testWidgets('edits write the engine\'s fields, the rest of the entry stays', (tester) async {
      final opener = await _open(tester, _qwen);
      await tester.enterText(_field('名称'), '  Qwen Coder  ');
      await _tap(tester, _pick('上下文长度', '128K'));
      expect(_text(tester, _field('上下文长度')), '131072');
      await tester.enterText(_field('最大输出'), '16000');
      await tester.pump();
      expect(_chosen(tester, _pick('最大输出', '65536')), isFalse);
      await _tap(tester, find.text('文本和图片'));
      await _tap(tester, _level('中'));
      await _tap(tester, find.text('完成'));
      expect(opener.result!.toJson(), {
        'reasoningEfforts': {'off': null, 'medium': 'medium', 'high': 'high'},
        'id': 'qwen3-coder',
        'name': 'Qwen Coder',
        'contextWindow': 131072,
        'maxTokens': 16000,
        'input': ['text', 'image'],
      });
    });

    testWidgets('64000 can replace 65536 without clearing the limit', (tester) async {
      final opener = await _open(tester, _qwen);
      await _tap(tester, _pick('最大输出', '64000'));
      expect(_chosen(tester, _pick('最大输出', '64000')), isTrue);
      expect(_chosen(tester, _pick('最大输出', '65536')), isFalse);
      await _tap(tester, find.text('完成'));
      expect(opener.result!.maxTokens, 64000);
    });

    testWidgets('picking the chosen quick pick again empties the field', (tester) async {
      final opener = await _open(tester, _qwen);
      await _tap(tester, _pick('上下文长度', '256K'));
      expect(_text(tester, _field('上下文长度')), '');
      expect(_chosen(tester, _pick('上下文长度', '256K')), isFalse);
      await _tap(tester, find.text('完成'));
      expect(opener.result!.contextWindow, isNull);
      expect(opener.result!.maxTokens, 65536);
    });

    testWidgets('thinking on ticks 低·中·高 and offers 不思考 too; it needs one level', (tester) async {
      final opener = await _open(tester, _bare);
      await _toggleThinking(tester);
      expect(_switchOn(tester), isTrue);
      expect(_ticked(tester), ['低', '中', '高']);
      for (final e in ['低', '中', '高']) {
        await _tap(tester, _level(e));
      }
      expect(_ticked(tester), isEmpty);
      await _tap(tester, find.text('完成'));
      expect(find.text('至少选一个档位'), findsOneWidget);
      expect(opener.returned, isFalse);

      await _tap(tester, _level('超高'));
      expect(find.text('至少选一个档位'), findsNothing, reason: 'a choice clears the error');
      await _tap(tester, find.text('完成'));
      expect(opener.result!.toJson(), {
        'compat': {'chatTemplateKwargs': <String, Object?>{}, 'chatTemplateArgs': <String, Object?>{}},
        'reasoningEfforts': {'off': null, 'xhigh': 'xhigh'},
        'id': 'kimi-k2-0905',
        'input': <String>[],
      });
    });

    for (final (before, edited, expected) in <(String?, String, String?)>[
      ('off', '', null),
      ('none', '   ', null),
      (null, 'none', 'none'),
      ('none', 'off', 'off'),
    ]) {
      testWidgets('off wire value changes from $before to $expected independently of thinking levels', (tester) async {
        final model = ProviderModelSpec(
          id: 'imported',
          extra: {
            'reasoningEfforts': {'off': before, 'high': 'strong'},
            'compat': {'supportsDeveloperRole': false},
          },
        );
        final opener = await _open(tester, model);
        final field = _field('不思考时的参数值');
        expect(_text(tester, field), before ?? '');
        await tester.enterText(field, edited);
        await _tap(tester, _level('低'));
        await _tap(tester, find.text('完成'));
        expect(opener.result!.extra, {
          'reasoningEfforts': {'off': expected, 'low': 'low', 'high': 'strong'},
          'compat': {'supportsDeveloperRole': false},
        });
      });
    }

    testWidgets('the off wire field stays above the keyboard and done button on a phone', (tester) async {
      final opener = await _open(tester, _qwen);
      tester.view.physicalSize = const Size(390 * 2, 780 * 2);
      await settle(tester);
      final field = _field('不思考时的参数值');
      await tester.dragUntilVisible(field, find.byType(Scrollable).first, const Offset(0, -300));
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -300));
      await settle(tester);
      await tester.tap(field);
      tester.view.viewInsets = const FakeViewPadding(bottom: 290 * 2);
      await settle(tester);
      await tester.enterText(field, 'none');
      await settle(tester);
      final done = find.widgetWithText(FilledButton, '完成');
      final editable = find.descendant(of: field, matching: find.byType(EditableText));
      for (final height in [290.0, 340.0]) {
        tester.view.viewInsets = FakeViewPadding(bottom: height * 2);
        await settle(tester);
        final state = tester.state<EditableTextState>(editable);
        expect(state.widget.focusNode.hasFocus, isTrue);
        final render = state.renderEditable;
        final caret = render.getLocalRectForCaret(state.widget.controller.selection.extent);
        expect(tester.getRect(field).contains(render.localToGlobal(caret.center)), isTrue);
        expect(tester.getBottomLeft(field).dy, lessThan(tester.getTopLeft(done).dy));
        expect(tester.getBottomLeft(done).dy, lessThanOrEqualTo(780 - height));
        expect(field.hitTestable(), findsOneWidget);
        expect(done.hitTestable(), findsOneWidget);
      }
      await tester.tap(find.text('完成'));
      await settle(tester);
      expect(opener.result!.reasoningEfforts?['off'], 'none');
    });

    testWidgets('an unrelated edit preserves a custom off wire value verbatim', (tester) async {
      const model = ProviderModelSpec(
        id: 'custom',
        extra: {
          'reasoningEfforts': {'off': 'DISABLED', 'medium': 'normal'},
          'other': 7,
        },
      );
      final opener = await _open(tester, model);
      expect(_text(tester, _field('不思考时的参数值')), 'DISABLED');
      await tester.enterText(_field('名称'), 'Renamed');
      await _tap(tester, find.text('完成'));
      expect(opener.result!.name, 'Renamed');
      expect(opener.result!.extra, model.extra);
    });

    testWidgets('off wire value can be set as thinking is enabled for the first time', (tester) async {
      final opener = await _open(tester, _bare);
      await _toggleThinking(tester);
      await tester.enterText(_field('不思考时的参数值'), 'none');
      await _tap(tester, find.text('完成'));
      expect(opener.result!.reasoningEfforts, {'off': 'none', 'low': 'low', 'medium': 'medium', 'high': 'high'});
    });

    testWidgets('a model declared without 不思考 (always thinks) keeps it that way', (tester) async {
      const always = ProviderModelSpec(
        id: 'deepseek-reasoner',
        extra: {
          'reasoningEfforts': {'high': 'high', 'max': 'max'},
        },
      );
      final opener = await _open(tester, always);
      expect(find.text('不思考时的参数值'), findsNothing);
      expect(_ticked(tester), ['高', '最高']);
      await _tap(tester, _level('中'));
      await _tap(tester, find.text('完成'));
      expect(opener.result!.reasoningEfforts, {'medium': 'medium', 'high': 'high', 'max': 'max'});
    });

    testWidgets('thinking off drops the levels; on again brings the last ones back', (tester) async {
      final opener = await _open(tester, _qwen);
      await _toggleThinking(tester);
      expect(_switchOn(tester), isFalse);
      await _toggleThinking(tester);
      expect(_ticked(tester), ['高']);
      await _toggleThinking(tester);
      await _tap(tester, find.text('完成'));
      expect(opener.result!.toJson().containsKey('reasoningEfforts'), isFalse);
      expect(opener.result!.thinks, isFalse);
    });

    testWidgets('a count that is not one stays on the page, marked', (tester) async {
      final opener = await _open(tester, _qwen);
      await tester.enterText(_field('上下文长度'), '12k3');
      await tester.pump();
      await _tap(tester, find.text('完成'));
      expect(find.text('填写数字，如 128K'), findsOneWidget);
      expect(opener.returned, isFalse);
      await tester.enterText(_field('上下文长度'), '1.5M');
      await tester.pump();
      expect(find.text('填写数字，如 128K'), findsNothing);
      await _tap(tester, find.text('完成'));
      expect(opener.result!.contextWindow, 1500000);
    });

    testWidgets('leaving with edits asks first', (tester) async {
      final opener = await _open(tester, _qwen);
      await _tap(tester, find.text('文本和图片'));
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.text('放弃修改？'), findsOneWidget);
      await _tap(tester, find.text('放弃'));
      expect(opener.returned, isTrue);
      expect(opener.result, isNull);
    });

    testWidgets('geometry: one label style on one edge; equal card insets; picks span the field', (tester) async {
      await _open(tester, _qwen);
      Rect card(Finder inside) => tester.getRect(find.ancestor(of: inside, matching: find.byType(GlassSurface)).first);

      // Every label of the page: same style, same distance from its card.
      const labels = ['名称', '上下文长度', '最大输出', '输入类型', '思考', '可选档位'];
      final style = tester.widget<Text>(find.text('名称')).style;
      for (final label in labels) {
        final text = find.text(label);
        expect(tester.widget<Text>(text).style, style, reason: label);
        expect(
          tester.getRect(text).left - card(text).left,
          SettingsMetrics.inset + FormFieldLabel.indent,
          reason: label,
        );
      }

      // Fields, capsules, quick picks and the level rows: 16 from both sides.
      final controls = [
        _field('名称'),
        _field('上下文长度'),
        _field('最大输出'),
        find.byType(SegmentedPill<bool>),
        for (final row in ['低', '最高']) _level(row),
      ];
      for (final control in controls) {
        final rect = tester.getRect(control);
        final box = card(control);
        expect(rect.left - box.left, SettingsMetrics.inset, reason: '$control');
        expect(box.right - rect.right, moreOrLessEquals(SettingsMetrics.inset), reason: '$control');
      }
      final field = tester.getRect(_field('上下文长度'));
      expect(tester.getRect(_pick('上下文长度', '32K')).left, field.left);
      expect(tester.getRect(_pick('上下文长度', '1M')).right, moreOrLessEquals(field.right));
      expect(tester.getRect(_pick('最大输出', '8192')).left, tester.getRect(_field('最大输出')).left);
      expect(tester.getRect(_pick('最大输出', '131072')).right, moreOrLessEquals(tester.getRect(_field('最大输出')).right));
      final widths = {
        for (final p in ['32K', '200K', '1M']) tester.getSize(_pick('上下文长度', p)).width.toStringAsFixed(2),
      };
      expect(widths, hasLength(1));

      // The switch's track ends on the field edge; ticks sit on the labels' edge.
      final track = tester.getRect(find.byType(Switch)).right - FieldSwitch.trackInset;
      expect(track, moreOrLessEquals(tester.getRect(find.byType(SegmentedPill<bool>)).right));
      final labelLeft = tester.getRect(find.text('可选档位')).left;
      for (final tick in tester.widgetList<SelectionTick>(find.byType(SelectionTick))) {
        expect(tester.getRect(find.byWidget(tick)).left, labelLeft);
      }
      final heights = {
        for (final row in find.byType(LevelRow).evaluate()) tester.getSize(find.byWidget(row.widget)).height,
      };
      expect(heights, {LevelRow.height});
    });
  });

  group('edit form', () {
    testWidgets('a model row opens its settings; the change is saved with the form', (tester) async {
      final backend = sampleBackend();
      await _surface(tester);
      await tester.pumpWidget(
        goldenApp(
          home: ProviderFormPage(existing: CustomProvider.fromProfile(gateway)),
          brightness: Brightness.light,
          overrides: providerOverrides(backend),
        ),
      );
      await settle(tester);
      await _tap(tester, find.text('glm-4.6'));
      expect(find.byType(ProviderModelPage), findsOneWidget);
      expect(find.text('完成'), findsOneWidget);
      await _tap(tester, find.text('文本和图片'));
      await _toggleThinking(tester);
      await _tap(tester, find.text('完成'));
      expect(find.byType(ProviderModelPage), findsNothing);
      expect(find.text('上下文 200K · 识图 · 思考'), findsOneWidget);
      expect(backend.callNames.where((c) => c != 'read'), isEmpty, reason: 'nothing written before 保存');

      await _tap(tester, find.text('保存'));
      final update = backend.calls.lastWhere((c) => c.$1 == 'update').$2;
      expect(update['models'], [
        gateway.models[0].toJson(),
        {
          'reasoningEfforts': {'off': null, 'low': 'low', 'medium': 'medium', 'high': 'high'},
          'id': 'glm-4.6',
          'contextWindow': 200000,
          'input': ['text', 'image'],
        },
        gateway.models[2].toJson(),
      ]);
    });
  });

  group('detail page', () {
    testWidgets('a model opens its settings; 保存 writes only the models list', (tester) async {
      final backend = sampleBackend();
      await _surface(tester);
      await tester.pumpWidget(
        goldenApp(
          home: const ProviderDetailPage(providerId: 'custom-mygw'),
          brightness: Brightness.light,
          overrides: providerOverrides(backend),
        ),
      );
      await settle(tester);
      expect(find.text('qwen3-coder · 上下文 256K · 思考'), findsOneWidget);
      await _tap(tester, find.text('kimi-k2-0905'));
      expect(find.text('保存'), findsOneWidget);
      await _toggleThinking(tester);
      await _tap(tester, find.text('保存'));
      expect(find.byType(ProviderModelPage), findsNothing);
      final update = backend.calls.lastWhere((c) => c.$1 == 'update').$2;
      expect(update.keys.toSet(), {'id', 'models', 'expectedRevision'});
      expect(update['expectedRevision'], 3);
      expect((update['models']! as List).last, {
        'reasoningEfforts': {'off': null, 'low': 'low', 'medium': 'medium', 'high': 'high'},
        'id': 'kimi-k2-0905',
      });
      expect(find.text('思考'), findsOneWidget, reason: 'the row now says it thinks');
    });

    testWidgets('a save the engine refuses stays on the page and says why', (tester) async {
      final backend = _RefusingBackend();
      await _surface(tester);
      await tester.pumpWidget(
        goldenApp(
          home: const ProviderDetailPage(providerId: 'custom-mygw'),
          brightness: Brightness.light,
          overrides: providerOverrides(backend),
        ),
      );
      await settle(tester);
      await _tap(tester, find.text('glm-4.6'));
      await _tap(tester, find.text('文本和图片'));
      await _tap(tester, find.text('保存'));
      expect(find.byType(ProviderModelPage), findsOneWidget);
      expect(find.textContaining('没能保存：'), findsOneWidget);
    });

    testWidgets('a route set up elsewhere: its models do not open', (tester) async {
      final backend = FakeProviderBackend(
        profiles: const [
          ProviderProfile(route: 'openai', apiKeyEnv: 'OPENAI_API_KEY', models: [_qwen]),
        ],
        credentials: const {'OPENAI_API_KEY': 'sk'},
      );
      await _surface(tester);
      await tester.pumpWidget(
        goldenApp(
          home: const ProviderDetailPage(providerId: 'openai'),
          brightness: Brightness.light,
          overrides: providerOverrides(backend),
        ),
      );
      await settle(tester);
      await _tap(tester, find.text('Qwen3 Coder'));
      expect(find.byType(ProviderModelPage), findsNothing);
    });
  });

  test('a pushed name refresh survives edits to model thinking levels', () async {
    final backend = sampleBackend();
    final app = ProviderContainer.test(overrides: providerOverrides(backend));
    app.listen(customProvidersProvider, (_, _) {});
    final provider = (await app.read(customProvidersProvider.future))!.byId(gateway.route)!;
    final renamed = ProviderModelSpec.fromJson({...provider.models.first.toJson(), 'name': 'Custom name'})!;
    await backend.update(gateway.route, models: [renamed, ...provider.models.skip(1)]);
    backend.notifyChanged();
    await app.pump();
    await app.read(customProvidersProvider.future);
    final actions = app.read(providerActionsProvider);
    await actions.saveModel(provider, provider.models.first.withReasoningEfforts(['medium']));
    await app.read(customProvidersProvider.future);
    await actions.saveModel(provider, provider.models.last.withReasoningEfforts(['high']));
    expect(backend.profiles.first.models.first.name, 'Custom name');
    expect(backend.profiles.first.models.first.thinkingLevels, ['medium']);
    expect(backend.profiles.first.models.last.thinkingLevels, ['high']);
  });

  test('saving a model re-reads the model catalog', () async {
    final backend = sampleBackend();
    var reads = 0;
    final container = ProviderContainer(
      overrides: [
        ...providerOverrides(backend),
        modelCatalogProvider.overrideWith((ref) async {
          reads++;
          return const ModelCatalog(defaultSelection: null, routableProviders: [], groups: [], failures: []);
        }),
      ],
    );
    addTearDown(container.dispose);
    container.listen(modelCatalogProvider, (_, _) {});
    container.listen(customProvidersProvider, (_, _) {});
    await container.read(modelCatalogProvider.future);
    final provider = (await container.read(customProvidersProvider.future))!.byId('custom-mygw')!;
    expect(reads, 1);
    await container
        .read(providerActionsProvider)
        .saveModel(provider, provider.models.last.withReasoningEfforts(['high']));
    await container.read(modelCatalogProvider.future);
    expect(reads, 2);
    expect(backend.profiles.first.models.last.thinkingLevels, ['high']);
  });

  group('golden', () {
    goldenTall(
      'provider_model',
      height: 1520,
      () => const ProviderModelPage(model: _qwen),
      overrides: () => providerOverrides(FakeProviderBackend()),
    );

    testWidgets('provider_model (en)', (tester) async {
      useEnglish();
      await tester.runAsync(loadGoldenFonts);
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(390 * 2, 1520 * 2);
      tester.view.padding = const FakeViewPadding(top: 32 * 2, bottom: 24 * 2);
      tester.view.viewPadding = const FakeViewPadding(top: 32 * 2, bottom: 24 * 2);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        goldenApp(
          home: inEnglish(const ProviderModelPage(model: _qwen)),
          brightness: Brightness.light,
          overrides: providerOverrides(FakeProviderBackend()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/en_provider_model_light.png'));
    });
  });
}

/// An engine whose settings refuse the write (someone else saved first).
class _RefusingBackend extends FakeProviderBackend {
  _RefusingBackend() : super(profiles: const [gateway], credentials: const {'CUSTOM_MYGW_API_KEY': 'sk-gw'});

  @override
  Future<ProviderSettings> update(
    String id, {
    String? displayName,
    ProviderApi? api,
    String? baseUrl,
    String? apiKeyEnv,
    bool? useSystemRole,
    ProviderLimitEdit? defaultContextWindow,
    ProviderLimitEdit? defaultMaxTokens,
    ProviderLimitEdit? maxRetries,
    List<ProviderModelSpec>? models,
    Map<String, String>? headers,
    int? expectedRevision,
  }) async => throw const DshRemoteException('settings/conflict', 'revision 3 is stale');
}

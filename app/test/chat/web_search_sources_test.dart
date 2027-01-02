import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/ui/chat/output_page.dart';
import 'package:dsh_app/ui/chat/render/long_text.dart';
import 'package:dsh_app/ui/chat/tool_view.dart';
import 'package:dsh_app/ui/chat/widgets/tool_row.dart';
import 'package:dsh_app/ui/engine_settings/web_search_page.dart';
import 'package:dsh_client/dsh_client.dart' show DshClient;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../engine_settings/support.dart' show FakeSettingsHost, engineOverrides, settle;
import 'support/harness.dart';
import 'support/sample_chat.dart';

const _raw = 'Sources:\n- [Original](https://one.example/article) — full summary';

Widget _detail(Object? meta, {bool collapsed = false}) => testApp(
  Scaffold(
    body: MediaQuery(
      data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
      child: SingleChildScrollView(
        child: SizedBox(
          width: 288,
          child: collapsed
              ? ToolRow(
                  item: tool(
                    'web',
                    'web_search',
                    {
                      'queries': ['flutter layout'],
                    },
                    result: _raw,
                    meta: meta,
                  ),
                  onRespond: (_, _) async => fail('opening sources is not an approval'),
                )
              : ToolDetail(
                  view: ToolView.of(tool('web', 'web_search', {}, result: _raw, meta: meta)),
                ),
        ),
      ),
    ),
  ),
);

void main() {
  test('web search summary supports current multi-query and legacy single-query calls', () {
    final view = ToolView.of(
      tool('web', 'web_search', {
        'queries': ['flutter text', 'flutter layout'],
      }),
    );
    expect(view.summary, contains('flutter text'));
    expect(view.summary, contains('flutter layout'));
    expect(ToolView.of(tool('old', 'web_search', {'query': 'legacy'})).summary, 'legacy');
  });

  for (final writable in [true, false]) {
    testWidgets('web search settings open only on request (writable: $writable)', (tester) async {
      final host = FakeSettingsHost(writable: writable);
      final client = DshClient.withCarrier(host);
      await client.mux.ready();
      addTearDown(client.close);
      await tester.pumpWidget(
        testApp(
          Consumer(
            builder: (context, ref, _) {
              ref.watch(activeConnectionProvider);
              return Scaffold(
                body: SingleChildScrollView(
                  child: ToolRow(
                    item: tool('search', 'web_search', {'query': 'layout'}, result: _raw),
                    onRespond: (_, _) async => fail('search settings do not approve tools'),
                  ),
                ),
              );
            },
          ),
          overrides: engineOverrides(client),
        ),
      );
      await settle(tester);
      final settings = find.text('查看搜索服务设置');
      expect(settings, findsNothing);
      await tester.tap(find.text('layout'));
      await settle(tester);
      expect(host.calls, isEmpty);
      await tester.ensureVisible(settings);
      await tester.tap(settings);
      await settle(tester);
      expect(find.byType(WebSearchSettingsPage), findsOneWidget);
      expect(find.textContaining('可能单独收费'), findsOneWidget);
      expect(find.textContaining('引擎设置是只读的'), writable ? findsNothing : findsOneWidget);
      expect(host.mutates(), isEmpty);
    });
  }

  testWidgets('web search separates and opens sources at large type and keeps original output (#3867)', (tester) async {
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    final opened = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      opened.add(call.arguments['url'] as String);
      return true;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final url = 'https://one.example/article?ref=${'a' * 70}';
    const title = 'A result title long enough to wrap onto several lines on a narrow phone screen';
    await tester.pumpWidget(
      _detail({
        'sources': [
          {'url': url, 'title': title},
          for (var i = 2; i <= 15; i++) {'url': 'https://site$i.example/page', 'title': 'Result $i'},
        ],
        'truncated': false,
      }, collapsed: true),
    );
    await tester.pumpAndSettle();
    expect(find.text('one.example'), findsNothing);
    await tester.tap(find.text('flutter layout'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('one.example'), findsOneWidget);
    expect(find.text('查看搜索服务设置'), findsNothing, reason: 'offline');
    expect(tester.widget<Text>(find.text(title)).maxLines, isNull);
    expect(find.text(url), findsOneWidget);
    expect(opened, isEmpty);
    await tester.tap(find.text('one.example'));
    await tester.pumpAndSettle();
    expect(opened, [url]);
    final list = find.byType(ListView);
    await tester.scrollUntilVisible(
      find.text('Result 15'),
      175,
      scrollable: find.descendant(of: list, matching: find.byType(Scrollable)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Result 15').hitTestable(), findsOneWidget);
    await tester.ensureVisible(find.text('查看原文'));
    await tester.tap(find.text('查看原文'));
    await tester.pumpAndSettle();
    expect(tester.widget<OutputPage>(find.byType(OutputPage)).text, _raw);
  });

  testWidgets('unstructured or non-web results retain the original tool detail', (tester) async {
    for (final meta in [
      null,
      {
        'sources': [
          {'url': 'file:///example'},
        ],
      },
      {
        'sources': ['not a source'],
      },
    ]) {
      await tester.pumpWidget(_detail(meta));
      await tester.pumpAndSettle();
      expect(tester.widget<LongTextWell>(find.byType(LongTextWell)).text, _raw);
      expect(find.byType(ListView), findsNothing);
    }
  });
}

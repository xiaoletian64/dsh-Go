import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/token_prices.dart';
import 'package:dsh_app/state/usage_state.dart';
import 'package:dsh_app/ui/chat/run_info.dart';
import 'package:dsh_app/ui/chat/token_price_editor.dart';
import 'package:dsh_app/ui/chat/trajectory_sheet.dart';
import 'package:dsh_app/ui/chat/usage_sheet.dart';
import 'package:dsh_app/ui/chat/widgets/turn_footnote.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';

const _usage = SessionUsage(uncachedInput: 100000, cacheRead: 20000, cacheWrite: 10000, output: 50000);
const _rate = TokenPricing(currency: 'USD', inputPerMillion: 2, cacheHitPerMillion: 1, outputPerMillion: 10);
const _model = ModelSelection(provider: 'custom', model: 'alpha');
const _local = (host: HostRef.local, provider: 'custom', model: 'alpha');

TurnTrace _turn({int number = 1, String? provider = 'custom', String model = 'alpha', bool reported = true}) =>
    TurnTrace(
      turn: number,
      startSeq: 0,
      start: DateTime(2026),
      end: DateTime(2026, 1, 1, 0, 0, 1),
      spans: [
        TraceSpan(
          kind: TraceKind.model,
          step: 1,
          seq: 1,
          start: DateTime(2026),
          provider: provider,
          model: model,
          usage: reported
              ? const TokenUsage(
                  inputTokens: 100000,
                  cacheReadTokens: 20000,
                  cacheWriteTokens: 10000,
                  outputTokens: 50000,
                  reasoningTokens: 10000,
                )
              : null,
        ),
      ],
    );

class _Host extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
  void switchHost() => state = const HostRef.ssh('other');
}

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('estimates require complete, single-route usage and do not double-count reasoning', () {
    final turn = _turn();
    expect(measuredTokenRoute([turn], session: _usage), (provider: 'custom', model: 'alpha'));
    expect(measuredTokenRoute([turn, _turn()], session: _usage), isNull);
    expect(measuredTokenRoute([turn, _turn(model: 'beta')]), isNull);
    expect(measuredTokenRoute([turn, _turn(provider: 'another')]), isNull);
    expect(measuredTokenRoute([turn, _turn(provider: null)]), isNull);
    expect(measuredTokenRoute([_turn(reported: false)]), isNull);
    expect(estimateCost(_usage, _rate), closeTo(0.74, 1e-9));
    expect(estimateTraceCost(turn.usage, _rate), closeTo(0.74, 1e-9));
    expect(TurnFootnote.variants(turn, pricing: _rate).first, contains(r'$0.74'));
    expect(TurnFootnote.variants(turn, pricing: _rate, showTokens: false).first, isNot(contains(r'$0.74')));
  });

  test('#4502 cumulative footnotes respect route changes, missing prices and incomplete history', () async {
    const beta = (host: HostRef.local, provider: 'custom', model: 'beta');
    const second = TokenPricing(currency: 'USD', inputPerMillion: 4, cacheHitPerMillion: 2, outputPerMillion: 20);
    await saveTokenPrice(_local, _rate);
    final turns = [_turn(), _turn(number: 2, model: 'beta'), _turn(number: 3, reported: false), _turn(number: 4)];
    final harness = ChatHarness(
      session: 's1',
      states: {'s1': ChatState(loading: false, hasMoreHistory: true, turns: turns)},
    );
    final c = ProviderContainer.test(overrides: [...harness.overrides, activeHostProvider.overrideWith(_Host.new)]);
    final totals = c.listen(cumulativeTurnCostsProvider('s1'), (_, _) {});
    await c.read(tokenPriceProvider(_local).future);
    await c.read(tokenPriceProvider(beta).future);
    expect(totals.read(), isEmpty);
    await saveTokenPrice(beta, second);
    await c.refresh(tokenPriceProvider(beta).future);
    final sum = totals.read()[2]!;
    expect(sum.amount, closeTo(2.22, 1e-9));
    expect(sum.currency, 'USD');
    expect(sum.partial, isTrue);
    expect(totals.read().keys, [2]);
    final full = TurnFootnote.variants(turns[1], pricing: second, cumulative: sum).first;
    expect(full, contains(r'$1.48'));
    expect(full, contains(r'已加载累计 约 $2.22'));
    final hidden = TurnFootnote.variants(turns[1], pricing: second, cumulative: sum, showTokens: false);
    expect(hidden.join(), isNot(contains(r'$')));
    harness.controllers['s1']!.emit(ChatState(loading: false, turns: turns));
    expect(totals.read()[2]!.partial, isFalse);
    await saveTokenPrice(
      beta,
      const TokenPricing(currency: 'CNY', inputPerMillion: 1, cacheHitPerMillion: 2, outputPerMillion: 3),
    );
    await c.refresh(tokenPriceProvider(beta).future);
    expect(totals.read(), isEmpty);
  });

  test('rates persist by host and route without changing the provider bill', () async {
    await saveTokenPrice(_local, _rate);
    final c = ProviderContainer.test();
    expect((await c.read(tokenPriceProvider(_local).future))!.currency, 'USD');
    for (final route in [
      (host: const HostRef.ssh('other'), provider: 'custom', model: 'alpha'),
      (host: HostRef.local, provider: 'another', model: 'alpha'),
      (host: HostRef.local, provider: 'custom', model: 'beta'),
    ]) {
      expect(await c.read(tokenPriceProvider(route).future), isNull);
    }
    await saveTokenPrice(_local, null);
    expect(await ProviderContainer.test().read(tokenPriceProvider(_local).future), isNull);
  });

  testWidgets('the usage sheet cannot price a previous chat against another host', (tester) async {
    final host = _Host();
    final harness = ChatHarness(session: 's1', connected: false, usage: const {'s1': _usage});
    await tester.pumpWidget(
      testApp(const Scaffold(), overrides: [...harness.overrides, activeHostProvider.overrideWith(() => host)]),
    );
    unawaited(showUsageSheet(tester.element(find.byType(Scaffold)), sessionId: 's1', turns: [_turn()]));
    await pumpFrames(tester);
    expect(find.text(appL10n.activityTokenPricing), findsOneWidget);
    host.switchHost();
    await pumpFrames(tester);
    expect(find.text(appL10n.activityTokenPricing), findsNothing);
    expect(find.text(appL10n.voiceScribeHostChanged), findsOneWidget);
  });

  testWidgets('editing rates updates the session estimate and clearing removes it', (tester) async {
    usePhoneView(tester);
    final turns = [_turn()];
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                Consumer(
                  builder: (_, ref, _) {
                    final (:pricing, :editable) = watchSessionPrice(
                      ref,
                      turns,
                      _usage,
                      const ModelSelection(provider: 'custom', model: 'switched'),
                    );
                    expect(editable?.model, _model.model);
                    return Column(
                      children: [
                        SessionUsageSections(usage: _usage, pricing: pricing),
                        TokenPriceButton(model: editable!),
                      ],
                    );
                  },
                ),
                TraceUsageFooter(trace: turns.single),
              ],
            ),
          ),
        ),
      ),
    );
    await pumpFrames(tester);
    final estimate = find.textContaining(r'$0.7400', findRichText: true);
    final open = find.text(appL10n.activityTokenPricing);
    expect(estimate, findsNothing);
    await tester.tap(open);
    await pumpFrames(tester);
    await tester.tap(find.text('USD'));
    final fields = find.byType(TextFormField);
    for (final (i, text) in ['-2', '1', '10'].indexed) {
      await tester.enterText(fields.at(i), text);
    }
    await tester.tap(find.text(appL10n.commonSave));
    await pumpFrames(tester);
    expect(find.text(appL10n.activityTokenPriceInvalid), findsOneWidget);
    await tester.enterText(fields.first, '2');
    await tester.tap(find.text(appL10n.commonSave));
    await pumpFrames(tester);
    expect(estimate, findsOneWidget);
    expect(
      find.textContaining(appL10n.activityTraceEstimatedCost(turnCostLabel(turns.single, price: _rate)!)),
      findsOneWidget,
    );
    await tester.tap(open);
    await pumpFrames(tester);
    // A changed rate is asked about before the sheet closes; the saved one stays.
    await tester.enterText(fields.first, '9');
    await tester.pump();
    await tester.binding.handlePopRoute();
    await pumpFrames(tester);
    await tester.tap(find.text(appL10n.botsDiscard));
    await pumpFrames(tester);
    expect(estimate, findsOneWidget);
    await tester.tap(open);
    await pumpFrames(tester);
    await tester.tap(find.text(appL10n.commonClear));
    await pumpFrames(tester);
    expect(estimate, findsNothing);
  });
}

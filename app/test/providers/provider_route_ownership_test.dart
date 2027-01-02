import 'dart:async';

import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/providers_state.dart';
import 'package:dsh_app/state/subscriptions_state.dart';
import 'package:dsh_app/ui/providers/model_context_page.dart';
import 'package:dsh_app/ui/providers/provider_detail_page.dart';
import 'package:dsh_app/ui/providers/provider_form_page.dart';
import 'package:dsh_app/ui/providers/provider_model_page.dart';
import 'package:dsh_app/ui/providers/subscription_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart' show goldenApp;
import 'support.dart';

const _contextPage = ModelContextPage(
  subscription: Subscription.chatgpt,
  route: 'openai-codex',
  modelId: 'model',
  modelName: 'Model',
);

class _LoadingBackend extends FakeProviderBackend {
  _LoadingBackend() : super(profiles: const [gateway]);

  final ready = Completer<void>();

  @override
  Future<ProviderSettings?> read() async {
    await ready.future;
    return super.read();
  }
}

Future<NavigatorState> _open(
  WidgetTester tester,
  Widget page,
  FakeProviderBackend backend,
  FakeSubscriptionBackend bridge, {
  FakeProviderBackend? other,
  FakeSubscriptionBackend? otherBridge,
}) async {
  SharedPreferences.setMockInitialValues({});
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 1300);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    goldenApp(
      home: const Scaffold(body: Text('Home')),
      brightness: Brightness.light,
      animations: true,
      overrides: [
        ...providerOverrides(backend, subscriptions: bridge).skip(2),
        providerBackendProvider.overrideWith((ref) => ref.watch(activeHostProvider).isLocal ? backend : other),
        subscriptionBackendProvider.overrideWith((ref) => ref.watch(activeHostProvider).isLocal ? bridge : otherBridge),
        modelCatalogProvider.overrideWith(
          (ref) async => const ModelCatalog(defaultSelection: null, routableProviders: [], groups: [], failures: []),
        ),
      ],
    ),
  );
  final navigator = Navigator.of(tester.element(find.text('Home')));
  unawaited(navigator.push<void>(MaterialPageRoute(builder: (_) => const Scaffold(body: Text('Provider list')))));
  await settle(tester);
  unawaited(navigator.push<Object?>(MaterialPageRoute(builder: (_) => page)));
  await settle(tester);
  return navigator;
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await settle(tester);
}

void main() {
  for (final action in ['channel', 'model', 'context', 'delete', 'sign out']) {
    testWidgets('a slow $action write finishing during back navigation leaves the previous page open', (tester) async {
      final done = Completer<void>();
      final backend = FakeProviderBackend(
        isLocal: false,
        profiles: const [
          gateway,
          ProviderProfile(route: 'openai-codex', displayName: 'ChatGPT'),
        ],
      )..pendingWrite = done.future;
      final bridge = FakeSubscriptionBackend(
        statuses: const [SubscriptionStatus(subscription: Subscription.chatgpt, signedIn: true)],
      )..pendingWrite = done.future;
      final page = switch (action) {
        'channel' => ProviderFormPage(existing: CustomProvider.fromProfile(gateway)),
        'model' => const ProviderDetailPage(providerId: 'custom-mygw'),
        'context' => _contextPage,
        'delete' => const ProviderDetailPage(providerId: 'custom-mygw'),
        _ => const SubscriptionPage(subscription: Subscription.chatgpt),
      };
      final navigator = await _open(tester, page, backend, bridge);
      switch (action) {
        case 'channel':
          await tester.enterText(find.byType(TextField).first, 'Updated channel');
          await _tap(tester, find.text('保存'));
        case 'model':
          await _tap(tester, find.text('kimi-k2-0905'));
          expect(find.byType(ProviderModelPage), findsOneWidget);
          await tester.enterText(find.byType(TextField).first, 'Updated model');
          await _tap(tester, find.text('保存'));
        case 'context':
          await tester.enterText(find.byType(TextField), '128K');
          await _tap(tester, find.text('保存'));
        case 'delete':
          await _tap(tester, find.text('删除渠道'));
          await _tap(tester, find.widgetWithText(FilledButton, '删除'));
        case 'sign out':
          await _tap(tester, find.text('退出登录'));
          await _tap(tester, find.widgetWithText(FilledButton, '退出登录'));
      }
      navigator.pop();
      done.complete();
      await tester.idle();
      await settle(tester);
      switch (action) {
        case 'channel':
          expect(backend.profiles.first.displayName, 'Updated channel');
        case 'model':
          expect(backend.profiles.first.models.last.name, 'Updated model');
        case 'context':
          expect(backend.callNames, contains('setModelOverride'));
        case 'delete':
          expect(backend.callNames, contains('remove'));
        case 'sign out':
          expect(bridge.calls, contains('signOut:openai-codex'));
      }
      expect(action == 'model' ? find.byType(ProviderDetailPage) : find.text('Provider list'), findsOneWidget);
    });
  }

  for (final action in ['model', 'context', 'delete', 'sign out']) {
    testWidgets('a $action prompt opened on one host cannot write to the next host', (tester) async {
      FakeProviderBackend backend() => FakeProviderBackend(
        profiles: const [
          gateway,
          ProviderProfile(route: 'openai-codex', displayName: 'ChatGPT'),
        ],
      );
      FakeSubscriptionBackend bridge() => FakeSubscriptionBackend(
        statuses: const [SubscriptionStatus(subscription: Subscription.chatgpt, signedIn: true)],
      );
      final first = backend();
      final other = backend();
      final firstBridge = bridge();
      final otherBridge = bridge();
      final page = switch (action) {
        'context' => _contextPage,
        'sign out' => const SubscriptionPage(subscription: Subscription.chatgpt),
        _ => const ProviderDetailPage(providerId: 'custom-mygw'),
      };
      final navigator = await _open(tester, page, first, firstBridge, other: other, otherBridge: otherBridge);
      switch (action) {
        case 'model':
          await _tap(tester, find.text('kimi-k2-0905'));
          await tester.enterText(find.byType(TextField).first, 'Rename only on A');
        case 'context':
          await tester.enterText(find.byType(TextField), '128K');
        case 'delete':
          await _tap(tester, find.text('删除渠道'));
        case 'sign out':
          await _tap(tester, find.text('退出登录'));
      }
      final container = ProviderScope.containerOf(navigator.context, listen: false);
      container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
      await settle(tester);
      expect(container.read(providerBackendProvider), same(other));
      expect(container.read(subscriptionBackendProvider), same(otherBridge));
      final label = switch (action) {
        'delete' => '删除',
        'sign out' => '退出登录',
        _ => '保存',
      };
      await _tap(tester, find.widgetWithText(FilledButton, label));
      for (final host in [other, first]) {
        expect(host.callNames.where((call) => call != 'read'), isEmpty);
      }
      for (final account in [otherBridge, firstBridge]) {
        expect(account.calls.where((call) => call.startsWith('signOut:')), isEmpty);
      }
    });
  }

  testWidgets('the subscription list refreshes even when sign out finishes after the page is gone', (tester) async {
    final done = Completer<void>();
    final bridge = FakeSubscriptionBackend(
      statuses: const [SubscriptionStatus(subscription: Subscription.chatgpt, signedIn: true)],
    )..pendingWrite = done.future;
    final navigator = await _open(
      tester,
      const SubscriptionPage(subscription: Subscription.chatgpt),
      sampleBackend(),
      bridge,
    );
    final container = ProviderScope.containerOf(navigator.context, listen: false);
    final watch = container.listen(subscriptionsProvider, (_, _) {});
    addTearDown(watch.close);
    expect(watch.read().value?.of(Subscription.chatgpt)?.signedIn, isTrue);
    await _tap(tester, find.text('退出登录'));
    await _tap(tester, find.widgetWithText(FilledButton, '退出登录'));
    navigator.pop();
    await settle(tester);
    expect(find.byType(SubscriptionPage), findsNothing);
    done.complete();
    await settle(tester);
    expect(watch.read().value?.of(Subscription.chatgpt)?.signedIn, isFalse);
    expect(find.text('Provider list'), findsOneWidget);
  });

  testWidgets('switching hosts hides stale channel actions until the new list is ready', (tester) async {
    final other = _LoadingBackend();
    final navigator = await _open(
      tester,
      const ProviderDetailPage(providerId: 'custom-mygw'),
      sampleBackend(),
      FakeSubscriptionBackend(),
      other: other,
    );
    expect(find.text('删除渠道'), findsOneWidget);
    final scope = ProviderScope.containerOf(navigator.context, listen: false);
    scope.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    await settle(tester);
    expect(find.text('删除渠道'), findsNothing);
    other.ready.complete();
    await settle(tester);
    expect(find.text('删除渠道'), findsOneWidget);
  });

  testWidgets('model fields cannot accept unsaved edits while confirming a slow write', (tester) async {
    final done = Completer<void>();
    final backend = sampleBackend()..pendingWrite = done.future;
    await _open(tester, const ProviderDetailPage(providerId: 'custom-mygw'), backend, FakeSubscriptionBackend());
    await _tap(tester, find.text('kimi-k2-0905'));
    await tester.enterText(find.byType(TextField).first, 'Saved model');
    await _tap(tester, find.text('保存'));
    final fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields, hasLength(3));
    expect(fields.every((field) => field.enabled == false), isTrue);
    done.complete();
    await settle(tester);
    expect(backend.profiles.first.models.last.name, 'Saved model');
    expect(find.byType(ProviderDetailPage), findsOneWidget);
  });

  testWidgets('a slow clipboard response cannot replace a key typed in the meantime', (tester) async {
    final read = Completer<String>();
    var reads = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        reads++;
        return {'text': await read.future};
      }
      return null;
    });
    await _open(tester, const ProviderFormPage(), sampleBackend(), FakeSubscriptionBackend());
    await _tap(tester, find.text('粘贴'));
    expect(reads, 1);
    final field = find.byWidgetPredicate((item) => item is TextField && item.obscureText);
    await tester.enterText(field, 'typed-during-read');
    read.complete('late-clipboard-value');
    await settle(tester);
    expect(tester.widget<TextField>(field).controller!.text, 'typed-during-read');
  });

  testWidgets('an external credential binding change does not redirect a pending key edit', (tester) async {
    final backend = sampleBackend(isLocal: false);
    final original = Map.of(backend.stored);
    await _open(
      tester,
      ProviderFormPage(existing: CustomProvider.fromProfile(gateway)),
      backend,
      FakeSubscriptionBackend(),
    );
    final field = find.byWidgetPredicate((item) => item is TextField && item.obscureText);
    await tester.enterText(field, 'edited-key');
    await backend.update(gateway.route, apiKeyEnv: 'OTHER_CREDENTIAL');
    backend.notifyChanged();
    await settle(tester);
    await _tap(tester, find.text('保存'));
    expect(backend.stored, original);
    expect(tester.widget<TextField>(field).controller!.text, 'edited-key');
    expect(find.textContaining('渠道刚被改过'), findsOneWidget);
  });

  testWidgets('changing the same context in another editor reports a conflict and keeps local input', (tester) async {
    final backend = FakeProviderBackend(
      profiles: const [
        ProviderProfile(
          route: 'openai-codex',
          displayName: 'ChatGPT',
          modelOverrides: {'model': ModelOverride(contextWindow: 131072)},
        ),
      ],
    );
    await _open(tester, _contextPage, backend, FakeSubscriptionBackend());
    await tester.enterText(find.byType(TextField), '256K');
    await _tap(tester, find.text('保存'));
    expect(backend.callNames, isNot(contains('setModelOverride')));
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '256K');
    expect(find.textContaining('渠道刚被改过'), findsOneWidget);
  });
}

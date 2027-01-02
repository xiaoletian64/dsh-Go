import 'dart:async';

import 'package:dsh_app/companion/companion_agent.dart';
import 'package:dsh_app/companion/companion_mind.dart';
import 'package:dsh_app/companion/companion_screen_observer.dart';
import 'package:dsh_app/ui/companion/companion_screen_rows.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart';

void main() {
  testWidgets('screen settings show only the current skip reason and ignore retired captures', (tester) async {
    const phone = MethodChannel('dsh/phone');
    const states = MethodChannel('dsh/companion_screen/state');
    final messenger = tester.binding.defaultBinaryMessenger;
    var generation = 1;
    var resident = false;
    final oldCapture = Completer<String>();
    var pending = true;
    var status = 'phone_busy';
    messenger.setMockMethodCallHandler(states, (_) async => null);
    messenger.setMockMethodCallHandler(phone, (call) async {
      final args = call.arguments as Map?;
      if (call.method == 'companionScreenState') {
        if (args?['op'] == 'resident') resident = args?['active'] == true;
        return {
          'generation': generation,
          'enabled': true,
          'resident_active': resident,
          'accessibility': true,
          'frequency': 'live',
        };
      }
      if (call.method == 'companionScreenSample') {
        if (pending) {
          pending = false;
          return {'status': await oldCapture.future};
        }
        return {'status': status, 'package_name': 'private.example', 'window_title': 'private title'};
      }
      return null;
    });
    final agent = CompanionAgent(
      client: () => throw StateError('a skipped capture must not request a model'),
      mind: () => const CompanionMind.deepseek(),
    );
    final screen = CompanionScreenObserver(agent: agent);
    try {
      screen.start();
      await tester.pumpWidget(goldenApp(
        brightness: Brightness.light,
        home: Scaffold(body: CompanionScreenRow(screen: screen, around: true, onTap: () {})),
      ));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(pending, isFalse);
      for (final entry in const {
        'phone_busy': '上次正在操控手机，已跳过看屏',
        'protected': '上次跳过了受保护或不适合读取的画面',
        'ocr_unavailable': '上次未读到可用文字，请检查本机文字识别',
      }.entries) {
        generation++;
        status = entry.key;
        await screen.refresh();
        expect(screen.captureIssue.value, isNull);
        await tester.pump(const Duration(seconds: 2));
        if (!oldCapture.isCompleted) oldCapture.complete('ocr_unavailable');
        await tester.pump();
        expect(find.textContaining(entry.value), findsOneWidget);
        expect(find.textContaining('private'), findsNothing);
        expect(screen.captureIssue.value, entry.key);
      }
      screen.stop();
      await tester.pump();
      expect(screen.captureIssue.value, isNull);
      expect(find.textContaining('上次未读到'), findsNothing);
    } finally {
      if (!oldCapture.isCompleted) oldCapture.complete('unchanged');
      await tester.pumpWidget(const SizedBox());
      screen.dispose();
      agent.dispose();
      await tester.pump();
      messenger.setMockMethodCallHandler(phone, null);
      messenger.setMockMethodCallHandler(states, null);
    }
  });

  testWidgets('watching via projection requires usage access, accessibility does not', (tester) async {
    const channel = MethodChannel('dsh/phone');
    final messenger = tester.binding.defaultBinaryMessenger;
    var state = <String, Object?>{'enabled': true, 'projection_active': true, 'usage_access': false};
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'companionScreenState');
      expect(call.arguments, isNull);
      return state;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final agent = CompanionAgent(
      client: () => throw StateError('unexpected request'),
      mind: () => const CompanionMind.deepseek(),
    );
    addTearDown(agent.dispose);
    final observer = CompanionScreenObserver(agent: agent);
    addTearDown(observer.dispose);
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        home: Scaffold(
          body: CompanionScreenRow(screen: observer, around: true, onTap: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('看不到屏幕，点开授权'), findsOneWidget);

    Future<void> refresh(Map<String, Object?> next, String expected) async {
      state = {'enabled': true, ...next};
      await observer.refresh();
      await tester.pumpAndSettle();
      expect(find.text(expected), findsOneWidget);
    }

    await refresh({'projection_active': true, 'usage_access': true}, '在看 · 正常');
    await refresh({'projection_active': true, 'usage_access': false}, '看不到屏幕，点开授权');
    await refresh({'accessibility': true, 'usage_access': false}, '在看 · 正常');
    await refresh({'accessibility': true, 'frequency': 'silent'}, '在看 · 只看');
    await refresh({'projection_active': true}, '在看 · 正常'); // Older native snapshots omit usage access.

    // The resident service in the parent widget can be up before its
    // observer is attached. An old model error must not mask this gap.
    const stopped = {'resident_active': false, 'last_silent_reason': 'no_model'};
    await refresh(stopped, '看不到屏幕，点开授权');
    await refresh({...stopped, 'accessibility': true}, '看屏尚未启动，试试重新开启「她一直在」');
    const active = {'resident_active': true, 'accessibility': true};
    final readAt = DateTime(2026, 2, 3, 8, 45);
    final date = MaterialLocalizations.of(tester.element(find.byType(CompanionScreenRow))).formatShortDate(readAt);
    final observed = {'last_observed_at_ms': readAt.millisecondsSinceEpoch};
    await refresh({...active, ...observed}, '在看 · 正常\n上次读取屏幕 $date 08:45');
    await refresh({...active, ...observed, 'frequency': 'silent'}, '在看 · 只看\n上次读取屏幕 $date 08:45');
    await refresh({...observed, 'projection_active': true, 'usage_access': false}, '看不到屏幕，点开授权');
    await refresh({...stopped, ...observed, 'accessibility': true}, '看屏尚未启动，试试重新开启「她一直在」');
    for (final entry in const {
      'no_model': '上次没有可用模型，请检查模型设置',
      'quota': '上次已达每小时开口上限，可稍后再试或调整上限',
      'request_failed': '上次请求失败，请检查网络和模型设置',
      'permission_required': '上次缺少看屏权限，请检查授权',
    }.entries) {
      await refresh({...active, 'last_silent_reason': entry.key}, '在看 · 正常\n${entry.value}');
    }
    await refresh({...active, 'frequency': 'silent', 'last_silent_reason': 'quota'}, '在看 · 只看');
    await refresh({...active, 'last_silent_reason': 'other'}, '在看 · 正常');
    await refresh({...active, 'last_silent_reason': null}, '在看 · 正常');
  });
}

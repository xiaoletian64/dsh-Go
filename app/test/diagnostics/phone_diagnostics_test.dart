import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/diagnostics/diagnostics_bundle.dart';
import 'package:dsh_app/diagnostics/diagnostics_channel.dart';
import 'package:dsh_app/diagnostics/diagnostics_markdown.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/ios_phone_link_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/voice_settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/zip_reader.dart';

class _Runtime extends LocalRuntimeController {
  @override
  LocalRuntimeState build() => const LocalRuntimeState(loaded: true);
}

class _Settings extends SettingsController {
  @override
  AppSettings build() => const AppSettings(loaded: true);
}

class _Bridge extends RuntimeBridge {
  @override
  Stream<RuntimeEvent> get events => const Stream.empty();
  @override
  Future<List<String>> logs({int lines = 500}) async => const [];
  @override
  Future<List<String>> failureLog() async => const ['ERR_IOS_HOST_HEAP_LIMIT'];
}

class _Diagnostics extends DiagnosticsChannel {
  NativeDiagnostics facts = const NativeDiagnostics();
  @override
  Future<NativeDiagnostics> info() async => facts;
  @override
  Future<List<String>> engineLog({int maxBytes = 512 * 1024}) async => const [];
}

class _Voice extends VoiceSettingsController {
  @override
  VoiceMode build() => VoiceMode.auto;
  @override
  Future<VoiceMode> ready() async => VoiceMode.auto;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dsh/phone');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late ProviderContainer container;
  late _Diagnostics diagnostics;
  final calls = <String>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls.clear();
    diagnostics = _Diagnostics();
    container = ProviderContainer(
      overrides: [
        localRuntimeProvider.overrideWith(_Runtime.new),
        settingsProvider.overrideWith(_Settings.new),
        runtimeBridgeProvider.overrideWithValue(_Bridge()),
        diagnosticsChannelProvider.overrideWithValue(diagnostics),
        voiceSettingsProvider.overrideWith(_Voice.new),
      ],
    );
  });
  tearDown(() {
    container.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<DiagnosticsSnapshot> collect() =>
      container.read(Provider((ref) => collectDiagnostics(ref, DateTime.utc(2026, 11, 5))));

  Map summary(DiagnosticsSnapshot snapshot) {
    final file = readZip(DiagnosticsBundle.build(snapshot)).singleWhere((e) => e.name == 'summary.json');
    return jsonDecode(utf8.decode(file.data)) as Map;
  }

  test('iOS background settings and active grants are separate facts', () async {
    diagnostics.facts = const NativeDiagnostics(device: {'platform': 'ios'});
    const runtime = MethodChannel('dsh/runtime');
    addTearDown(() => messenger.setMockMethodCallHandler(runtime, null));
    messenger.setMockMethodCallHandler(runtime, (call) async {
      expect(call.method, 'backgroundProtection');
      return {
        'supported': true,
        'audioEnabled': true,
        'audioActive': false,
        'locationEnabled': true,
        'locationActive': true,
      };
    });
    final snapshot = await collect();
    expect(summary(snapshot)['performance']['iosBackgroundProtection'], {
      'audioEnabled': true,
      'audioActive': false,
      'locationEnabled': true,
      'locationActive': true,
    });
    expect(diagnosticsMarkdown(snapshot), contains('audioEnabled=true audioActive=false'));
    expect(diagnosticsMarkdown(snapshot), contains('ERR_IOS_HOST_HEAP_LIMIT'));
  });

  for (final connected in [false, true]) {
    test('exports fresh configured accessibility with connected=$connected', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        expect(call.method, 'status');
        return {
          'enabled': true,
          'bridgeListening': true,
          'a11y': {'enabled': true, 'serviceConnected': connected},
          'task': {
            'app': 'PRIVATE_APP',
            'description': 'PRIVATE_TASK',
            'interjections': ['PRIVATE_INPUT'],
          },
          'clipboard': 'PRIVATE_CLIPBOARD',
        };
      });
      final snapshot = await collect();
      expect(snapshot.failureLog, isEmpty);
      expect(summary(snapshot)['phone'], {
        'available': true,
        'enabled': true,
        'bridgeListening': true,
        'a11y': {'enabled': true, 'serviceConnected': connected},
      });
      final markdown = diagnosticsMarkdown(snapshot);
      expect(markdown, contains('无障碍开关：true · 服务已连接：$connected'));
      final exported = readZip(DiagnosticsBundle.build(snapshot)).map((e) => utf8.decode(e.data)).join();
      expect('$exported\n$markdown', isNot(contains('PRIVATE_')));
      expect(calls, ['status']);
    });
  }

  test('exports only a known screen confirmation mode from the status sample', () async {
    for (final mode in ['ask', 'task', 'always', 'PRIVATE_UNKNOWN', null]) {
      calls.clear();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return {
          'enabled': true,
          'confirmMode': mode,
          'alwaysAllowPackages': ['PRIVATE_APP'],
        };
      });
      final snapshot = await collect();
      final phone = summary(snapshot)['phone'] as Map;
      final markdown = diagnosticsMarkdown(snapshot);
      if (mode != null && mode != 'PRIVATE_UNKNOWN') {
        expect(phone['confirmMode'], mode);
        expect(markdown, contains('屏幕确认方式（设置值）：$mode'));
      } else {
        expect(phone, isNot(contains('confirmMode')));
        expect(markdown, isNot(contains('屏幕确认方式')));
      }
      expect('$phone $markdown', isNot(contains('PRIVATE_')));
      expect(calls, ['status']);
    }
  });

  test('#3527 reports background readiness and parked resources without exporting task identities', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return {
        'enabled': true,
        'bridgeListening': true,
        'a11y': {'enabled': true, 'serviceConnected': true},
        'background': {
          'mode': 'off',
          'privileged': {
            'v': 1,
            'mode': 'shizuku',
            'supportedModes': ['shizuku'],
            'ready': false,
            'reason': 'PRIVATE_REASON',
          },
          'parallelism': {
            'v': 1,
            'configuredLimit': 3,
            'effectiveLimit': 0,
            'heldSlots': 3,
            'reason': 'connectionRequired',
          },
        },
        'taskProtocol': 1,
        'tasks': [
          {'id': 21, 'sessionId': 'PRIVATE_FAILED', 'finishing': true, 'cleanupFailed': true},
          {'id': 22, 'sessionId': 'PRIVATE_ACTIVE', 'finishing': true, 'cleanupFailed': true},
          {'id': 23, 'active': true, 'waived': true, 'app': 'PRIVATE_APP'},
          {'id': 24, 'active': true, 'waitingForScreen': 'background'},
          {'id': 25, 'stopped': true, 'waived': true, 'stopSource': 'PRIVATE_STOP'},
        ],
        'parkedBackgroundDisplays': [
          {'taskId': 19, 'sessionId': 'PRIVATE_SESSION', 'releasing': false, 'cleanupFailed': false},
          {'taskId': 20, 'sessionId': 'PRIVATE_OTHER', 'releasing': true, 'cleanupFailed': false},
          {'taskId': 21, 'sessionId': 'PRIVATE_FAILED', 'releasing': false, 'cleanupFailed': true},
        ],
      };
    });
    final snapshot = await collect();
    expect((summary(snapshot)['phone'] as Map)['background'], {
      'mode': 'shizuku',
      'ready': false,
      'heldSlots': 3,
      'effectiveLimit': 0,
      'reason': 'connectionRequired',
      'parked': 3,
      'releasing': 1,
      'cleanupFailed': 2,
    });
    expect((summary(snapshot)['phone'] as Map)['tasks'], {'active': 2, 'waived': 1, 'waiting': 1, 'stopped': 1});
    final markdown = diagnosticsMarkdown(snapshot);
    expect(markdown, contains('后台屏通道：shizuku · 就绪：false'));
    expect(markdown, contains('暂存：3 · 回收中：1 · 清理失败：2'));
    expect(markdown, contains('活跃任务：2 · 其中本轮免确认：1 · 等待资源：1 · 已停止：1'));
    final exported = readZip(DiagnosticsBundle.build(snapshot)).map((e) => utf8.decode(e.data)).join();
    expect('$exported\n$markdown', isNot(contains('PRIVATE_')));
    expect(calls, ['status']);
  });

  test('a new collection reads the new status instead of retaining prior facts', () async {
    var enabled = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return {
        'enabled': enabled,
        'bridgeListening': enabled,
        'a11y': {'enabled': enabled, 'serviceConnected': enabled},
      };
    });
    expect((summary(await collect())['phone'] as Map)['enabled'], true);
    enabled = false;
    expect(summary(await collect())['phone'], {
      'available': true,
      'enabled': false,
      'bridgeListening': false,
      'a11y': {'enabled': false, 'serviceConnected': false},
    });
    expect(calls, ['status', 'status']);
  });

  testWidgets('an unanswered status times out without blocking the bundle', (tester) async {
    final response = Completer<Object?>();
    messenger.setMockMethodCallHandler(channel, (call) {
      calls.add(call.method);
      return response.future;
    });
    DiagnosticsSnapshot? snapshot;
    final collecting = collect().then((value) => snapshot = value);
    await tester.pump();
    expect(calls, ['status']);
    expect(snapshot, isNull);
    await tester.pump(const Duration(seconds: 5));
    await collecting;
    expect(summary(snapshot!)['phone'], {'available': false});
    expect(summary(snapshot!)['runtime'], isNotEmpty);
    // Finish the fake platform reply; no wall-clock wait is involved.
    response.complete({
      'enabled': true,
      'a11y': {'enabled': true, 'serviceConnected': true},
    });
    await tester.pump();
    expect(summary(snapshot!)['phone'], {'available': false});
  });

  for (final unavailable in ['missing', 'platform-error']) {
    test('$unavailable leaves the original diagnostics usable and reports unknown', () async {
      if (unavailable == 'platform-error') {
        messenger.setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(code: 'failed', message: 'PRIVATE_NATIVE_DETAIL');
        });
      }
      final snapshot = await collect();
      expect(summary(snapshot)['phone'], {'available': false});
      expect(summary(snapshot)['runtime'], isNotEmpty);
      final markdown = diagnosticsMarkdown(snapshot);
      expect(markdown, contains('手机状态不可用'));
      expect(markdown, isNot(contains('无障碍开关：false')));
      expect(markdown, isNot(contains('PRIVATE_NATIVE_DETAIL')));
    });
  }

  testWidgets('iOS exports observed link facts without waking the link or leaking pairing and app details', (
    tester,
  ) async {
    const link = MethodChannel('dsh/phone_link');
    const events = MethodChannel('dsh/phone_link/events');
    messenger.setMockMethodCallHandler(channel, (_) async => {'enabled': true, 'bridgeListening': true});
    messenger.setMockMethodCallHandler(events, (call) async => null);
    messenger.setMockMethodCallHandler(link, (call) async {
      calls.add(call.method);
      return {
        'enabled': true,
        'buildAvailable': true,
        'xctestEnabled': false,
        'pairing': {'present': true, 'code': 'PRIVATE_PAIRING'},
        'appRoutes': {'PRIVATE_APP': 'xctest'},
        'clipboard': {'pendingRestore': true},
        'connection': {
          'phase': 'faulted',
          'code': 'ERR_PHONE_STOP_UNCONFIRMED',
          'stage': 'PRIVATE_STAGE',
          'checks': {'vpnReachable': true, 'PRIVATE_CHECK': true},
        },
        'ddiCache': {'readyToMount': true},
        'lastCheck': {
          'time': 1794000000,
          'connection': {
            'phase': 'ready',
            'code': 'OK',
            'checks': {'pairingVerified': true, 'ddiMounted': false},
            'capabilities': {'screenshot': true, 'apps': true, 'touch': false, 'PRIVATE_CAP': true},
          },
        },
      };
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(link, null);
      messenger.setMockMethodCallHandler(events, null);
    });

    final before = await collect();
    expect((summary(before)['phone'] as Map)['iosLink'], {'observed': false});
    expect(diagnosticsMarkdown(before), contains('尚未观察到状态'));
    expect(calls, isEmpty);
    expect(container.exists(phoneLinkProvider), isFalse);
    container.read(phoneLinkProvider); // Simulate opening the setup page.
    await tester.pump();
    final snapshot = await collect();
    final phone = summary(snapshot)['phone'] as Map;
    expect(phone, isNot(contains('a11y')));
    final facts = phone['iosLink'] as Map;
    expect(facts['phase'], 'faulted');
    expect(facts['checks'], {'vpnReachable': true});
    expect(facts['pairingPresent'], true);
    expect(facts['xctestEnabled'], false);
    expect(facts['ddiCached'], true);
    expect(facts['lastCheck'], {
      'phase': 'ready',
      'passed': true,
      'checks': {'pairingVerified': true, 'ddiMounted': false},
      'capabilities': {'screenshot': true, 'apps': true, 'touch': false},
    });
    final markdown = diagnosticsMarkdown(snapshot);
    expect(markdown, contains('faulted'));
    expect(markdown, contains('ddiMounted'));
    expect(markdown, isNot(contains('无障碍开关')));
    expect('$phone $markdown', isNot(contains('PRIVATE_')));
    expect('$phone $markdown', isNot(contains('clipboard')));
    expect(calls, ['status']);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}

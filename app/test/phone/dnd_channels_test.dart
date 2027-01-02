// 不打扰模式's channel picker against the versioned status block: what each
// channel says about itself, that only an explicit tap picks one (root only
// after its notice), that a failure shows its own reason, that 保持 is the
// in-use channel's own switch, and that an old native module keeps the
// three-way page.

import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/ui/phone/background_preview.dart';
import 'package:dsh_app/state/phone_state.dart';
import 'package:dsh_app/ui/common/app_sheet.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_app/ui/common/risk_notice.dart';
import 'package:dsh_app/ui/phone/dnd_mode_page.dart';
import 'package:dsh_app/ui/phone/phone_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'harness.dart';
import 'support.dart';

/// The row of channel [title].
Finder channel(String title) => find.ancestor(of: find.text(title), matching: find.byType(ListPageRow)).first;

/// [text] inside the row of channel [title].
Finder inRow(String title, String text) => find.descendant(of: channel(title), matching: find.text(text));

ButtonStyleButton button(WidgetTester tester, String label) => tester.widget<ButtonStyleButton>(
  find.ancestor(of: find.text(label), matching: find.bySubtype<ButtonStyleButton>()).first,
);

/// Calls that would pick a channel, ask for a permission or start su.
const _acting = {'setBackgroundMode', 'prepareRoot', 'requestShizukuPermission', 'grantSecureSettings'};

Iterable<String> acting(FakePhoneNative native) => native.methods.where(_acting.contains);

Future<void> open(WidgetTester tester, String title) => openPhoneChannel(tester, title);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Map<String, Object?> previewStatus(int revision) {
    final status = privilegedStatus(mode: 'shizuku', ready: true, provider: 'shizuku', running: true, granted: true);
    return {
      ...status,
      'statusRevision': revision,
      'task': {'id': 7, 'active': true},
      'background': {
        ...(status['background'] as Map).cast<String, Object?>(),
        'preview': {'v': 1, 'enabled': true},
      },
    };
  }

  testWidgets('HD is opt-in and changes only the preview quality on capable modules', (tester) async {
    Map<String, Object?> capable(int revision, {bool enabled = true}) {
      final status = previewStatus(revision);
      return {
        ...status,
        'background': {
          ...(status['background'] as Map),
          'preview': {'v': 1, 'enabled': enabled, 'hd': false},
        },
      };
    }

    final native = FakePhoneNative(status: previewStatus(1));
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    expect(find.text(appL10n.phonePreviewHd), findsNothing);
    native.push(capable(2));
    await settlePhone(tester);
    final toggle = find.descendant(of: channel(appL10n.phonePreviewHd), matching: find.byType(Switch));
    expect(tester.widget<Switch>(toggle).value, isFalse);
    native.calls.clear();
    await tester.tap(toggle);
    await settlePhone(tester);
    expect(native.methods, ['setBackgroundPreviewHd', 'status']);
    expect(native.calls.first.arguments, {'hd': true});
    expect(tester.widget<Switch>(toggle).value, isTrue);
    native.push(capable(4, enabled: false));
    await settlePhone(tester);
    expect(find.text(appL10n.phonePreviewHd), findsNothing);
  });

  testWidgets('a root risk confirmation cannot dispatch after status becomes unavailable', (tester) async {
    final native = FakePhoneNative(status: {...privilegedStatus(), 'statusRevision': 1});
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    await open(tester, 'Root');
    await tester.tap(find.text('用 Root 开启'));
    await tester.pumpAndSettle();
    expect(find.byType(RiskNoticeSheet), findsOneWidget);
    native.onStatus = () async => throw PlatformException(code: 'offline');
    expect(await containerOf(tester).read(phoneProvider.notifier).refreshStatus(), isFalse);
    await tester.tap(find.byKey(const ValueKey('risk-confirm')));
    await tester.pumpAndSettle();
    expect(acting(native), isEmpty);
  });

  testWidgets('a failed first status read does not diagnose Android compatibility and can be retried', (tester) async {
    final native = FakePhoneNative(status: previewStatus(1))
      ..onStatus = () async => throw PlatformException(code: 'offline');
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    expect(find.text(appL10n.phoneDndUnsupported), findsNothing);
    expect(find.text(appL10n.commonRetry), findsOneWidget);
    native.onStatus = null;
    native.calls.clear();
    await tester.tap(find.text(appL10n.commonRetry));
    await settlePhone(tester);
    expect(native.methods, ['status']);
    expect(find.text(appL10n.phoneDndUsing('Shizuku')), findsOneWidget);
    expect(find.text(appL10n.commonRetry), findsNothing);
  });

  testWidgets('unavailable retained DND status disables device controls and a queued preview entry', (tester) async {
    final native = FakePhoneNative(status: previewStatus(1));
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    final previewRow = channel(appL10n.phonePreviewOpen);
    expect(previewRow, findsOneWidget);
    final queuedPreview = tester.widget<ListPageRow>(previewRow).onTap!;
    final close = button(tester, appL10n.commonClose).onPressed!;
    native.onStatus = () async => throw PlatformException(code: 'offline');
    expect(await containerOf(tester).read(phoneProvider.notifier).refreshStatus(), isFalse);
    await settlePhone(tester);
    expect(phoneOf(tester).status.task.id, 7);
    expect(find.text(appL10n.phoneDndUsing('Shizuku')), findsNothing);
    expect(find.text(appL10n.phoneDndRouting), findsNothing);
    expect(find.text(appL10n.commonRetry), findsOneWidget);
    expect(tester.widget<ListPageRow>(previewRow).onTap, isNull);
    expect(button(tester, appL10n.commonClose).onPressed, isNull);
    final previewSwitch = find.descendant(of: channel(appL10n.phonePreviewTitle), matching: find.byType(Switch));
    expect(tester.widget<Switch>(previewSwitch).onChanged, isNull);
    native.calls.clear();
    queuedPreview();
    close();
    await settlePhone(tester);
    expect(find.byType(PhoneBackgroundPreviewDialog), findsNothing);
    expect(native.calls, isEmpty);
    native.onStatus = null;
    native.push(previewStatus(2));
    await settlePhone(tester);
    expect(tester.widget<ListPageRow>(previewRow).onTap, isNotNull);
    expect(button(tester, appL10n.commonClose).onPressed, isNotNull);
  });

  testWidgets('an open preview follows status availability without rebinding its task', (tester) async {
    const events = EventChannel('dsh/phone/preview');
    final calls = <String>[];
    final arguments = <Object?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(
        onListen: (args, sink) {
          calls.add('listen');
          arguments.add(args);
        },
        onCancel: (_) {
          calls.add('cancel');
        },
      ),
    );
    void resume() {
      if (tester.binding.lifecycleState == AppLifecycleState.paused) {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      }
      if (tester.binding.lifecycleState == AppLifecycleState.hidden) {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      }
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }

    resume();
    try {
      final native = FakePhoneNative(status: previewStatus(1));
      await pumpPhone(tester, const PhoneDndPage(), native: native);
      await tester.tap(find.text(appL10n.phonePreviewOpen));
      await tester.pumpAndSettle();
      expect(calls, ['listen']);
      expect(arguments, [
        {'taskId': 7},
      ]);
      native.onStatus = () async => throw PlatformException(code: 'offline');
      expect(await containerOf(tester).read(phoneProvider.notifier).refreshStatus(), isFalse);
      await tester.pumpAndSettle();
      expect(calls, ['listen', 'cancel']);
      expect(find.byType(PhoneBackgroundPreviewDialog), findsOneWidget);
      native.onStatus = null;
      native.push({
        ...previewStatus(2),
        'task': {'id': 8, 'active': true},
      });
      await tester.pumpAndSettle();
      expect(calls, ['listen', 'cancel', 'listen']);
      expect(arguments, [
        {'taskId': 7},
        {'taskId': 7},
      ]);
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      expect(calls, ['listen', 'cancel', 'listen', 'cancel']);
    } finally {
      resume();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('common connections are concise and expanding never chooses a channel', (tester) async {
    final h = await pumpPhone(
      tester,
      const PhoneDndPage(),
      native: FakePhoneNative(
        status: privilegedStatus(
          recommended: 'shizuku',
          shizukuApp: true,
          provider: 'shizuku',
          running: true,
          granted: true,
        ),
      ),
    );
    expect(channel('Shizuku'), findsOneWidget);
    expect(channel('自连 ADB'), findsOneWidget);
    expect(find.text('Root'), findsNothing);
    expect(find.text('Sui'), findsNothing);
    expect(find.text('装了 Shizuku App 的手机'), findsNothing);
    expect(acting(h.native!), isEmpty);
    await open(tester, 'Shizuku');
    expect(find.text('Shizuku 已启动并授权，接下来连接后台屏。'), findsOneWidget);
    expect(acting(h.native!), isEmpty);
    await tester.tap(find.text('用 Shizuku 开启'));
    await tester.pumpAndSettle();
    expect(h.native!.callsOf('setBackgroundMode').single.arguments, {'mode': 'shizuku'});
    expect(find.text('已连接 Shizuku'), findsOneWidget);
    expect(find.text(appL10n.phoneDndRouting), findsOneWidget);
    expect(find.text('Shizuku 已启动并授权，接下来连接后台屏。'), findsNothing);
    expect(find.text('自连 ADB'), findsNothing);
  });

  testWidgets('root not tried yet is 尚未检查, and opening or refreshing never runs su', (tester) async {
    final h = await pumpPhone(tester, const PhoneDndPage(), native: FakePhoneNative(status: privilegedStatus()));
    expect(PhoneStatus.fromMap(h.native!.status).background.root.available, isNull);
    expect(find.text('Root'), findsNothing);
    expect(find.text('未连接'), findsNothing);
    expect(find.byType(PhoneNote), findsNothing);

    h.native!.push(privilegedStatus(recommended: 'adb', paired: true));
    await settlePhone(tester);
    await leaveAndResume(tester);
    await open(tester, 'Root');
    expect(find.textContaining('选用时会请求授权'), findsOneWidget);
    expect(acting(h.native!), isEmpty);
  });

  testWidgets('root is picked only after its notice, then the root manager asks', (tester) async {
    final h = await pumpPhone(tester, const PhoneDndPage(), native: FakePhoneNative(status: privilegedStatus()));
    await open(tester, 'Root');

    // Closing the notice picks nothing.
    await tester.tap(find.text('用 Root 开启'));
    await tester.pumpAndSettle();
    expect(find.byType(RiskNoticeSheet), findsOneWidget);
    expect(find.textContaining('以 root 身份运行后台服务'), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(SheetHeader), matching: find.byType(SheetIconButton)));
    await tester.pumpAndSettle();
    expect(acting(h.native!), isEmpty);

    await tester.tap(find.text('用 Root 开启'));
    await tester.pumpAndSettle();
    expect(acting(h.native!), isEmpty);
    await tester.tap(find.byKey(const ValueKey('risk-confirm')));
    await tester.pumpAndSettle();
    expect(h.native!.callsOf('setBackgroundMode').single.arguments, {'mode': 'root'});
    expect(h.native!.callsOf('prepareRoot'), isEmpty);
  });

  testWidgets('waiting for the root manager is not a failure, and 关闭 still cancels it', (tester) async {
    final h = await pumpPhone(
      tester,
      const PhoneDndPage(),
      native: FakePhoneNative(
        status: privilegedStatus(mode: 'root', reason: '正在等待 root 授权', root: {'checked': true, 'starting': true}),
      ),
    );
    expect(find.text('正在等待 root 授权'), findsOneWidget);
    expect(inRow('Root', '等待授权'), findsOneWidget);
    expect(find.byType(PhoneNote), findsNothing);
    expect(find.text('重新申请 root 授权'), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();
    expect(h.native!.callsOf('setBackgroundMode').single.arguments, {'mode': 'off'});
  });

  testWidgets('closing successfully after a failed close removes the old error', (tester) async {
    const reason = 'Channel is still closing';
    final native = FakePhoneNative(status: privilegedStatus(mode: 'shizuku', ready: true));
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    final close = find.widgetWithText(TextButton, appL10n.commonClose);
    native.results['setBackgroundMode'] = {'ok': false, 'reason': reason};
    await tester.tap(close);
    await settlePhone(tester);
    expect(find.widgetWithText(PhoneNote, reason), findsOneWidget);

    native.results.remove('setBackgroundMode');
    await tester.tap(close);
    await settlePhone(tester);
    expect(close, findsNothing);
    expect(find.widgetWithText(PhoneNote, reason), findsNothing);
  });

  for (final (mode, label) in [('shizuku', 'Shizuku'), ('sui', 'Sui'), ('adb', '自连 ADB')]) {
    testWidgets('an authorized $label transport cannot imply a ready background display', (tester) async {
      Map<String, Object?> status(bool ready) => privilegedStatus(
        mode: mode,
        provider: mode == 'adb' ? null : mode,
        running: true,
        granted: true,
        paired: true,
        adbConnected: true,
        ready: ready,
        reason: ready ? null : '等待后台屏服务响应超时',
      );
      final native = FakePhoneNative(status: status(false));
      await pumpPhone(tester, const PhoneDndPage(), native: native);
      expect(find.text(appL10n.phoneDndUsing(label)), findsNothing);
      expect(find.text(appL10n.phoneDndChannelStatus(label, appL10n.phoneDndStateNotReady)), findsOneWidget);
      expect(find.text(appL10n.phoneGateRetest), findsOneWidget);
      expect(find.text('等待后台屏服务响应超时'), findsOneWidget);
      expect(find.textContaining('接下来连接后台屏'), findsNothing);

      native.push(status(true));
      await settlePhone(tester);
      expect(find.text(appL10n.phoneDndUsing(label)), findsOneWidget);
      await open(tester, label);
      expect(find.textContaining('接下来连接后台屏'), findsNothing);
      expect(find.text(appL10n.phoneGateRetest), findsNothing);
      expect(acting(native), isEmpty);
    });
  }

  testWidgets('a Shizuku timeout does not reappear after the same channel recovers', (tester) async {
    const timeout = '等待后台屏服务响应超时。若所选服务已运行并授权，反复超时可能与系统兼容性有关。';
    Map<String, Object?> status(bool ready) => privilegedStatus(
      mode: 'shizuku',
      provider: 'shizuku',
      running: true,
      granted: true,
      ready: ready,
      reason: ready ? null : timeout,
    );
    final native = FakePhoneNative(status: status(false));
    native.results['setBackgroundMode'] = {'ok': false, 'reason': timeout};
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    await tester.tap(find.text(appL10n.phoneGateRetest));
    await settlePhone(tester);
    expect(find.widgetWithText(PhoneNote, timeout), findsOneWidget);

    native.push(status(true));
    await settlePhone(tester);
    expect(find.widgetWithText(PhoneNote, timeout), findsNothing);
    expect(acting(native), ['setBackgroundMode']);
  });

  for (final early in [true, false]) {
    testWidgets('a channel recovers even if the recheck fails after a status change (early: $early)', (tester) async {
      const failure = 'Channel check timed out';
      Map<String, Object?> status(bool ready) => privilegedStatus(
        mode: 'shizuku',
        provider: 'shizuku',
        running: true,
        granted: true,
        ready: ready,
        reason: ready ? null : 'Waiting for the display',
      );
      final native = FakePhoneNative(status: status(false));
      await pumpPhone(tester, const PhoneDndPage(), native: native);
      final recheck = Completer<Map<String, Object?>>();
      final modes = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(phoneMethods, (call) async {
        if (call.method == 'status') return native.status;
        if (call.method != 'setBackgroundMode') return null;
        modes.add(call.arguments['mode'] as String);
        return recheck.future;
      });
      await tester.tap(find.text(appL10n.phoneGateRetest));
      await settlePhone(tester);
      if (early) {
        native.push(status(true));
        await settlePhone(tester);
      }
      recheck.complete({'ok': false, 'reason': failure});
      await settlePhone(tester);
      if (!early) {
        expect(find.widgetWithText(PhoneNote, failure), findsOneWidget);
        native.push(status(true));
        await settlePhone(tester);
      }
      expect(find.widgetWithText(PhoneNote, failure), findsNothing);
      expect(find.text(appL10n.phoneDndUsing('Shizuku')), findsOneWidget);
      native.push(status(false));
      await settlePhone(tester);
      expect(find.widgetWithText(PhoneNote, failure), findsNothing);
      expect(modes, ['shizuku']);
    });
  }

  testWidgets('late permission status clears the failed request only for its own provider', (tester) async {
    Map<String, Object?> status(String provider, bool granted) =>
        privilegedStatus(provider: provider, running: true, granted: granted, shizukuApp: true);
    final native = FakePhoneNative(status: status('shizuku', false));
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    final actions = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(phoneMethods, (call) async {
      if (call.method == 'status') return native.status;
      actions.add(call.method);
      return false;
    });
    await open(tester, 'Shizuku');
    await tester.tap(find.text(appL10n.phoneDndGrantShizuku));
    await settlePhone(tester);
    final error = find.widgetWithText(PhoneNote, appL10n.phoneDndShizukuPermissionFailed);
    expect(error, findsOneWidget);
    native.push(status('sui', true));
    await settlePhone(tester);
    expect(error, findsOneWidget);
    native.push(status('shizuku', true));
    await settlePhone(tester);
    expect(error, findsNothing);
    expect(actions, ['requestShizukuPermission']);
  });

  testWidgets('zero admission capacity explains the blocker before opening more settings', (tester) async {
    Map<String, Object?> status({required bool busy}) {
      final current = previewStatus(busy ? 1 : 2);
      (current['background'] as Map)['parallelism'] = {
        'v': 1,
        'configuredLimit': 3,
        'effectiveLimit': busy ? 0 : 3,
        'heldSlots': 0,
        'reason': busy ? 'busy' : null,
      };
      return current;
    }

    final native = FakePhoneNative(status: status(busy: true));
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    final label = appL10n.phoneBackgroundParallelBusy;
    expect(find.text(label), findsOneWidget);
    expect(find.text(appL10n.phoneDndRouting), findsNothing);
    expect(find.text(appL10n.phoneDndUsing('Shizuku')), findsNothing);
    expect(find.text(appL10n.phoneDndChannelStatus('Shizuku', appL10n.phoneDndStateNotReady)), findsOneWidget);
    expect(dndSummary(phoneOf(tester).status.background), contains(label));
    native.push(status(busy: false));
    await settlePhone(tester);
    expect(find.text(label), findsNothing);
    expect(find.text(appL10n.phoneDndRouting), findsOneWidget);
    expect(acting(native), isEmpty);
  });

  testWidgets('closing while a channel recheck is pending ignores its late error', (tester) async {
    final native = FakePhoneNative(
      status: privilegedStatus(mode: 'shizuku', provider: 'shizuku', running: true, granted: true),
    );
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    final recheck = Completer<Map<String, Object?>>();
    final modes = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(phoneMethods, (call) async {
      if (call.method == 'status') return native.status;
      if (call.method != 'setBackgroundMode') return null;
      final mode = call.arguments['mode'] as String;
      modes.add(mode);
      if (mode != 'off') return recheck.future;
      native.status = privilegedStatus();
      return {'ok': true};
    });
    await tester.tap(find.text(appL10n.phoneGateRetest));
    await settlePhone(tester);
    await tester.tap(find.widgetWithText(TextButton, appL10n.commonClose));
    await settlePhone(tester);
    expect(modes, ['shizuku', 'off']);
    const reason = 'Cancelled by close';
    recheck.complete({'ok': false, 'reason': reason});
    await settlePhone(tester);
    expect(find.widgetWithText(TextButton, appL10n.commonClose), findsNothing);
    expect(find.widgetWithText(PhoneNote, reason), findsNothing);
  });

  testWidgets('a connected Root process does not claim readiness while the display channel is unavailable', (tester) async {
    const reason = '正在切换后台通道';
    final native = FakePhoneNative(
      status: privilegedStatus(mode: 'root', reason: reason, root: {'checked': true, 'connected': true}),
    );
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    expect(inRow('Root', appL10n.phoneDndStateNotReady), findsOneWidget);
    expect(find.widgetWithText(PhoneNote, reason), findsOneWidget);
    expect(find.text(appL10n.phoneDndRootConnected), findsNothing);
    expect(find.text(appL10n.phoneGateRetest), findsOneWidget);
    expect(acting(native), isEmpty);
  });

  testWidgets('a failing channel shows its own reason and stays picked', (tester) async {
    const reason = 'root 通道已断开，请重新选择以连接';
    final h = await pumpPhone(
      tester,
      const PhoneDndPage(),
      native: FakePhoneNative(
        status: privilegedStatus(
          mode: 'root',
          reason: reason,
          root: {'checked': true, 'available': true, 'reasonCode': 'rootDisconnected'},
          provider: 'shizuku',
          shizukuApp: true,
          running: true,
          granted: true,
        ),
      ),
    );
    expect(find.text('Root · 未就绪'), findsOneWidget);
    expect(find.widgetWithText(PhoneNote, reason), findsOneWidget);
    expect(inRow('Root', '未就绪'), findsOneWidget);
    // Unfolded on its own to the one fix, which is asked for, not taken.
    expect(find.text('重新申请 root 授权'), findsOneWidget);
    // A working Shizuku is not slipped in instead.
    expect(find.text('Shizuku'), findsNothing);
    expect(acting(h.native!), isEmpty);

    // A refused choice shows the native reason too, once.
    h.native!.results['setBackgroundMode'] = {'ok': false, 'reason': reason};
    await tester.tap(find.text('重新申请 root 授权'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('risk-confirm')));
    await tester.pumpAndSettle();
    expect(h.native!.callsOf('setBackgroundMode').single.arguments, {'mode': 'root'});
    expect(find.text(reason), findsOneWidget);
  });

  testWidgets('Sui answering the Shizuku interface: Shizuku says so, Sui asks through its own dialog', (tester) async {
    final h = await pumpPhone(
      tester,
      const PhoneDndPage(),
      native: FakePhoneNative(
        status: privilegedStatus(recommended: 'sui', provider: 'sui', shizukuApp: true, running: true),
      ),
    );
    expect(find.text('Sui'), findsNothing);

    await open(tester, 'Shizuku');
    expect(find.text('这台手机的 Shizuku 接口由 Sui 提供，请改用 Sui。'), findsOneWidget);
    expect(find.text('用 Shizuku 开启'), findsNothing);

    await open(tester, 'Sui');
    expect(find.text('授权给 DSH Go'), findsOneWidget);
    await tester.tap(find.text('授权给 DSH Go'));
    await tester.pumpAndSettle();
    expect(h.native!.callsOf('requestShizukuPermission').single.arguments, {'provider': 'sui'});
    expect(h.native!.callsOf('setBackgroundMode'), isEmpty);
  });

  testWidgets('neither installed and Sui missing read differently', (tester) async {
    await pumpPhone(tester, const PhoneDndPage(), native: FakePhoneNative(status: privilegedStatus()));
    expect(find.text('Root'), findsNothing);
    expect(find.text('Sui'), findsNothing);
    await open(tester, 'Sui');
    expect(find.textContaining('没找到 Sui'), findsOneWidget);
    expect(find.text('授权给 DSH Go'), findsNothing);
    await open(tester, 'Shizuku');
    expect(find.text('打开 Shizuku 官网'), findsOneWidget);
  });

  testWidgets('an old native module keeps the three-way page, with nothing for Sui or root', (tester) async {
    final h = await pumpPhone(
      tester,
      const PhoneDndPage(),
      native: FakePhoneNative(
        status: phoneStatus(shizukuInstalled: true, shizukuRunning: true, shizukuGranted: true, paired: true),
      ),
    );
    expect(channel('Shizuku'), findsOneWidget);
    expect(channel('自连 ADB'), findsOneWidget);
    expect(find.text('Sui'), findsNothing);
    expect(find.text('Root'), findsNothing);
    await open(tester, 'Shizuku');
    await tester.tap(find.text('用 Shizuku 开启'));
    await tester.pumpAndSettle();
    // The same wire as before: the old method with an old mode.
    expect(h.native!.callsOf('setBackgroundMode').single.arguments, {'mode': 'shizuku'});
    expect(h.native!.methods, isNot(contains('prepareRoot')));
  });

  testWidgets('switching from a working channel names the switch', (tester) async {
    await pumpPhone(
      tester,
      const PhoneDndPage(),
      native: FakePhoneNative(
        status: privilegedStatus(
          mode: 'adb',
          ready: true,
          provider: 'sui',
          running: true,
          granted: true,
          wirelessDebugging: true,
          paired: true,
          adbConnected: true,
        ),
      ),
    );
    await open(tester, 'Sui');
    expect(find.text('改用 Sui'), findsOneWidget);
    expect(button(tester, '改用 Sui').onPressed, isNotNull);
  });

  testWidgets('保持 is off by default and only its switch writes it, for the channel in use', (tester) async {
    final native = FakePhoneNative(
      status: privilegedStatus(mode: 'root', ready: true, root: {'checked': true, 'connected': true}),
    );
    await pumpPhone(tester, const PhoneDndPage(), native: native);
    expect(find.text('保持 root 通道'), findsNothing);
    await openPhoneFold(tester, 'phone-dnd-options');
    final keep = find.widgetWithText(ListPageRow, '保持 root 通道');
    expect(find.descendant(of: keep, matching: find.textContaining('自动向 root 管理器重新申请')), findsOneWidget);
    expect(tester.widget<Switch>(find.descendant(of: keep, matching: find.byType(Switch))).value, isFalse);
    expect(native.callsOf('setBackgroundKeep'), isEmpty);

    await tester.tap(find.descendant(of: keep, matching: find.byType(Switch)));
    await tester.pumpAndSettle();
    expect(native.callsOf('setBackgroundKeep').map((c) => c.arguments), [
      {'mode': 'root', 'enabled': true},
    ]);
    expect(acting(native), isEmpty);
  });

  testWidgets('with 保持 on, the line under it says how reconnecting goes', (tester) async {
    await pumpPhone(
      tester,
      const PhoneDndPage(),
      native: FakePhoneNative(
        status: privilegedStatus(
          mode: 'adb',
          paired: true,
          keep: {'enabled': true, 'mode': 'adb', 'phase': 'waiting', 'reasonCode': 'networkUnavailable'},
        ),
      ),
    );
    expect(find.widgetWithText(PhoneNote, '等连上 Wi‑Fi 后再连'), findsOneWidget);
    await openPhoneFold(tester, 'phone-dnd-options');
    final keep = find.widgetWithText(ListPageRow, '保持自连 ADB 通道');
    expect(tester.widget<Switch>(find.descendant(of: keep, matching: find.byType(Switch))).value, isTrue);
  });

  test('the main page line follows the channel actually in use', () {
    PhoneBackgroundStatus bg(Map<String, Object?> status) => PhoneStatus.fromMap(status).background;
    expect(dndSummary(bg(privilegedStatus(mode: 'sui', ready: true, provider: 'sui'))), 'Sui · 后台通道已连接');
    expect(
      dndSummary(bg(privilegedStatus(mode: 'root', reason: 'root 未能启动，请检查 root 管理器与授权'))),
      'Root · root 未能启动，请检查 root 管理器与授权',
    );
    expect(dndSummary(bg(privilegedStatus())), '在看不见的屏幕上操作');
  });
}

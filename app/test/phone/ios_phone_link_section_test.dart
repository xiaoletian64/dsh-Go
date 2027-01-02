// 手机操控 → 本机连接 (iOS): what each state offers, what each tap asks the native side for, and
// that a failure is said as it came back while saying no stays quiet.

import 'dart:async';

import 'package:dsh_app/phone/ios_phone_link.dart';
import 'package:dsh_app/state/ios_phone_link_state.dart';
import 'package:dsh_app/ui/phone/ios_phone_link_section.dart';
import 'package:dsh_app/ui/phone/phone_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart';

class _Link implements PhoneLinkApi {
  _Link(this.current);

  PhoneLinkStatus current;
  final calls = <String>[];
  final _events = StreamController<PhoneLinkStatus>.broadcast();

  /// What the next step comes back with; OK with [current] by default.
  String nextCode = 'OK';
  PhoneLinkStatus? next;
  Completer<PhoneLinkStatus>? pendingRead;
  Completer<PhoneLinkResult>? pendingImport;

  void emit(PhoneLinkStatus status) => _events.add(current = status);

  Future<PhoneLinkResult> _step(String name) async {
    calls.add(name);
    if (name == 'importPairing' && pendingImport != null) return pendingImport!.future;
    final code = nextCode;
    nextCode = 'OK';
    if (next case final status?) current = status;
    next = null;
    return PhoneLinkResult(code == 'OK', code, current);
  }

  @override
  Stream<PhoneLinkStatus> get events => _events.stream;
  @override
  Future<PhoneLinkStatus> status() => pendingRead?.future ?? Future.value(current);
  @override
  Future<PhoneLinkResult> importPairing() => _step('importPairing');
  @override
  Future<PhoneLinkResult> migrateLegacyPairing() => _step('migrateLegacyPairing');
  @override
  Future<PhoneLinkResult> clearPairing() => _step('clearPairing');
  @override
  Future<PhoneLinkResult> setEnabled(bool enabled) => _step('setEnabled:$enabled');
  @override
  Future<PhoneLinkResult> setXCTestEnabled(bool enabled) => _step('setXCTestEnabled:$enabled');
  @override
  Future<PhoneLinkResult> checkConnection() => _step('checkConnection');
  @override
  Future<PhoneLinkResult> downloadDDI() => _step('downloadDDI');
  @override
  Future<PhoneLinkResult> mountDDI() => _step('mountDDI');
  @override
  Future<PhoneLinkResult> cancelPreparation() => _step('cancelPreparation');
  @override
  Future<PhoneLinkResult> restoreClipboard({bool overwriteChanged = false}) =>
      _step('restoreClipboard:$overwriteChanged');
  @override
  Future<PhoneLinkResult> discardSavedClipboard() => _step('discardSavedClipboard');
}

PhoneLinkStatus _status({
  bool available = true,
  bool paired = false,
  PhoneLinkStorage storage = PhoneLinkStorage.none,
  bool enabled = false,
  bool legacy = false,
  bool pending = false,
  int downloaded = 0,
  int total = 0,
  bool clipboard = false,
  String? lastCheckCode,
  Map<String, bool> lastCheckChecks = const {},
  Map<String, bool> capabilities = const {},
  bool ddiCached = false,
  PhoneLinkPhase phase = PhoneLinkPhase.idle,
}) => PhoneLinkStatus(
  buildAvailable: available,
  pairingPresent: paired,
  storage: storage,
  enabled: enabled,
  legacyPairing: legacy,
  operationPending: pending,
  downloaded: downloaded,
  downloadTotal: total,
  clipboardPending: clipboard,
  lastCheck: lastCheckCode == null ? null : DateTime(2026, 11, 8),
  lastCheckCode: lastCheckCode,
  lastCheckChecks: lastCheckChecks,
  lastCheckCapabilities: capabilities,
  ddiCached: ddiCached,
  phase: phase,
);

void main() {
  late _Link link;
  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);

  Future<void> show(WidgetTester tester) async {
    usePhoneSurface(tester);
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        home: const Scaffold(
          body: SingleChildScrollView(
            child: Column(children: [PhoneLinkClipboardCard(), PhoneLinkSection(), PhoneLinkExtrasSection()]),
          ),
        ),
        overrides: [phoneLinkApiProvider.overrideWithValue(link)],
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  Future<void> tapAndSettle(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pump();
    await tester.pump();
  }

  testWidgets('a delayed initial status cannot restore a retired pairing or its green check', (tester) async {
    final read = Completer<PhoneLinkStatus>();
    link = _Link(_status())..pendingRead = read;
    await show(tester);
    link.emit(_status());
    await tester.pump();
    await tester.pump();
    expect(find.text('导入'), findsOneWidget);

    read.complete(_status(paired: true, enabled: true, lastCheckCode: 'OK'));
    await tester.pump();
    await tester.pump();
    expect(find.text('导入'), findsOneWidget);
    expect(find.text('更换'), findsNothing);
    expect(link.calls, isEmpty);
  }, variant: ios);

  testWidgets('a slow import takes one tap and remains cancellable before the first operation event', (tester) async {
    final result = Completer<PhoneLinkResult>();
    link = _Link(_status())..pendingImport = result;
    await show(tester);
    await tester.tap(find.text('导入'));
    await tester.tap(find.text('导入'));
    await tester.pump();
    expect(link.calls, ['importPairing']);

    link.emit(_status());
    await tester.pump();
    await tester.pump();
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '导入')).onPressed, isNull);
    await tapAndSettle(tester, find.text('取消'));
    expect(link.calls, ['importPairing', 'cancelPreparation']);
    result.complete(PhoneLinkResult(false, 'ERR_PHONE_CANCELLED', _status()));
    await tester.pump();
    await tester.pump();
    expect(find.text('取消'), findsNothing);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '导入')).onPressed, isNotNull);
  }, variant: ios);

  testWidgets('the native check never survives replacement, disable, or a newer failure', (tester) async {
    final unchecked = _status(paired: true, enabled: true);
    final checked = _status(paired: true, enabled: true, lastCheckCode: 'OK');
    link = _Link(unchecked);
    await show(tester);
    bool done() => tester.widgetList<PhoneStepRow>(find.byType(PhoneStepRow)).singleWhere((s) => s.step == 3).done;

    link.next = checked;
    await tapAndSettle(tester, find.text('检查'));
    expect(done(), isTrue);
    link.next = unchecked;
    await tapAndSettle(tester, find.text('更换'));
    expect(done(), isFalse, reason: 'a new pairing has no checked connection');

    link.next = checked;
    await tapAndSettle(tester, find.text('检查'));
    link.next = _status(paired: true);
    await tapAndSettle(tester, find.byType(Switch).first);
    expect(done(), isFalse, reason: 'the developer connection was disabled');

    link.emit(checked);
    await tester.pumpAndSettle();
    expect(done(), isTrue);
    link.emit(_status(paired: true, enabled: true, lastCheckCode: 'OK', phase: PhoneLinkPhase.failed));
    await tester.pumpAndSettle();
    expect(done(), isFalse, reason: 'a task connection failed after the settings check');
    link.emit(checked);
    await tester.pumpAndSettle();
    link.nextCode = 'ERR_PHONE_TUNNEL';
    await tapAndSettle(tester, find.text('检查'));
    expect(done(), isFalse, reason: 'the latest check failed before a new snapshot');
    expect(link.calls, ['checkConnection', 'importPairing', 'checkConnection', 'setEnabled:false', 'checkConnection']);
  }, variant: ios);

  testWidgets('a limited connection does not promise tapping or typing', (tester) async {
    link = _Link(
      _status(paired: true, enabled: true, lastCheckCode: 'OK', capabilities: {'screenshot': true, 'touch': false}),
    );
    await show(tester);
    expect(find.text('上次检查正常。点按、滚动和输入需要 XCTest 增强'), findsOneWidget);
  }, variant: ios);

  testWidgets('an older iOS says what it needs and offers nothing else', (tester) async {
    link = _Link(_status(available: false));
    await show(tester);
    expect(find.text('需要 iOS 17 或更高版本。'), findsOneWidget);
    expect(find.text('导入配对凭据'), findsNothing);
    expect(find.text('XCTest 增强'), findsNothing);
  }, variant: ios);

  testWidgets('nothing set up: import is the one step to take, the switch waits for a record', (tester) async {
    link = _Link(_status());
    await show(tester);
    expect(find.text('导入配对凭据'), findsOneWidget);
    expect(find.text('用 Mac 或 Windows 电脑生成的远程配对文件（.plist）'), findsOneWidget);
    expect(find.text('先导入配对凭据。'), findsOneWidget);
    expect(tester.widget<Switch>(find.byType(Switch).first).onChanged, isNull);
    expect(find.text('开发者镜像'), findsNothing);
    expect(find.text('清除配对凭据'), findsNothing);

    link.next = _status(paired: true, storage: PhoneLinkStorage.session);
    await tapAndSettle(tester, find.text('导入'));
    expect(link.calls, ['importPairing']);
    expect(find.text('只用这一次，退出 App 后清除'), findsOneWidget);
    expect(find.text('更换'), findsOneWidget);
  }, variant: ios);

  testWidgets('saying no to a native question shows nothing; a real failure says why', (tester) async {
    link = _Link(_status());
    await show(tester);
    link.nextCode = 'ERR_PHONE_CANCELLED';
    await tapAndSettle(tester, find.text('导入'));
    expect(find.text('用 Mac 或 Windows 电脑生成的远程配对文件（.plist）'), findsOneWidget);

    link.nextCode = 'ERR_PHONE_PROMPT_UNAVAILABLE';
    await tapAndSettle(tester, find.text('导入'));
    expect(find.textContaining('系统窗口没能打开'), findsOneWidget);

    link.nextCode = 'ERR_PHONE_PAIRING_INVALID';
    await tapAndSettle(tester, find.text('导入'));
    expect(find.text('这个文件不是可用的远程配对凭据。'), findsOneWidget);
  }, variant: ios);

  testWidgets('paired: the switch asks the native side, then check and the disk image open up', (tester) async {
    link = _Link(_status(paired: true, storage: PhoneLinkStorage.device));
    await show(tester);
    expect(find.text('已记住在这台手机上'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '检查')).onPressed, isNull);

    link.next = _status(paired: true, storage: PhoneLinkStorage.device, enabled: true);
    await tapAndSettle(tester, find.byType(Switch).first);
    expect(link.calls, ['setEnabled:true']);
    expect(find.text('开发者镜像'), findsOneWidget);

    link.nextCode = 'ERR_PHONE_TUNNEL';
    await tapAndSettle(tester, find.text('检查'));
    expect(link.calls.last, 'checkConnection');
    expect(find.textContaining('换过网络就重连 VPN'), findsOneWidget);

    await tapAndSettle(tester, find.text('检查'));
    expect(find.text('上次检查正常'), findsOneWidget);

    await tapAndSettle(tester, find.text('准备'));
    expect(link.calls.last, 'mountDDI');
  }, variant: ios);

  testWidgets('reused device DDI shows mounted right after check and hides cache download', (tester) async {
    link = _Link(_status(paired: true, enabled: true));
    await show(tester);
    expect(find.text('先下载镜像缓存'), findsOneWidget);
    link.nextCode = 'ERR_PHONE_DDI_REQUIRED';
    await tapAndSettle(tester, find.text('检查'));
    expect(link.calls, ['checkConnection']);
    expect(find.text('先挂载开发者镜像，再重新检查。'), findsOneWidget);

    link.next = _status(
      paired: true,
      enabled: true,
      lastCheckCode: 'OK',
      lastCheckChecks: const {'vpnReachable': true, 'pairingVerified': true, 'lockdownReady': true, 'ddiMounted': true},
    );
    await tapAndSettle(tester, find.text('检查'));
    expect(link.calls.last, 'checkConnection');
    expect(find.text('上次检查正常'), findsOneWidget);
    expect(find.text('已挂载'), findsOneWidget);
    expect(find.text('已检测到本机开发者镜像，无需重复下载。'), findsOneWidget);
    expect(find.text('准备'), findsNothing);
    expect(find.text('先下载镜像缓存'), findsNothing);
  }, variant: ios);

  for (final paired in [false, true]) {
    testWidgets('tunnel failures explain only confirmed checks (pairing verified: $paired)', (tester) async {
      link = _Link(_status(paired: true, enabled: true));
      await show(tester);
      expect(find.textContaining('把 10.7.0.1 回送到本机的 VPN'), findsOneWidget);

      link.nextCode = 'ERR_PHONE_TUNNEL';
      link.next = _status(
        paired: true,
        enabled: true,
        lastCheckCode: 'ERR_PHONE_TUNNEL',
        lastCheckChecks: {'vpnReachable': true, 'pairingVerified': paired},
      );
      await tapAndSettle(tester, find.text('检查'));
      final message = paired ? '配对正常' : '连上了本机服务';
      expect(find.textContaining(message), findsOneWidget);
      expect(find.textContaining('换过网络就重连 VPN'), findsNothing);

      // A failure before a new native snapshot cannot inherit the old progress.
      link.nextCode = 'ERR_PHONE_TUNNEL';
      await tapAndSettle(tester, find.text('检查'));
      expect(find.textContaining(message), findsNothing);
      expect(find.textContaining('换过网络就重连 VPN'), findsOneWidget);
    }, variant: ios);
  }

  testWidgets('#1609 copy only the fixed DDI error and respect an outstanding clipboard restore', (tester) async {
    final copied = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add(call.arguments['text'] as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    link = _Link(_status(paired: true, enabled: true));
    await show(tester);
    expect(find.text('复制'), findsNothing);
    link.nextCode = 'ERR_PHONE_DDI_DOWNLOAD';
    await tapAndSettle(tester, find.text('下载'));
    expect(find.text('ERR_PHONE_DDI_DOWNLOAD'), findsOneWidget);
    await tester.ensureVisible(find.text('复制'));
    await tapAndSettle(tester, find.text('复制'));
    expect(copied, ['ERR_PHONE_DDI_DOWNLOAD']);
    expect(link.calls, ['downloadDDI']);
    link.nextCode = 'ERR_PHONE_DDI_INTEGRITY';
    link.next = _status(paired: true, enabled: true, clipboard: true);
    await tester.ensureVisible(find.text('下载'));
    await tapAndSettle(tester, find.text('下载'));
    expect(find.text('ERR_PHONE_DDI_INTEGRITY'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '复制')).onPressed, isNull);
    expect(copied, ['ERR_PHONE_DDI_DOWNLOAD']);
    link.nextCode = 'ERR_PHONE_CANCELLED';
    link.next = _status(paired: true, enabled: true);
    await tester.ensureVisible(find.text('下载'));
    await tapAndSettle(tester, find.text('下载'));
    expect(find.text('复制'), findsNothing);
    expect(find.text('ERR_PHONE_DDI_INTEGRITY'), findsNothing);
  }, variant: ios);

  testWidgets('split download caches first without VPN, then offers mount and shows row-local errors', (tester) async {
    link = _Link(_status(paired: true, enabled: true));
    await show(tester);
    expect(find.text('先下载镜像缓存'), findsOneWidget);
    expect(find.text('准备'), findsOneWidget);

    link.nextCode = 'ERR_PHONE_DDI_DOWNLOAD';
    link.next = _status(paired: true, enabled: true, ddiCached: true);
    await tapAndSettle(tester, find.text('下载'));
    expect(link.calls.last, 'downloadDDI');
    expect(find.text('先下载镜像缓存'), findsOneWidget);
    expect(find.text('镜像下载没成功。检查网络后再试。'), findsOneWidget);

    link.next = _status(paired: true, enabled: true, ddiCached: true);
    await tapAndSettle(tester, find.text('下载'));
    expect(link.calls.last, 'downloadDDI');
    expect(find.text('先下载镜像缓存'), findsNothing);
    expect(find.text('挂载'), findsOneWidget);
    expect(find.textContaining('已下载。接通本机回环 VPN'), findsOneWidget);

    for (final (code, message) in [
      ('ERR_PHONE_DDI_MOUNT', '开发者镜像挂载失败。'),
      ('ERR_PHONE_DDI_PERSONALIZATION', '镜像个性化失败，请检查网络后重试。'),
      ('ERR_PHONE_DDI_ALREADY_PRESENT', '设备上已有其他镜像，不会自动替换。'),
      ('ERR_PHONE_FOREIGN_MEDIA_SESSION', '另一条媒体连接正在占用设备，结束后再试。'),
    ]) {
      link.nextCode = code;
      await tapAndSettle(tester, find.text('挂载'));
      expect(link.calls.last, 'mountDDI');
      expect(find.text(message), findsOneWidget);
      expect(find.text(code), findsOneWidget);
    }

    link.next = _status(
      paired: true,
      enabled: true,
      ddiCached: true,
      lastCheckCode: 'OK',
      lastCheckChecks: const {'ddiMounted': true},
    );
    await tapAndSettle(tester, find.text('挂载'));
    expect(find.text('已挂载'), findsOneWidget);
    expect(find.text('挂载'), findsNothing);
  }, variant: ios);

  testWidgets('a connection that never confirmed it closed: check waits, and restarting is the way back', (
    tester,
  ) async {
    link = _Link(_status(paired: true, enabled: true, lastCheckCode: 'OK', phase: PhoneLinkPhase.faulted));
    await show(tester);
    expect(find.text('上一次连接没能确认已经关掉'), findsOneWidget);
    expect(find.textContaining('从后台划掉 App'), findsOneWidget);
    expect(find.text('上次检查正常'), findsNothing);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '检查')).onPressed, isNull);
    expect(tester.widget<Switch>(find.byType(Switch).first).onChanged, isNotNull, reason: 'turning it off still works');
  }, variant: ios);

  testWidgets('a step under way: buttons wait, the download shows, and it can be cancelled', (tester) async {
    link = _Link(_status(paired: true, enabled: true));
    await show(tester);
    link.emit(
      _status(paired: true, enabled: true, pending: true, downloaded: 4 * 1024 * 1024, total: 16 * 1024 * 1024),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('正在下载 4.0 MB / 16.0 MB'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '更换')).onPressed, isNull);
    await tapAndSettle(tester, find.text('取消'));
    expect(link.calls, ['cancelPreparation']);
  }, variant: ios);

  testWidgets('a stopped setup is distinct from declining the mount prompt', (tester) async {
    link = _Link(_status(paired: true, enabled: true, ddiCached: true));
    await show(tester);
    link.nextCode = 'ERR_PHONE_PREPARATION_INTERRUPTED';
    await tapAndSettle(tester, find.text('挂载'));
    expect(find.textContaining('本机连接准备中断了'), findsOneWidget);
    link.nextCode = 'ERR_PHONE_CANCELLED';
    await tapAndSettle(tester, find.text('挂载'));
    expect(find.textContaining('本机连接准备中断了'), findsNothing);
    expect(find.textContaining('CANCELLED'), findsNothing);
  }, variant: ios);

  testWidgets('rechecking a split-view copy offers migration without opening Files or replacing credentials', (
    tester,
  ) async {
    link = _Link(_status(paired: true));
    await show(tester);
    await tester.tap(find.text('无法选择配对文件？'));
    await tester.pumpAndSettle();
    await tapAndSettle(tester, find.text('检查文稿中的副本'));
    expect(find.textContaining('没找到 pairingFile.plist'), findsOneWidget);
    link.current = _status(paired: true, legacy: true);
    await tapAndSettle(tester, find.text('检查文稿中的副本'));
    expect(find.text('迁移'), findsOneWidget);
    expect(link.calls, isEmpty);
  }, variant: ios);

  testWidgets('manual picker help gives way to migration without importing on its own', (tester) async {
    link = _Link(_status());
    await show(tester);
    await tester.tap(find.text('无法选择配对文件？'));
    await tester.pumpAndSettle();
    expect(find.textContaining('pairingFile.plist'), findsOneWidget);
    link.emit(_status(legacy: true));
    await tester.pumpAndSettle();
    expect(find.text('无法选择配对文件？'), findsNothing);
    expect(find.text('迁移'), findsOneWidget);
    expect(link.calls, isEmpty);
  }, variant: ios);

  testWidgets('an old plain-text record is offered for moving, never used silently', (tester) async {
    link = _Link(_status(legacy: true));
    await show(tester);
    expect(find.text('发现旧版本留下的配对文件'), findsOneWidget);
    await tapAndSettle(tester, find.text('迁移'));
    expect(link.calls, ['migrateLegacyPairing']);
  }, variant: ios);

  testWidgets('clearing the record asks first', (tester) async {
    link = _Link(_status(paired: true, enabled: true, storage: PhoneLinkStorage.device));
    await show(tester);
    await tester.ensureVisible(find.text('清除配对凭据'));
    await tester.tap(find.text('清除配对凭据'));
    await tester.pumpAndSettle();
    expect(find.text('清除配对凭据？'), findsOneWidget);
    expect(link.calls, isEmpty);
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();
    expect(link.calls, isEmpty);

    await tester.tap(find.text('清除配对凭据'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();
    expect(link.calls, ['clearPairing']);
  }, variant: ios);

  testWidgets('a borrowed clipboard waits on top; restoring over a later copy is a separate choice', (tester) async {
    link = _Link(_status(paired: true, enabled: true, clipboard: true));
    await show(tester);
    expect(find.text('回到 App 恢复原剪贴板'), findsOneWidget);
    expect(find.text('仍要恢复，覆盖现在的剪贴板'), findsNothing);

    link.nextCode = 'ERR_PHONE_CLIPBOARD_CHANGED';
    await tapAndSettle(tester, find.text('恢复'));
    expect(link.calls, ['restoreClipboard:false']);
    expect(find.text('之后又复制过别的内容，所以没有恢复。'), findsOneWidget);

    await tapAndSettle(tester, find.text('仍要恢复，覆盖现在的剪贴板'));
    expect(link.calls.last, 'restoreClipboard:true');

    await tapAndSettle(tester, find.text('丢弃保存的旧剪贴板'));
    expect(link.calls.last, 'discardSavedClipboard');
  }, variant: ios);

  testWidgets('XCTest is its own switch, off unless chosen', (tester) async {
    link = _Link(_status(paired: true, enabled: true));
    await show(tester);
    expect(find.text('XCTest 增强'), findsOneWidget);
    expect(find.text('iOS 自动化服务'), findsNothing);
    link.next = const PhoneLinkStatus(buildAvailable: true, pairingPresent: true, enabled: true, xctestEnabled: true);
    await tester.ensureVisible(find.text('XCTest 增强'));
    await tapAndSettle(tester, find.byType(Switch).last);
    expect(link.calls, ['setXCTestEnabled:true']);
    expect(find.text('iOS 自动化服务'), findsOneWidget);
  }, variant: ios);

  test('a clean stop or startup status alone never counts as a completed service check', () {
    for (final phase in ['starting', 'idle', 'ready']) {
      final status = PhoneLinkStatus.fromMap({
        'lastCheck': {
          'time': 1794000000,
          'connection': {'phase': phase, 'code': 'OK'},
        },
      });
      expect(status.lastCheckPassed, phase == 'ready', reason: phase);
    }
  });

  test('the status map reads what the native side sends', () {
    final status = PhoneLinkStatus.fromMap({
      'schema': 1,
      'enabled': true,
      'buildAvailable': true,
      'xctestEnabled': false,
      'pairing': {'present': true, 'storage': 'session', 'code': 'OK'},
      'legacyPairingNeedsMigration': false,
      'connection': {
        'phase': 'ready',
        'stage': 'services',
        'code': 'OK',
        'checks': {'vpnReachable': true, 'pairingVerified': true, 'junk': 'x'},
      },
      'lastCheck': {
        'time': 1794000000,
        'connection': {
          'phase': 'failed',
          'code': 'ERR_PHONE_TUNNEL',
          'checks': {'vpnReachable': false},
          'capabilities': {'screenshot': true, 'touch': false, 'junk': 'x'},
        },
      },
      'ddiCache': {
        'catalogId': 'x',
        'downloading': false,
        'verifiedThisProcess': ['cryptex'],
        'cachedVariants': ['cryptex'],
        'readyToMount': true,
      },
      'operationPending': false,
      'progress': {'stage': 'downloading', 'completedBytes': 10, 'totalBytes': 20},
      'clipboard': {'pendingRestore': true, 'pasteMayHaveBeenDispatched': true},
    });
    expect(status.storage, PhoneLinkStorage.session);
    expect(status.phase, PhoneLinkPhase.ready);
    expect(status.checks, {'vpnReachable': true, 'pairingVerified': true});
    expect(status.lastCheckPhase, PhoneLinkPhase.failed);
    expect(status.lastCheckCode, 'ERR_PHONE_TUNNEL');
    expect(status.lastCheckChecks, {'vpnReachable': false});
    expect(status.lastCheckCapabilities, {'screenshot': true, 'touch': false});
    expect(status.lastCheck, DateTime.fromMillisecondsSinceEpoch(1794000000 * 1000));
    expect(status.ddiVerified, isTrue);
    expect(status.ddiCached, isTrue);
    expect(status.downloading, isTrue);
    expect(status.clipboardPending, isTrue);
    expect(status.pasteMayHaveHappened, isTrue);
    expect(PhoneLinkStatus.fromMap(const {}).storage, PhoneLinkStorage.unknown);
  });
}

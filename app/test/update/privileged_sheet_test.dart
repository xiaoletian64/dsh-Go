import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/plugins_state.dart' show localSafeModeProvider;
import 'package:dsh_app/state/root_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/update_state.dart';
import 'package:dsh_app/ui/update/update_sheet.dart';
import 'package:dsh_app/update/privileged_installer.dart';
import 'package:dsh_app/update/release.dart';
import 'package:dsh_app/update/version.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart';
import '../support/english_preview.dart';

class _Update extends AppUpdateController {
  _Update(this.initial);
  final AppUpdateState initial;
  final calls = <String>[];

  @override
  AppUpdateState build() => initial;

  @override
  Future<void> get ready async {}

  @override
  Future<void> refreshInstallStatus() async => calls.add('status');

  @override
  Future<void> requestUpdateShizukuPermission() async => calls.add('permission');

  @override
  Future<void> install({UpdateInstallRoute route = UpdateInstallRoute.system, int? port}) async =>
      calls.add('install:${route.name}:$port');

  @override
  Future<void> retry({int? port}) async => calls.add('retry:$port');

  @override
  Future<void> reconcileSelfUpdate() async => calls.add('reconcile');

  @override
  Future<void> acknowledgeUnknownSelfUpdate() async => calls.add('acknowledge');
}

AppUpdateState _ready({
  SelfUpdatePending pending = const SelfUpdatePending(),
  bool offer = true,
  UpdateInstallRoute route = UpdateInstallRoute.system,
}) => AppUpdateState(
  loaded: true,
  current: const AppVersion(1, 0, 0, build: 1),
  flavor: ApkFlavor.arm64,
  check: UpdateCheckPhase.available,
  latest: offer ? parseUpdateManifest({
    'schema': 1, 'version': '1.2.0+2', 'tag': 'v1.2.0', 'notes': '',
    'assets': {'arm64': {'name': 'dsh-go-1.2.0-arm64.apk', 'size': 1}},
  }) : null,
  task: pending.unresolved ? UpdateTaskPhase.installing : UpdateTaskPhase.ready,
  selfUpdate: pending,
  installRoute: route,
);

class _Gate extends LocalRootController {
  _Gate(this.unlocked);
  final bool unlocked;

  @override
  RootGateStatus? build() => RootGateStatus(unlocked: unlocked, revision: 1);
}

void main() {
  tearDown(() => AppLocale.use(AppLocale.zhCN));

  List<Override> rooted({required bool unlocked}) => [
    operatingSystemProvider.overrideWithValue('android'),
    localSafeModeProvider.overrideWithValue(false),
    localRootStateProvider.overrideWith(() => _Gate(unlocked)),
  ];

  Future<_Update> pump(
    WidgetTester tester,
    AppUpdateState state, {
    bool english = false,
    List<Override> overrides = const [],
  }) async {
    if (english) useEnglish();
    usePhoneSurface(tester);
    final update = _Update(state);
    const sheet = Scaffold(body: SingleChildScrollView(child: UpdateSheet()));
    await tester.pumpWidget(goldenApp(
      home: english ? inEnglish(sheet) : sheet,
      brightness: Brightness.light,
      overrides: [
        localRuntimeProvider.overrideWith(() => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus))),
        settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
        appUpdateProvider.overrideWith(() => update),
        ...overrides,
      ],
    ));
    await tester.pump();
    return update;
  }

  testWidgets('the complete APK defaults to normal install and selecting Shizuku does not authorize or install', (tester) async {
    final update = await pump(tester, _ready());
    expect(find.text('默认'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('update-route-system')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Shizuku').last);
    await tester.pumpAndSettle();
    expect(update.calls, ['status']);
    expect(find.byKey(const ValueKey('update-authorize-shizuku')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('update-authorize-shizuku')));
    await tester.tap(find.byKey(const ValueKey('update-authorize-shizuku')));
    await tester.pump();
    expect(update.calls, ['status', 'permission']);
    expect(find.textContaining('再弹窗确认'), findsOneWidget);
  });

  testWidgets('#1106 an explicit system block points to the release, not permission settings', (tester) async {
    final update = await pump(tester, _ready().copyWith(
      task: UpdateTaskPhase.failed,
      problem: () => UpdateProblem.blocked,
    ));
    expect(find.textContaining('提示有风险'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '打开发布页'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '重试'), findsOneWidget);
    expect(find.byKey(const ValueKey('update-system-installer')), findsNothing);
    expect(find.text('去开启'), findsNothing);
    expect(update.calls, isEmpty);
  });

  testWidgets('#1106 missing install permission still opens the normal settings flow', (tester) async {
    await pump(tester, _ready().copyWith(task: UpdateTaskPhase.needsPermission));
    expect(find.widgetWithText(FilledButton, '去开启'), findsOneWidget);
    expect(find.textContaining('提示有风险'), findsNothing);
  });

  const file = 'dsh-go-1.2.0-arm64.apk';
  const official = 'https://github.com/ccch1mneyyy/dsh-go/releases/download/v1.2.0/$file';
  AppUpdateState blockedOffer({String? url, String? digest, String name = file}) => _ready().copyWith(
    task: UpdateTaskPhase.failed,
    problem: () => UpdateProblem.blocked,
    installedSha256: '0' * 64,
    latest: () => parseUpdateManifest({
      'version': '1.2.0+2',
      'assets': {
        'arm64': {'name': name, 'sha256': ?digest, 'url': ?url},
        'x64': {'name': 'dsh-go-1.2.0-x64.apk', 'sha256': '1' * 64},
      },
    }),
  );

  testWidgets('an unreadable signer never prompts removal of the installed app', (tester) async {
    await pump(tester, blockedOffer().copyWith(problem: () => UpdateProblem.signatureUnavailable));
    expect(find.text(appL10n.updateSignatureUnavailable), findsOneWidget);
    expect(find.text(appL10n.updateSignatureMismatch), findsNothing);
    expect(find.textContaining('卸载'), findsNothing);
    expect(find.widgetWithText(FilledButton, appL10n.updateOpenReleasePage), findsOneWidget);
  });

  testWidgets('a verified download that Android cannot parse keeps the inspection code', (tester) async {
    final offer = blockedOffer(digest: 'a' * 64).copyWith(
      problem: () => UpdateProblem.invalid,
      installErrorCode: AppUpdateState.apkInspectionFailedCode,
    );
    await pump(tester, offer);
    expect(find.textContaining(appL10n.updatePackageUnreadableMessage), findsOneWidget);
    expect(find.textContaining('APK_INSPECTION_FAILED'), findsOneWidget);
  });

  testWidgets('an installer code supplements the localized package error', (tester) async {
    const code = 'INSTALL_FAILED_INVALID_APK';
    final offer = blockedOffer(digest: 'a' * 64).copyWith(problem: () => UpdateProblem.invalid, installErrorCode: code);
    await pump(tester, offer);
    expect(find.text('安装包打不开'), findsOneWidget);
    expect(find.textContaining(code), findsOneWidget);
  });

  for (final phase in [UpdateTaskPhase.ready, UpdateTaskPhase.needsPermission]) {
    testWidgets('#812 before installation $phase offers the full APK size, never the patch size', (tester) async {
      final state = _ready().copyWith(
        task: phase,
        installedSha256: '0' * 64,
        latest: () => parseUpdateManifest({
          'version': '1.2.0+2',
          'assets': {
            'arm64': {'name': file, 'sha256': 'a' * 64, 'size': 12345678},
          },
          'patches': {
            'arm64': [
              {'name': 'patch.bin', 'from': '0' * 64, 'sha256': 'b' * 64, 'size': 125},
            ],
          },
        }),
      );
      final update = await pump(tester, state);
      expect(state.downloadSize, 125);
      expect(find.text('复制核对信息'), findsOneWidget);
      expect(state.apkReference, 'DSH Go 1.2.0+2\n$file\n12345678 B\nSHA-256 ${'a' * 64}\n$official');
      expect(update.calls, isEmpty);
    });
  }

  testWidgets('#812 the user can copy the offered APK details without retrying or reporting', (tester) async {
    final update = await pump(tester, blockedOffer(digest: 'A' * 64));
    final copied = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final button = find.text('复制核对信息');
    expect(button, findsOneWidget);
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pump();
    expect(copied, ['DSH Go 1.2.0+2\n$file\nSHA-256 ${'a' * 64}\n$official']);
    expect(update.calls, isEmpty);
  });

  for (final problem in [UpdateProblem.installCancelled, UpdateProblem.installUnconfirmed]) {
    testWidgets('#838 an unfinished install still offers APK details for $problem', (tester) async {
      final update = await pump(tester, blockedOffer(digest: 'a' * 64).copyWith(
        task: UpdateTaskPhase.ready,
        problem: () => problem,
      ));
      expect(find.text('复制核对信息'), findsOneWidget);
      expect(find.textContaining('提示有风险'), findsNothing);
      expect(update.calls, isEmpty);
    });
  }

  for (final offer in {
    'missing digest': blockedOffer(),
    'invalid digest': blockedOffer(digest: 'malformed'),
    'private channel': blockedOffer(url: 'https://example.invalid/beta/$file', digest: 'a' * 64),
    'temporary query': blockedOffer(url: '$official?temporary=1', digest: 'a' * 64),
    'other architecture': blockedOffer(name: 'dsh-go-1.2.0-x64.apk', digest: 'a' * 64),
  }.entries) {
    testWidgets('#812 no APK details for ${offer.key}', (tester) async {
      await pump(tester, offer.value);
      expect(find.text('复制核对信息'), findsNothing);
    });
  }

  for (final phase in [UpdateTaskPhase.ready, UpdateTaskPhase.needsPermission, UpdateTaskPhase.failed]) {
    testWidgets('queued $phase submit rejects the current invalid ADB port before dispatch', (tester) async {
      final update = await pump(tester, _ready().copyWith(
        task: phase,
        installRoute: UpdateInstallRoute.adb,
        problem: () => phase == UpdateTaskPhase.failed ? UpdateProblem.installFailed : null,
      ));
      final label = phase == UpdateTaskPhase.failed ? '重试' : '安装';
      final submit = tester.widget<FilledButton>(find.widgetWithText(FilledButton, label)).onPressed!;
      final field = find.byKey(const ValueKey('update-adb-port'));
      for (final invalid in ['0', '65536', '9' * 48]) {
        await tester.enterText(field, invalid);
        submit(); // Invoke the queued callback before a rebuilt button can disable it.
        await tester.pump();
        expect(update.calls, isEmpty, reason: 'nonempty invalid ports must not become mDNS discovery');
      }
      await tester.enterText(field, '37123');
      submit();
      await tester.pump();
      expect(update.calls, [phase == UpdateTaskPhase.failed ? 'retry:37123' : 'install:adb:37123']);
    });
  }

  testWidgets('unknown outcome offers only read and explicitly confirmed end-wait, never retry or fallback', (tester) async {
    final update = await pump(tester, _ready(pending: const SelfUpdatePending(
      state: SelfUpdatePendingState.unknown, backend: UpdateInstallRoute.adb, versionCode: 2, canAcknowledge: true,
    )));
    expect(find.text('还不知道装好没有'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    expect(find.byKey(const ValueKey('update-system-installer')), findsNothing);
    expect(find.byKey(const ValueKey('update-route-system')), findsNothing);
    await tester.ensureVisible(find.text('查看安装结果'));
    await tester.tap(find.text('查看安装结果'));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('update-end-waiting')));
    await tester.tap(find.byKey(const ValueKey('update-end-waiting')));
    await tester.pump();
    expect(update.calls, ['reconcile', 'acknowledge']);
  });

  testWidgets('active pending never offers ending the wait', (tester) async {
    await pump(tester, _ready(pending: const SelfUpdatePending(
      state: SelfUpdatePendingState.pending, backend: UpdateInstallRoute.adb, versionCode: 2, canAcknowledge: true,
    )));
    expect(find.byKey(const ValueKey('update-end-waiting')), findsNothing);
    expect(find.text('查看安装结果'), findsOneWidget);
  });

  testWidgets('startup recovery without a cached offer still shows actual current version and read controls in English', (tester) async {
    await pump(tester, _ready(offer: false, pending: const SelfUpdatePending(
      state: SelfUpdatePendingState.unknown, backend: UpdateInstallRoute.adb, versionCode: 2,
    )), english: true);
    expect(find.text('Install result unknown'), findsOneWidget);
    expect(find.text('Check result'), findsOneWidget);
    expect(find.textContaining('1.0.0'), findsOneWidget);
    expect(find.byKey(const ValueKey('update-end-waiting')), findsNothing);
  });

  group('root route', () {
    testWidgets('locked: no Root item', (tester) async {
      await pump(tester, _ready(), overrides: rooted(unlocked: false));
      await tester.tap(find.byKey(const ValueKey('update-route-system')));
      await tester.pumpAndSettle();
      expect(find.text(appL10n.selfUpdateRoot), findsNothing);
      expect(find.text(appL10n.selfUpdateAdb), findsWidgets);
    });

    testWidgets('a Root route left by a removed plugin reads as the normal installer', (tester) async {
      await pump(tester, _ready(route: UpdateInstallRoute.root), overrides: rooted(unlocked: false));
      expect(find.byKey(const ValueKey('update-route-system')), findsOneWidget);
      expect(find.textContaining(appL10n.selfUpdateRootHint), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('unlocked: Root is offered and installing with it is confirmed first', (tester) async {
      final update = await pump(tester, _ready(route: UpdateInstallRoute.root), overrides: rooted(unlocked: true));
      expect(find.byKey(const ValueKey('update-route-root')), findsOneWidget);
      expect(find.textContaining(appL10n.selfUpdateRootHint), findsOneWidget);
      expect(find.byKey(const ValueKey('update-authorize-shizuku')), findsNothing);
      expect(find.byKey(const ValueKey('update-adb-port')), findsNothing);
      await tester.ensureVisible(find.text(appL10n.commonInstall));
      await tester.tap(find.text(appL10n.commonInstall));
      await tester.pumpAndSettle();
      expect(find.text(appL10n.selfUpdateRootRiskTitle), findsOneWidget);
      expect(update.calls, isEmpty);
      await tester.tap(find.byKey(const ValueKey('risk-confirm')));
      await tester.pumpAndSettle();
      expect(update.calls, ['install:root:null']);
    });
  });
}

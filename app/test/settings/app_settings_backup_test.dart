import 'dart:convert';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/app_settings_backup.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/common/confirm_dialog.dart';
import 'package:dsh_app/ui/settings/app_settings_backup_dialog.dart';
import 'package:dsh_app/ui/share_code/share_out.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import '../chat/support/harness.dart' show FakePicker;

const _host = SshHostConfig(
  id: 'original-id',
  name: 'Desktop',
  host: 'laptop.test',
  port: 2222,
  user: 'me',
  auth: SshAuthMethod.privateKey,
  dshMode: SshDshMode.attachOnly,
  remotePort: 4111,
  compression: false,
  launchCommand: 'private-command',
  attachTokenFile: '/private-token',
  joinHive: true,
  workingDirectory: '/private-dir',
  hostKeyType: 'type',
  hostKeyFingerprint: 'private-trust',
);

const _settings = AppSettings(
  apiKey: 'private-api-key',
  autoApproveCommands: true,
  automaticDiagnostics: true,
  themeMode: ThemeMode.dark,
  hardwareEnterSends: true,
  hideReplyFork: true,
  hideReplyRegenerate: true,
  mobileWebEnterSends: true,
  chatTextScale: 1.125,
  assistantAvatarSize: 32,
  assistantStyle: ThemeAssistantStyle.card,
  chatSuggestions: false,
  showMessageTimes: true,
  holdEmptyFieldToTalk: false,
  sendVoiceOnRelease: true,
  queueDuringTurn: true,
  startNewChat: true,
  foldCompletedTurns: false,
  keepFoldedReplies: true,
  jumpToReplyStart: true,
  hideInlineThinking: true,
  foldAfterLines: 12,
  liveProcessCount: 9001,
  expandProcessDetails: true,
  translateOnExpand: true,
  chatFollowWindow: true,
  chooseShareChat: true,
  webPhoneLayout: false,
);

class _Out extends ShareOut {
  _Out() : super(files: const FilesChannel());

  String? content, savedName, fileMime;

  @override
  Future<String> save(String name, String data, {String? mime}) async {
    savedName = name;
    fileMime = mime;
    content = data;
    return 'Download/$name';
  }
}

class _Preferences extends InMemorySharedPreferencesStore {
  _Preferences() : super.empty();

  String? refused;

  @override
  Future<bool> setValue(String type, String key, Object value) =>
      key == refused ? Future.value(false) : super.setValue(type, key, value);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final l = lookupL10n(AppLocale.zhCN);
  final backup = AppSettingsBackup.encode(_settings, hosts: const [_host]);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('portable settings survive restart without changing device permissions', () async {
    final c = ProviderContainer.test();
    final data = jsonDecode(backup);
    data['options']['autoApproveCommands'] = true;
    data['options']['futureSetting'] = 'unrelated';
    final restored = AppSettingsBackup.parse(jsonEncode(data));
    await restored.apply(c.read(settingsProvider.notifier));
    final fresh = ProviderContainer.test();
    await fresh.read(settingsProvider.notifier).ready;
    final settings = fresh.read(settingsProvider);
    expect(AppSettingsBackup.encode(settings), AppSettingsBackup.encode(_settings));
    expect(settings.apiKey, isEmpty);
    expect(settings.chooseShareChat, isTrue);
    expect(settings.autoApproveCommands, isFalse);
    expect(settings.automaticDiagnostics, isFalse);
  });

  test('older backups leave the selected message fold threshold alone', () async {
    final c = ProviderContainer.test();
    final settings = c.read(settingsProvider.notifier);
    await settings.setFoldAfterLines(8);
    await settings.setAssistantStyle(ThemeAssistantStyle.leftRule);
    await settings.setLiveProcessCount(0);
    final data = jsonDecode(backup) as Map<String, dynamic>
      ..remove('assistantStyle')
      ..remove('foldAfterLines')
      ..remove('liveProcessCount');
    await AppSettingsBackup.parse(jsonEncode(data)).apply(settings);
    expect(c.read(settingsProvider).foldAfterLines, 8);
    expect(c.read(settingsProvider).assistantStyle, ThemeAssistantStyle.leftRule);
    expect(c.read(settingsProvider).liveProcessCount, 0);
  });

  test('SSH addresses get fresh ids and no trust, startup commands, credentials or paths', () {
    expect(backup, isNot(contains('private-')));
    expect(backup, isNot(contains(_host.id)));
    final data = jsonDecode(backup);
    data['ssh'][0].addAll(_host.toJson());
    final h = AppSettingsBackup.parse(jsonEncode(data)).hosts.single;
    expect(h.id, isNot(_host.id));
    expect(h.address, _host.address);
    expect(h.auth, _host.auth);
    expect(h.dshMode, _host.dshMode);
    expect(h.compression, isFalse);
    expect(h.remotePort, 4111);
    expect(h.joinHive, isFalse);
    expect(h.usesDefaultCommand, isTrue);
    expect(h.attachTokenFile, isNull);
    expect(h.workingDirectory, isNull);
    expect(h.hostKeyFingerprint, isNull);
    expect(h.hostKeyType, isNull);
  });

  test('only an attached DSH requires a valid remote port in an address backup', () {
    for (final port in [0, 70000]) {
      String backupFor(SshDshMode mode) => AppSettingsBackup.encode(
        _settings,
        hosts: [_host.copyWith(dshMode: mode, remotePort: port)],
      );
      for (final mode in [SshDshMode.none, SshDshMode.managed]) {
        expect(AppSettingsBackup.parse(backupFor(mode)).hosts.single.remotePort, 3080);
      }
      expect(() => AppSettingsBackup.parse(backupFor(SshDshMode.attachOnly)), throwsFormatException);
    }
  });

  test('attached DSH accepts a bare address and a separate port, with a loopback default', () {
    SshHostConfig parse(String address) => AppSettingsBackup.parse(
      AppSettingsBackup.encode(_settings, hosts: [_host.copyWith(remoteHost: address)]),
    ).hosts.single;
    expect(parse('').remoteHost, '127.0.0.1');
    expect(parse('[2001:db8::7]').remoteHost, '2001:db8::7');
    expect(parse('DSH.lan').remoteHost, 'dsh.lan');
    for (final invalid in ['https://dsh.lan/', 'host:4111', 'user@host', 'bad host']) {
      expect(() => parse(invalid), throwsFormatException);
    }
  });

  test('repeated imports merge with existing SSH entries, keeping pins and distinct remote ports', () async {
    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([_host.toJson()]),
    });
    final c = ProviderContainer.test();
    final file = AppSettingsBackup.encode(
      _settings,
      hosts: [
        _host.copyWith(host: 'LAPTOP.test', name: 'Duplicate'),
        _host.copyWith(remoteHost: 'dsh.lan'),
        _host.copyWith(remotePort: 4222),
      ],
    );
    for (var i = 0; i < 2; i++) {
      expect(await c.read(hostsProvider.notifier).addSshAddresses(AppSettingsBackup.parse(file).hosts), isTrue);
    }
    final fresh = ProviderContainer.test();
    await fresh.read(hostsProvider.notifier).ready;
    final hosts = fresh.read(hostsProvider).ssh;
    expect(hosts, hasLength(3));
    expect(hosts[1].remoteHost, 'dsh.lan');
    expect(hosts[1].remotePort, _host.remotePort);
    expect(hosts.first.toJson(), _host.toJson());
    expect(hosts.last.remotePort, 4222);
    expect(hosts.last.id, isNot(_host.id));
    expect(hosts.last.hostKeyFingerprint, isNull);
  });

  test('wrong format, unsupported version and malformed last host reject the whole file', () {
    for (final change in [
      {'kind': 'profile'},
      {'version': 2},
      {
        'options': {'queueDuringTurn': 'true'},
      },
      {'theme': 'unknown'},
      {'textScale': 7},
      {'avatarSize': -1},
      {'assistantStyle': 'invalid'},
      {'foldAfterLines': -1},
      {'liveProcessCount': -1},
      {'liveProcessCount': 2.5},
      {
        'ssh': [
          _host.toJson(),
          {'host': 'missing'},
        ],
      },
    ]) {
      final data = jsonDecode(backup)..addAll(change);
      expect(() => AppSettingsBackup.parse(jsonEncode(data)), throwsFormatException);
    }
  });

  Future<ProviderContainer> pump(WidgetTester tester, _Out out, FakePicker picker) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [shareOutProvider.overrideWithValue(out), attachmentPickerProvider.overrideWithValue(picker)],
        child: MaterialApp(
          locale: AppLocale.zhCN,
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: AppLocale.supported,
          theme: buildLightTheme(),
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) =>
                  TextButton(onPressed: () => showAppSettingsBackup(context, ref), child: const Text('Open')),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(tester.element(find.text('Open')), listen: false);
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  testWidgets('export defaults to preferences only and includes addresses only by explicit choice', (tester) async {
    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([_host.toJson()]),
    });
    final out = _Out();
    await pump(tester, out, FakePicker());
    await tap(tester, find.text('Open'));
    await tap(tester, find.text(l.hubBackupSave));
    expect(out.savedName, endsWith('.json'));
    expect(out.fileMime, 'application/json');
    expect(AppSettingsBackup.parse(out.content!).hosts, isEmpty);
    await tap(tester, find.text('Open'));
    await tap(tester, find.text(l.hubBackupSsh));
    await tap(tester, find.text(l.hubBackupSave));
    expect(AppSettingsBackup.parse(out.content!).hosts.single.address, _host.address);
    expect(out.content, isNot(contains('private-')));
  });

  testWidgets('a tap beside the sheet saves nothing', (tester) async {
    final out = _Out();
    await pump(tester, out, FakePicker());
    await tap(tester, find.text('Open'));
    await tester.tapAt(const Offset(200, 10));
    await tester.pumpAndSettle();
    expect(find.text(l.hubBackupSave), findsNothing);
    expect(out.savedName, isNull);
  });

  testWidgets('a refused preference write reports failure and retry saves the value already on screen', (tester) async {
    final previous = SharedPreferencesStorePlatform.instance;
    final store = _Preferences();
    SharedPreferencesStorePlatform.instance = store;
    addTearDown(() {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = previous;
    });
    final c = await pump(tester, _Out(), FakePicker()..text = backup);
    Future<void> restore() async {
      await tap(tester, find.text('Open'));
      await tap(tester, find.text(l.hubBackupOpen));
      await tap(tester, find.widgetWithText(FilledButton, l.hubBackupRestore));
    }

    store.refused = 'flutter.assistant_avatar_size';
    await restore();
    expect(find.text(l.hubBackupFailed), findsOneWidget);
    expect(c.read(hostsProvider).ssh, isEmpty);
    store.refused = 'flutter.chat_suggestions';
    await restore();
    expect(find.text(l.hubBackupFailed), findsOneWidget);
    expect((await store.getAll())['flutter.assistant_avatar_size'], _settings.assistantAvatarSize);
    store.refused = null;
    await restore();
    expect(find.text(l.hubBackupSaved), findsOneWidget);
    expect((await store.getAll())['flutter.chat_suggestions'], _settings.chatSuggestions);
    expect((await store.getAll())['flutter.show_message_times'], _settings.showMessageTimes);
    expect(c.read(hostsProvider).ssh.single.address, _host.address);
  });

  testWidgets('file picker cancellation, invalid input and declining confirmation leave settings untouched', (
    tester,
  ) async {
    final picker = FakePicker();
    final c = await pump(tester, _Out(), picker);
    Future<void> open(String? text) async {
      picker.text = text;
      await tap(tester, find.text('Open'));
      await tap(tester, find.text(l.hubBackupOpen));
    }

    await open(null);
    expect(find.byType(ConfirmDialog), findsNothing);
    await open('private-invalid-input');
    expect(find.text(l.hubBackupInvalid), findsOneWidget);
    expect(find.textContaining('private-invalid-input'), findsNothing);
    await open(AppSettingsBackup.encode(_settings, hosts: [_host, _host.copyWith(remotePort: 4222)]));
    expect(find.textContaining(_host.address), findsOneWidget);
    expect(find.textContaining('${l.remoteDshPort} 4111'), findsOneWidget);
    expect(find.textContaining('${l.remoteDshPort} 4222'), findsOneWidget);
    await tap(tester, find.text(l.commonCancel));
    expect(c.read(settingsProvider).themeMode, ThemeMode.system);
    expect(c.read(hostsProvider).ssh, isEmpty);
    await open(backup);
    await tap(tester, find.widgetWithText(FilledButton, l.hubBackupRestore));
    expect(c.read(settingsProvider).themeMode, ThemeMode.dark);
    expect(c.read(hostsProvider).ssh.single.address, _host.address);
    expect(find.text(l.hubBackupSaved), findsOneWidget);
  });
}

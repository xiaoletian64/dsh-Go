import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/ui/engine/engine_status.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() => AppLocale.use(AppLocale.zhCN));

  test('upgrade failures explain preservation and backup in both languages', () {
    for (final locale in [AppLocale.zhCN, AppLocale.en]) {
      AppLocale.use(locale);
      expect(humanizeRuntimeError('install failed: runtime_upgrade_blocked:base'), appL10n.phoneRuntimeUpgradeBase);
      expect(
        humanizeRuntimeError('runtime_upgrade_blocked:base, bundled=123456789abc, installed=0123456789ab'),
        appL10n.phoneRuntimeUpgradeBase,
      );
      for (final reason in ['transaction', 'legacy_interrupted']) {
        expect(
          humanizeRuntimeError('install failed: runtime_upgrade_blocked:$reason'),
          appL10n.phoneRuntimeUpgradeInterrupted,
        );
      }
      expect(
        humanizeRuntimeError('install failed: runtime_upgrade_blocked:symlink'),
        appL10n.phoneRuntimeUpgradeSymlink,
      );
      expect(
        humanizeRuntimeError('install failed: runtime_upgrade_blocked:running'),
        appL10n.phoneRuntimeUpgradeRunning,
      );
      expect(
        humanizeRuntimeError('install failed: runtime_upgrade_blocked:observation_failed'),
        appL10n.phoneRuntimeUpgradeObservationFailed,
      );
    }
  });

  test('archive decoding failures have their own explanation after checksum verification', () {
    for (final locale in AppLocale.supported) {
      AppLocale.use(locale);
      final message = humanizeRuntimeError('install failed: runtime_upgrade_blocked:archive_extract,layer=engine');
      expect(message, appL10n.phoneRuntimeArchiveExtract);
      expect(message, isNot(contains('SHA-256')));
      expect(humanizeRuntimeError('install failed: Compressed data is corrupt'), message);
      expect(humanizeRuntimeError('install failed: ENOSPC'), appL10n.commonStorageFull);
    }
  });

  test('#1080 checksum errors use the app language without exposing native details', () {
    for (final locale in AppLocale.supported) {
      AppLocale.use(locale);
      final message = humanizeRuntimeError('install failed: runtime_upgrade_blocked:archive_checksum,layer=engine,read=17,expected=500');
      expect(message, appL10n.phoneEngineRuntimeCorrupt);
      expect(message, isNot(contains('read=17')));
    }
    expect(humanizeRuntimeError('install failed: 运行时包校验失败（sha256 不匹配）'), appL10n.phoneEngineRuntimeCorrupt);
    expect(humanizeRuntimeError('install failed: plugin 校验失败'), isNull);
  });

  test('unrecognized upgrade details are not echoed into UI', () {
    expect(
      humanizeRuntimeError('install failed: runtime_upgrade_blocked:private-path-token-fixture'),
      appL10n.phoneRuntimeUpgradeManifest,
    );
    expect(humanizeRuntimeError('install failed: unknown native message'), isNull);
  });
}

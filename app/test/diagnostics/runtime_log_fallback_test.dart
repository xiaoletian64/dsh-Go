import 'package:dsh_app/diagnostics/diagnostics_bundle.dart';
import 'package:dsh_app/diagnostics/diagnostics_channel.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/workshop_catalog_state.dart';
import 'package:dsh_app/ui/settings/diagnostics_page.dart';
import 'package:dsh_app/workshop/workshop_client.dart';
import 'package:dsh_app/workshop/workshop_models.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../workshop/support.dart' show workshopCatalogJson, workshopTestDate;

class _Bridge extends RuntimeBridge {
  @override
  Stream<RuntimeEvent> get events => const Stream.empty();
  @override
  Future<RuntimeStatus> status() async => const RuntimeStatus(phase: RuntimePhase.installed);
  @override
  Future<List<String>> logs({int lines = 500}) async => throw StateError('historical logs unavailable');
}

class _Diagnostics extends DiagnosticsChannel {
  @override
  Future<NativeDiagnostics> info() async => const NativeDiagnostics();
  @override
  Future<List<String>> engineLog({int maxBytes = 512 * 1024}) async => const [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('only a manual export reports an observed public Workshop catalogue failure', () async {
    SharedPreferences.setMockInitialValues({});
    final cached = WorkshopCatalogSnapshot(
      catalog: WorkshopCatalog.fromJson(workshopCatalogJson()),
      fetchedAt: DateTime.utc(2026, 11, 12),
      stale: true,
    );
    var opens = 0;
    String? error = 'workshop_catalog_rollback';
    final c = ProviderContainer(
      overrides: [
        runtimeBridgeProvider.overrideWithValue(_Bridge()),
        localRuntimeLogsProvider.overrideWithBuild((ref, notifier) => const []),
        settingsProvider.overrideWithBuild((ref, notifier) => const AppSettings(loaded: true)),
        diagnosticsChannelProvider.overrideWithValue(_Diagnostics()),
        workshopCatalogProvider.overrideWithBuild((ref, notifier) {
          opens++;
          return WorkshopCatalogState(
            refreshError: error,
            snapshot: cached,
            origin: Uri.parse('https://example.invalid/private'),
            query: 'private search text',
          );
        }),
      ],
    );
    addTearDown(c.dispose);
    Future<Object?> summary({bool manual = true}) async {
      final collect = Provider((ref) => collectDiagnostics(ref, DateTime.utc(2026, 11, 12), includeWorkshop: manual));
      return DiagnosticsBundle.summary(await c.read(collect))['workshop'];
    }

    expect(await summary(), isNull);
    expect(opens, 0, reason: 'collecting diagnostics never opens the Workshop');
    c.read(workshopCatalogProvider);
    expect(await summary(manual: false), isNull);
    expect(await summary(), {
      'refreshError': 'workshop_catalog_rollback',
      'generatedAt': workshopTestDate,
      'entries': 1,
      'withdrawn': 0,
    });
    expect(opens, 1);
    for (final value in ['private response body', null]) {
      error = value;
      expect(c.refresh(workshopCatalogProvider).refreshError, value);
      expect(await summary(), isNull);
    }
  });

  test('diagnostics retains independent in-memory fallback and explicit report count', () async {
    SharedPreferences.setMockInitialValues({});
    const logs = ['first', 'same', 'same'];
    final c = ProviderContainer(
      overrides: [
        runtimeBridgeProvider.overrideWithValue(_Bridge()),
        localRuntimeLogsProvider.overrideWithBuild((ref, notifier) => logs),
        settingsProvider.overrideWithBuild((ref, notifier) => const AppSettings(loaded: true)),
        diagnosticsChannelProvider.overrideWithValue(_Diagnostics()),
      ],
    );
    addTearDown(c.dispose);
    final collect = Provider((ref) => collectDiagnostics(ref, DateTime.utc(2026, 11, 1)));
    final result = await c.read(collect);
    expect(result.engineLog, logs);
    final report = DiagnosticsPage.report(
      runtime: c.read(localRuntimeProvider),
      settings: const AppSettings(),
      connection: 'test',
      logLines: logs.length,
    );
    expect((report['runtime'] as Map)['logLines'], 3);
  });
}

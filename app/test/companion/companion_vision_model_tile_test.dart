import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/notify/chat_alerts.dart' show companionHostKey;
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/read_list_cache.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/ui/companion/companion_vision_model_tile.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';

class _Host extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
  void change() => state = const HostRef.ssh('other');
}

class _Bridge extends DshConnection {
  _Bridge() : super(Uri.parse('http://test.invalid'));
  final answer = Completer<bool?>();
  final queries = <(String, Map<String, String>?)>[];

  @override
  Future<DshHttpResponse> get(
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
    bool followRedirects = true,
    int? maxResponseBytes,
  }) async {
    queries.add((path, query));
    final supported = await answer.future;
    return DshHttpResponse(
      supported == null ? 404 : 200,
      'application/json',
      utf8.encode(
        jsonEncode(
          supported == null
              ? {}
              : {
                  ...?query,
                  'v': 1,
                  'instanceId': 'test',
                  'supported': supported,
                  if (supported)
                    'capability': {
                      'noTools': true,
                      'transientImage': 'jpeg-512-inline',
                      'physicalDispatch': 'fetch-invoked',
                      'rawUsage': 'unavailable',
                      'maxPhysicalRequests': 1,
                    },
                },
        ),
      ),
    );
  }
}

void main() {
  for (final result in ['unsupported', 'supported', 'older host', 'offline', 'switch host']) {
    testWidgets('picture model checks the saved route only — $result', (tester) async {
      final bridge = _Bridge();
      final client = DshClient(bridge);
      addTearDown(client.close);
      final host = _Host();
      final saved = <(String, String)>[];
      const provider = 'custom';
      const original = ModelSelection(provider: provider, model: 'original');
      final catalog = ModelCatalog(
        defaultSelection: original,
        routableProviders: const [provider],
        groups: const [
          ProviderGroup(provider, 'Demo', [
            ModelInfo(provider: provider, id: 'original', name: 'Original'),
            ModelInfo(provider: provider, id: 'candidate', name: 'Candidate'),
          ]),
        ],
        failures: const [],
      );
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: CompanionVisionModelTile(
              host: companionHostKey(HostRef.local),
              current: original,
              onSelected: (selection, host) => saved.add((selection.model, host)),
            ),
          ),
          overrides: [
            activeHostProvider.overrideWith(() => host),
            modelSelectionScopeProvider.overrideWith((ref) {
              ref.watch(activeHostProvider);
              return Object();
            }),
            readListLiveConnectionProvider.overrideWithValue(HostConnection(client: client, isLocal: true)),
            modelListViewProvider.overrideWithValue(ReadListView(value: catalog)),
          ],
        ),
      );
      await tester.tap(find.text('看图使用的模型'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Candidate'));
      await tester.pumpAndSettle();
      expect(bridge.queries, isEmpty);
      await tester.ensureVisible(find.text('保存'));
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(bridge.queries.single.$1, '/dsh-go/v1/companion/auxiliary');
      expect(bridge.queries.single.$2, {'kind': 'screen', 'provider': provider, 'model': 'candidate'});
      expect(saved, isEmpty);
      if (result == 'switch host') {
        host.change();
        await tester.pump();
      }
      if (result == 'offline') {
        bridge.answer.completeError(TimeoutException('offline'));
      } else {
        bridge.answer.complete(result == 'older host' ? null : result != 'unsupported');
      }
      await tester.pumpAndSettle();
      if (result == 'unsupported') {
        expect(saved, isEmpty);
        expect(find.textContaining('这个模型看不了图'), findsOneWidget);
        expect(find.textContaining('Original'), findsOneWidget);
        host.change();
        await tester.pumpAndSettle();
        expect(find.textContaining('这个模型看不了图'), findsNothing);
      } else if (result == 'switch host') {
        expect(saved, isEmpty);
        expect(find.textContaining('Original'), findsNothing);
      } else {
        expect(saved, [('candidate', companionHostKey(HostRef.local))]);
        expect(find.textContaining('这个模型看不了图'), findsNothing);
      }
    });
  }
}

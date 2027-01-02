import 'dart:async';

import 'package:dsh_app/companion/companion_state.dart';
import 'package:dsh_app/state/read_list_epoch.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../state/read_list_refresh_test.dart'
    show ListHost, SwitchWorkspacePrefs, listOverrides, switchIdentityProvider;

class _Workspace extends SwitchWorkspacePrefs {
  final entered = Completer<void>();
  final selected = Completer<String?>();

  @override
  Future<String?> selection() {
    entered.complete();
    return selected.future;
  }
}

void main() {
  for (final step in ['directory', 'selected directory', 'creation']) {
    test('the first full room survives the list identity becoming known during $step', () async {
      SharedPreferences.setMockInitialValues({});
      final host = ListHost('local');
      final prefs = _Workspace();
      final container = ProviderContainer(overrides: listOverrides(host, prefs: prefs));
      addTearDown(() async {
        container.dispose();
        await host.client.close();
      });
      final identity = container.read(switchIdentityProvider.notifier)..set(null);
      final create = Completer<void>();
      final created = Completer<Object?>();
      host.carrier.handlers
        ..['session/create'] = (_) {
          create.complete();
          return created.future;
        }
        ..['agentPresets/list'] = (_) => {
          'presets': [
            {'id': companionPresetId},
          ],
        };
      host.carrier.handlers['agentPresets/select'] = (_) => companionPresetId;
      if (step == 'creation') prefs.selected.complete(null);
      final sessions = container.read(companionSessionsProvider.notifier);
      final pending = sessions.ensure();
      await Future.any([prefs.entered.future, pending]);
      if (step == 'creation') await Future.any([create.future, pending]);
      // The account and runtime root are learned asynchronously on startup.
      // This rebuilds the drawer's session list without changing the client.
      await container.read(sessionsProvider.future);
      identity.set(ReadListIdentity.of(['known']));
      await container.read(sessionsProvider.future);
      if (step != 'creation') prefs.selected.complete(step == 'directory' ? null : 'removed');
      created.complete({'sessionId': 'first'});
      final room = await pending;
      expect(room.sessionId, 'first');
      expect(room.inlinePersona, isFalse);
      expect(host.carrier.argsOf('session/create'), hasLength(1));
      expect(host.carrier.argsOf('agentPresets/select'), hasLength(1));
    });
  }

  for (final change in ['account', 'credentials']) {
    test('changing the $change during workspace selection retires the room before creation', () async {
      SharedPreferences.setMockInitialValues({});
      final host = ListHost('local');
      final prefs = _Workspace();
      final container = ProviderContainer(overrides: listOverrides(host, prefs: prefs));
      addTearDown(() async {
        container.dispose();
        await host.client.close();
      });
      final identity = container.read(switchIdentityProvider.notifier);
      if (change == 'credentials') identity.set(null);
      final sessions = container.read(companionSessionsProvider.notifier);
      final pending = sessions.ensure();
      await Future.any([prefs.entered.future, pending]);
      await container.read(sessionsProvider.future);
      if (change == 'credentials') {
        container.read(readListCredentialEpochProvider.notifier).advance();
      } else {
        identity.set(ReadListIdentity.of(['another']));
      }
      await container.pump();
      prefs.selected.complete('retired');
      await expectLater(pending, throwsA(isA<DshClosedException>()));
      expect(host.carrier.argsOf('session/create'), isEmpty);
    });
  }
}

import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../remote/direct/direct_host.dart';
import '../remote/direct/direct_link.dart';
import 'hosts_state.dart';
import 'read_list_epoch.dart';

final directHostsProvider = AsyncNotifierProvider<DirectHosts, List<DirectHost>>(DirectHosts.new);
final directHostProvider = Provider.autoDispose.family<DirectHost?, String>((ref, id) {
  return ref.watch(directHostsProvider).value?.where((host) => host.id == id).firstOrNull;
});

/// Reading the host list never opens the credential vault. Only a selected
/// endpoint gets its own session, bound to the full base URL including path.
class DirectHosts extends AsyncNotifier<List<DirectHost>> {
  static const prefsKey = 'remote_direct_hosts';
  static String _key(String id) => 'direct.$id.session';

  @override
  Future<List<DirectHost>> build() async {
    final prefs = await SharedPreferences.getInstance();
    return [
      for (final item in prefs.getStringList(prefsKey) ?? const <String>[]) ?DirectHost.fromJson(jsonDecode(item)),
    ];
  }

  Future<DshClient> connect(DirectHost host) async {
    final value = await ref.read(secretStoreProvider).read(_key(host.id));
    if (value == null) throw directSessionExpired();
    final data = jsonDecode(value) as Map<String, Object?>;
    final cookie = DshCookie.fromJson(data);
    if (data['url'] != host.url.toString() || cookie.isExpiredAt(DateTime.now())) throw directSessionExpired();
    try {
      return await DshClient.connect(baseUri: host.url, cookie: cookie);
    } on DshHttpException catch (error) {
      if (error.isUnauthorized || error.isForbidden) throw directSessionExpired();
      rethrow;
    }
  }

  Future<void> _persist(List<DirectHost> hosts, Future<void> Function() updateSession) async {
    final prefs = await SharedPreferences.getInstance();
    final previous = prefs.getStringList(prefsKey);
    try {
      if (!await prefs.setStringList(prefsKey, hosts.map(jsonEncode).toList())) {
        throw StateError('Could not save direct hosts');
      }
      await updateSession();
    } catch (_) {
      // SharedPreferences updates its cache even on a refused write. Restore
      // only this key, also undoing a successful write if the vault failed.
      if (previous == null) {
        await prefs.remove(prefsKey);
      } else {
        await prefs.setStringList(prefsKey, previous);
      }
      rethrow;
    }
    state = AsyncData(hosts);
  }

  // Only serialize local writes. Sign-in can wait on the network while
  // another host is removed, so take the list snapshot inside the queue.
  Future<void> _tail = Future.value();

  Future<T> _edit<T>(Future<T> Function(List<DirectHost>) change) {
    final next = _tail.then((_) async => change(await future));
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<DirectHost> saveSession({
    required String name,
    required Uri url,
    required DshCookie session,
    DirectHost? existing,
  }) => _edit((hosts) async {
    if (existing != null && (!hosts.contains(existing) || existing.url != url)) throw StateError('Host changed');
    final display = name.trim().isEmpty ? url.authority : name.trim();
    final host = existing == null
        ? DirectHost.create(display, url)
        : DirectHost(id: existing.id, name: display, url: url, loginRevision: existing.loginRevision + 1);
    await _persist([for (final item in hosts) item == existing ? host : item, if (existing == null) host], () {
      if (existing != null) ref.read(readListCredentialEpochProvider.notifier).advance();
      return ref
          .read(secretStoreProvider)
          .write(_key(host.id), jsonEncode({...session.toJson(), 'url': url.toString()}));
    });
    return host;
  });

  Future<void> remove(DirectHost host) => _edit((hosts) async {
    await _persist(
      hosts.where((entry) => entry.id != host.id).toList(),
      () => ref.read(secretStoreProvider).delete(_key(host.id)),
    );
    await ref.read(activeHostProvider.notifier).forget((h) => h == HostRef.direct(host.id));
  });
}

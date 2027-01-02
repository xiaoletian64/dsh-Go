import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../remote/relay/network_route.dart';

export '../remote/relay/network_route.dart'
    show RemoteTransportPreference, RemoteTransportPolicy, automaticRemoteTransport;

final remoteTransportProvider = AsyncNotifierProvider<RemoteTransportController, RemoteTransportPolicy>(
  RemoteTransportController.new,
);

class RemoteTransportController extends AsyncNotifier<RemoteTransportPolicy> {
  static const prefsKey = 'remote_transport';

  // Old installs saved either a mode or the standalone cellular override.
  RemoteTransportPolicy _read(SharedPreferences prefs) {
    final saved = prefs.getString(prefsKey)?.split(',') ?? const [];
    return (
      mode: RemoteTransportPreference.values.asNameMap()[saved.firstOrNull] ?? RemoteTransportPreference.automatic,
      cellularRelay: saved.contains('cellularRelay'),
    );
  }

  @override
  Future<RemoteTransportPolicy> build() async => _read(await SharedPreferences.getInstance());

  Future<void> set({RemoteTransportPreference? mode, bool? cellularRelay}) async {
    final prefs = await SharedPreferences.getInstance();
    final current = _read(prefs);
    final selected = mode ?? current.mode;
    final mobile = cellularRelay ?? current.cellularRelay;
    final saved = [
      if (!mobile || selected != RemoteTransportPreference.automatic) selected.name,
      if (mobile) 'cellularRelay',
    ].join(',');
    if (await prefs.setString(prefsKey, saved) && ref.mounted) state = AsyncData(_read(prefs));
  }
}

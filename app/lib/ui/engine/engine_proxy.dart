import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../l10n/l10n.dart';
import '../common/brief_notice.dart';
import '../settings/settings_widgets.dart';
import '../workspace/text_prompt.dart';

// PerformancePolicy reads this on the next regular Android engine launch.
// It is a device preference, never part of a host or a settings export.
const _key = 'engine.network_proxy';
final _proxy = FutureProvider.autoDispose<String>(
  (ref) async => (await SharedPreferences.getInstance()).getString(_key) ?? '',
);

/// The launcher passes this endpoint through the guest environment. Credentials
/// belong outside this setting because a PRoot launch can place it on argv.
bool validEngineProxy(String address) {
  if (address.isEmpty) return true;
  // Check the entered authority before URI normalization can erase a path such as /x/..
  if (!RegExp(r'^https?://[^\s/@%#?\\\x00-\x1f\x7f]+/?$', caseSensitive: false).hasMatch(address)) return false;
  try {
    final uri = Uri.parse(address);
    final port = uri.port; // A very long port can fail here, after parsing succeeds.
    return uri.host.isNotEmpty && port > 0 && port <= 65535;
  } on FormatException {
    return false;
  }
}

class EngineProxyTile extends ConsumerWidget {
  const EngineProxyTile({super.key});

  Future<void> _edit(BuildContext context, WidgetRef ref, String current) async {
    final l10n = context.l10n;
    final text = await showTextPrompt(
      context,
      title: l10n.linuxProxyTitle,
      initial: current,
      hint: 'http://127.0.0.1:7890',
      caption: l10n.engineNetworkProxyCaption,
      mono: true,
      keyboardType: TextInputType.url,
      validate: (value) => validEngineProxy(value) ? null : l10n.engineNetworkProxyInvalid,
    );
    if (!context.mounted || text == null || text == current) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = text.isEmpty ? await prefs.remove(_key) : await prefs.setString(_key, text);
      if (!context.mounted) return;
      if (saved) ref.invalidate(_proxy);
      showBriefNotice(context, saved ? l10n.engineNetworkProxyHint : l10n.commonSaveFailedRetry);
    } catch (_) {
      if (context.mounted) showBriefNotice(context, l10n.commonSaveFailedRetry);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final value = ref.watch(_proxy).value;
    final l10n = context.l10n;
    return SettingsTile(
      spot: Spots.engineNetworkProxy,
      subtitle: l10n.engineNetworkProxyHint,
      value: Text(
        value == null
            ? '—'
            : value.isEmpty
            ? l10n.commonNotSet
            : l10n.pluginsConfigured,
      ),
      onTap: value == null ? null : () => _edit(context, ref, value),
    );
  }
}

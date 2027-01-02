import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../diagnostics/diagnostics_channel.dart';
import '../../l10n/l10n.dart';
import '../../state/android_features.dart';
import '../../state/phone_state.dart' show phoneChannelProvider;
import '../common/brief_notice.dart';
import '../theme/app_icons.dart';
import 'settings_widgets.dart';

final _storage = FutureProvider.autoDispose<AppStorage?>((ref) => ref.watch(diagnosticsChannelProvider).appStorage());

/// Android reports the cache as part of data, including the app's external cache.
class AppStorageSection extends ConsumerWidget {
  const AppStorageSection({super.key});

  static String _size(int bytes) {
    if (bytes > 0 && bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
    final mib = bytes / (1024 * 1024);
    return mib >= 1024 ? '${(mib / 1024).toStringAsFixed(1)} GiB' : '${mib.toStringAsFixed(1)} MiB';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(operatingSystemProvider) != 'android') return const SizedBox.shrink();
    final l10n = context.l10n;
    final sample = ref.watch(_storage);
    final usage = sample.value;
    final held = usage?.openDeletedBytes;
    return SettingsSection(
      title: l10n.diagnosticsStorageTitle,
      footer: Text(
        [l10n.diagnosticsStorageHint, if (held != null) l10n.diagnosticsStorageOpenDeletedHint].join('\n'),
      ),
      children: [
        SettingsTile(
          title: usage != null
              ? _size(usage.appBytes + usage.dataBytes)
              : sample.isLoading
              ? l10n.stateLoading
              : l10n.remoteUnavailable,
          // The glyph ends where the values below do.
          trailing: Transform.translate(
            offset: const Offset(9, 0),
            child: IconButton(
              tooltip: l10n.pluginsRefresh,
              onPressed: sample.isLoading ? null : () => ref.invalidate(_storage),
              icon: const Icon(AppIcons.refresh),
            ),
          ),
        ),
        if (usage != null) ...[
          InfoRow(label: l10n.diagnosticsStorageApp, value: _size(usage.appBytes)),
          InfoRow(label: l10n.diagnosticsStorageData, value: _size(usage.dataBytes)),
          InfoRow(label: l10n.diagnosticsStorageCache, value: _size(usage.cacheBytes)),
          if (held != null) InfoRow(label: l10n.diagnosticsStorageOpenDeleted, value: _size(held)),
        ],
        SettingsTile(
          title: l10n.phoneRestrictedOpenInfo,
          onTap: () async {
            final opened = await ref.read(phoneChannelProvider).openAppDetails();
            if (!opened && context.mounted) showBriefNotice(context, l10n.phoneOpenAppInfoFailed);
          },
        ),
      ],
    );
  }
}

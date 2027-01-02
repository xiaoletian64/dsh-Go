import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show FilteringTextInputFormatter;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/root_state.dart' show localRootUnlockedProvider;
import '../../state/update_state.dart';
import '../../update/privileged_installer.dart';
import '../common/expand_reveal.dart';
import '../common/row_marks.dart';
import '../phone/android_shell_page.dart';
import '../settings/settings_widgets.dart';

/// 「安装方式」 of the update sheet: the current one, unfolding into the others,
/// then only what the chosen one needs.
class UpdateRouteSection extends ConsumerStatefulWidget {
  const UpdateRouteSection({
    super.key,
    required this.update,
    required this.route,
    required this.port,
    required this.validPort,
    required this.onPortChanged,
  });

  final AppUpdateState update;
  final UpdateInstallRoute route;
  final TextEditingController port;
  final bool validPort;
  final VoidCallback onPortChanged;

  @override
  ConsumerState<UpdateRouteSection> createState() => _UpdateRouteSectionState();
}

class _UpdateRouteSectionState extends ConsumerState<UpdateRouteSection> {
  /// These marks end at their ink, a tile's own trailing pad leaves room for a chevron's.
  static const _markPad = EdgeInsets.only(right: SettingsMetrics.inset - SettingsMetrics.trailingPad);

  bool _open = false;

  static String _label(L10n l10n, UpdateInstallRoute route) => switch (route) {
    UpdateInstallRoute.system => l10n.selfUpdateSystem,
    UpdateInstallRoute.shizuku => l10n.selfUpdateShizuku,
    UpdateInstallRoute.adb => l10n.selfUpdateAdb,
    UpdateInstallRoute.root => l10n.selfUpdateRoot,
  };

  void _pick(UpdateInstallRoute route) {
    setState(() => _open = false);
    if (route == widget.route) return;
    widget.port.clear();
    ref.read(appUpdateProvider.notifier).selectInstallRoute(route);
  }

  Future<void> _pair() async {
    await Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => const AndroidShellPage()));
    if (mounted) unawaited(ref.read(appUpdateProvider.notifier).refreshInstallStatus());
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final controller = ref.read(appUpdateProvider.notifier);
    final update = widget.update;
    final route = widget.route;
    final status = update.privilegedStatus;
    final loading = update.loadingInstallStatus;
    final uid = status.shizukuUid;
    final options = [
      UpdateInstallRoute.system,
      UpdateInstallRoute.shizuku,
      UpdateInstallRoute.adb,
      // Only while a Root plugin is enabled on this phone.
      if (ref.watch(localRootUnlockedProvider)) UpdateInstallRoute.root,
    ];
    return SettingsSection(
      margin: EdgeInsets.zero,
      footer: route == UpdateInstallRoute.system
          ? null
          : Text(
              [
                route == UpdateInstallRoute.root ? l10n.selfUpdateRootHint : l10n.selfUpdateNativeConfirm,
                if (route == UpdateInstallRoute.adb) l10n.selfUpdateAdbHint,
                if (update.privilegedErrorCode case final code?) l10n.selfUpdateErrorCode(code),
              ].join('\n'),
            ),
      children: [
        SettingsTile(
          key: ValueKey('update-route-${route.name}'),
          title: l10n.selfUpdateTransport,
          value: Text(_label(l10n, route)),
          trailing: Padding(
            padding: _markPad,
            child: RowExpandArrow(open: _open),
          ),
          onTap: loading ? null : () => setState(() => _open = !_open),
        ),
        ExpandReveal(
          open: _open,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final option in options)
                Semantics(
                  checked: option == route,
                  inMutuallyExclusiveGroup: true,
                  child: SettingsTile(
                    title: _label(l10n, option),
                    trailing: Padding(
                      padding: _markPad,
                      child: RowCheck(visible: option == route),
                    ),
                    onTap: loading ? null : () => _pick(option),
                  ),
                ),
            ],
          ),
        ),
        if (route == UpdateInstallRoute.shizuku)
          SettingsTile(
            key: const ValueKey('update-authorize-shizuku'),
            title: l10n.selfUpdateAuthorize,
            subtitle: uid != null && uid != 2000
                ? l10n.selfUpdateUnsupportedIdentity
                : status.shizukuInstalled && status.shizukuRunning && status.shizukuGranted
                ? l10n.selfUpdateReady
                : l10n.selfUpdatePermissionRequired,
            onTap: loading ? null : () => unawaited(controller.requestUpdateShizukuPermission()),
          ),
        if (route == UpdateInstallRoute.adb) ...[
          SettingsTile(
            key: const ValueKey('update-adb-pairing'),
            title: l10n.selfUpdatePairing,
            value: Text(status.adbPaired ? l10n.selfUpdateAdbPaired : l10n.selfUpdateAdbNotPaired),
            onTap: loading ? null : _pair,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(SettingsMetrics.inset, 6, SettingsMetrics.inset, 8),
            child: TextField(
              key: const ValueKey('update-adb-port'),
              controller: widget.port,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              onChanged: (_) => widget.onPortChanged(),
              decoration: InputDecoration(
                labelText: l10n.androidShellConnectPort,
                helperText: l10n.androidShellConnectPortHint,
                helperMaxLines: 4,
                errorText: widget.validPort ? null : l10n.androidShellErrorInvalidArguments,
                errorMaxLines: 3,
              ),
            ),
          ),
        ],
        if (route != UpdateInstallRoute.system)
          SettingsTile(
            title: l10n.selfUpdateRefresh,
            chevron: false,
            onTap: loading ? null : () => unawaited(controller.refreshInstallStatus()),
          ),
      ],
    );
  }
}

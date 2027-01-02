import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/phone_state.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/confirm_dialog.dart';
import '../common/expand_reveal.dart';
import '../common/risk_notice.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'android_shell_page.dart';
import 'dnd_mode_page.dart';

Future<void> showA11yRestoreSheet(BuildContext context) =>
    showAppSheet<void>(context, isScrollControlled: true, builder: (_) => const A11yRestoreSheet());

class A11yRestoreSheet extends ConsumerStatefulWidget {
  const A11yRestoreSheet({super.key});

  @override
  ConsumerState<A11yRestoreSheet> createState() => _A11yRestoreSheetState();
}

class _A11yRestoreSheetState extends ConsumerState<A11yRestoreSheet> {
  bool _busy = false;
  String? _message;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: () => unawaited(ref.read(phoneProvider.notifier).refreshStatus()));
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _pause(bool paused) async {
    final l = context.l10n;
    if (paused) {
      final confirmed = await showConfirm(
        context,
        title: l.a11yRestorePauseTitle,
        body: l.a11yRestorePauseHint,
        action: l.a11yRestorePauseAction,
      );
      if (!confirmed || !mounted) return;
    }
    final status = ref.read(phoneProvider).status;
    if (!status.ready || !status.enabled || status.a11yKeeper.paused == paused) return;
    if (paused && !status.a11yKeeper.granted) return;
    setState(() => _busy = true);
    final ok = await ref.read(phoneProvider.notifier).setAccessibilityPaused(paused);
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok) {
      showBriefNotice(context, l.commonFailedTryAgain);
    } else if (!paused && !status.a11yKeeper.granted && !status.a11y.serviceConnected) {
      await _openSettings();
    }
  }

  Future<void> _openSettings() async {
    final opened = await ref.read(phoneProvider.notifier).openAccessibilitySettings();
    if (!opened && mounted) showBriefNotice(context, context.l10n.phoneOpenAccessibilityFailed);
  }

  Future<void> _grant(String path) async {
    final status = ref.read(phoneProvider).status;
    if (_busy || !status.ready || !status.enabled || status.background.root.starting) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    final result = await ref.read(phoneProvider.notifier).grantSecureSettings();
    if (!mounted) return;
    final l10n = context.l10n;
    setState(() {
      _busy = false;
      _message = result.pending
          ? (path == 'suiPermission' ? l10n.a11yRestoreWaitingSui : l10n.a11yRestoreWaiting)
          : result.ok
          ? null
          : result.reason ?? l10n.phoneActionFailedLater;
    });
  }

  /// Only a root connection; 不打扰模式 stays as it is, and so does an Android
  /// version that can't run it (the grant needs no virtual display).
  Future<void> _prepareRoot() async {
    if (_busy || !ref.read(phoneProvider).status.ready ||
        !await confirmRisk(context, RiskNotices.rootChannel) || !mounted) {
      return;
    }
    final status = ref.read(phoneProvider).status;
    if (_busy || !status.ready || !status.enabled || status.background.root.starting) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    final result = await ref.read(phoneProvider.notifier).prepareRoot();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _message = result.ok ? null : result.reason ?? context.l10n.phoneActionFailedLater;
    });
  }

  Future<void> _setUp() async {
    // Older Android releases can share the same pairing without a virtual display.
    final supportsDisplay = ref.read(phoneProvider).status.background.androidOk;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => supportsDisplay ? const PhoneDndPage() : const AndroidShellPage(forAccessibilityRestore: true),
      ),
    );
    if (mounted) await ref.read(phoneProvider.notifier).refreshStatus();
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(phoneSettingsObservingProvider);
    final l10n = context.l10n;
    final status = ref.watch(phoneProvider).status;
    final keeper = status.a11yKeeper;
    final privileged = status.background.privileged;
    // The versioned path names Sui and root too; old native modules say it in a11yKeeper.
    final path = privileged?.grantPath ?? keeper.path;
    // Root was picked but its connection is gone: never quietly another way.
    final rootLost = path == 'setup' && (privileged?.rootSelected ?? false);
    final offerRoot =
        path == 'setup' && !rootLost && status.background.supportedModes.contains(PhonePrivilegedMode.root);
    // A root prompt already open (from either page) is answered first, not asked twice.
    final idle = status.ready && status.enabled && !_busy && !status.background.root.starting;
    final text = Theme.of(context).textTheme;
    final colors = DshColors.of(context);
    final connected = status.a11y.serviceConnected;
    Widget state(String message, {bool ok = false}) => Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10,
        children: [
          Icon(ok ? AppIcons.success : AppIcons.paused, size: 20, color: ok ? colors.success : colors.warning),
          Expanded(child: Text(message, style: text.bodyMedium)),
        ],
      ),
    );
    Widget primary(Key key, String label, VoidCallback? onPressed) => FilledButton(
      key: key,
      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
      onPressed: onPressed,
      child: Text(label),
    );
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHeader(l10n.a11yRestoreTitle),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    l10n.a11yRestoreNotice,
                    style: text.bodyMedium?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant, height: 1.5),
                  ),
                  const SizedBox(height: 20),
                  if ((keeper.userId ?? 0) > 0 && !connected) state(l10n.a11yRestoreProfile(keeper.userId!)),
                  if (keeper.paused) ...[
                    state(!keeper.granted && !connected ? l10n.a11yRestoreManualResume : l10n.a11yRestorePaused),
                    primary(
                      const Key('a11y-resume'),
                      keeper.granted || connected ? l10n.a11yRestoreResume : l10n.phoneControlGoSettings,
                      idle ? () => _pause(false) : null,
                    ),
                  ] else if (keeper.granted && status.ready && status.enabled && !connected) ...[
                    state(status.a11y.enabled ? l10n.phoneControlAccessibilityReconnect : l10n.a11yRestoreUnlisted),
                    primary(const Key('a11y-restore-open-settings'), l10n.phoneControlGoSettings, _openSettings),
                  ] else if (keeper.granted) ...[
                    state(status.enabled ? l10n.phoneEnabled : l10n.phoneDisabled, ok: status.enabled),
                    if (connected)
                      OutlinedButton(
                        key: const Key('a11y-pause'),
                        style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                        onPressed: idle ? () => _pause(true) : null,
                        child: Text(l10n.a11yRestorePause),
                      ),
                  ] else ...[
                    primary(
                      const Key('a11y-restore-grant'),
                      switch (path) {
                        'setup' => rootLost ? l10n.phonePrivilegedRootPrepare : l10n.a11yRestoreSetup,
                        'shizuku' => l10n.a11yRestoreGrantShizuku,
                        'shizukuPermission' => l10n.a11yRestoreGrantShizukuPermission,
                        'sui' => l10n.phonePrivilegedGrantSui,
                        'suiPermission' => l10n.phonePrivilegedGrantSuiPermission,
                        'root' => l10n.phonePrivilegedGrantRoot,
                        'adb' => l10n.a11yRestoreGrantAdb,
                        _ => l10n.a11yRestoreGrant,
                      },
                      !idle
                          ? null
                          : path != 'setup'
                          ? () => _grant(path)
                          : rootLost
                          ? _prepareRoot
                          : _setUp,
                    ),
                    if (offerRoot) ...[
                      const SizedBox(height: 4),
                      TextButton(
                        key: const Key('a11y-restore-root'),
                        onPressed: idle ? _prepareRoot : null,
                        child: Text(l10n.phonePrivilegedRootPrepare),
                      ),
                    ],
                    ExpandReveal(
                      open: _message != null,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: Text(
                          _message ?? '',
                          textAlign: TextAlign.center,
                          style: text.bodySmall?.copyWith(color: colors.textTertiary),
                        ),
                      ),
                    ),
                  ],
                  if (keeper.command.isNotEmpty) ...[
                    const SizedBox(height: 24),
                    Text(l10n.a11yRestoreComputer, style: groupTitleStyle(context)),
                    const SizedBox(height: 8),
                    DecoratedBox(
                      decoration: ShapeDecoration(
                        color: colors.codeWellBg,
                        shape: RoundedSuperellipseBorder(
                          borderRadius: AppShape.radiusMd,
                          side: BorderSide(color: colors.codeWellBorder),
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 4, 12),
                              child: SelectableText(
                                keeper.command,
                                style: AppType.monoSmall(color: colors.codeWellFg),
                              ),
                            ),
                          ),
                          IconButton(
                            key: const Key('a11y-restore-copy'),
                            tooltip: l10n.a11yRestoreCopy,
                            icon: const Icon(AppIcons.copy, size: 20),
                            onPressed: () async {
                              await Clipboard.setData(ClipboardData(text: keeper.command));
                              if (context.mounted) showBriefNotice(context, l10n.a11yRestoreCopied);
                            },
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

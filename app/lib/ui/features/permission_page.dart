// 设置 › 权限: the native mirror of the official permission surfaces
// (`dsh-client-ui-permission-presets`) — the current session's preset (the
// `/permission` popup) and the default for new sessions, where 完全权限 on
// this phone is the app's own switch (it was 「自动执行命令」) — and what AI may
// do on the phone: its files, and how phone control confirms.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/platform.dart';
import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../runtime/runtime_state.dart';
import '../../state/android_features.dart';
import '../../state/connection_state.dart';
import '../../state/draft_store.dart';
import '../../state/engine_settings_state.dart' show describeSettingsError;
import '../../state/features_state.dart';
import '../../state/new_chat_modes.dart';
import '../../state/settings_state.dart';
import '../../state/system_actions_state.dart';
import '../../runtime/runtime_bridge.dart';
import '../../state/engine_control.dart';
import '../../state/hosts_state.dart';
import '../../state/phone_state.dart';
import '../common/ask_ai.dart';
import '../common/list_page_row.dart';
import '../common/risk_notice.dart';
import '../phone/phone_control_screen.dart' show PhoneConfirmModeText;
import '../settings/index/settings_pages.dart' show openSpot;
import '../settings/index/spots.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'feature_format.dart';
import 'feature_widgets.dart';

/// Writes [value] as the preset new conversations start with (the risk
/// notice, if any, was shown already). On the phone outside safe mode full
/// access is the app's 「自动执行命令」 switch; any other default turns it
/// off. Null when it worked, else the toast to show.
Future<String?> writePermissionDefault(WidgetRef ref, DshClient client, String value, int revision) async {
  final localNormal =
      !isDesktop &&
      ref.read(activeConnectionProvider).value?.isLocal == true &&
      !ref.read(localRuntimeProvider).status.inSafeMode;
  final settings = ref.read(settingsProvider.notifier);
  try {
    if (localNormal && value == 'danger-full-access') {
      await settings.setAutoApproveCommands(true);
    } else {
      await client.setSetting('permission', ['defaultPreset'], value, expectedRevision: revision);
      if (localNormal) await settings.setAutoApproveCommands(false);
    }
    return null;
  } catch (e) {
    debugPrint('Permission default failed: $e');
    return describeSettingsError(e);
  }
}

/// Full access and auto review skip confirmations: they ask first, like the
/// official picker.
Future<bool> confirmPermission(BuildContext context, String value) => switch (value) {
  'danger-full-access' => confirmRisk(context, RiskNotices.fullAccess),
  'auto' => confirmRisk(context, RiskNotices.autoReview),
  _ => Future.value(true),
};

/// A manual change supersedes only the permission still owed at the time of
/// the pick. Keep it through cancellation or rejection, even for full access.
Future<({DshClient client, VoidCallback? onApplied})?> confirmPermissionWrite(
  WidgetRef ref,
  String value,
  String? Function() currentSession, {
  bool asDefault = false,
  String? selected,
}) async {
  final context = ref.context;
  final owner = ref.read(chatDraftOwnerProvider);
  final sessionId = currentSession();
  DshClient? liveClient() {
    final active = ref.read(activeConnectionProvider);
    // An edited SSH or direct endpoint may still expose the old connection while loading.
    if ((owner.host.kind == HostKind.ssh || owner.host.kind == HostKind.direct) &&
        (active.isLoading || active.hasError)) {
      return null;
    }
    return active.value?.client;
  }

  final client = liveClient();
  if (client == null) return null;
  bool current() =>
      currentSession() == sessionId && ref.read(chatDraftOwnerProvider) == owner && identical(liveClient(), client);
  VoidCallback? onApplied;
  if (!asDefault && sessionId != null) {
    final setups = ref.read(owedSetupsProvider.notifier);
    await setups.ready;
    if (!context.mounted || !current()) return null;
    if (setups.of(owner, sessionId)?.permission case final previous?) {
      onApplied = () => setups.settled(owner, sessionId, permission: previous);
    } else if (value == selected) {
      // Reaffirming the active value is useful only to replace a failed pick.
      return null;
    }
  }
  if (!await confirmPermission(context, value) || !context.mounted || !current()) return null;
  return (client: client, onApplied: onApplied);
}

class PermissionPage extends ConsumerStatefulWidget {
  const PermissionPage({super.key, this.sessionId});

  /// The conversation whose preset the first group switches; null shows
  /// only the default for new conversations.
  final String? sessionId;

  @override
  ConsumerState<PermissionPage> createState() => _PermissionPageState();
}

class _PermissionPageState extends ConsumerState<PermissionPage> {
  bool _busy = false;

  void _toast(String text) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));

  Future<void> _setCurrent(String value) async {
    final sessionId = widget.sessionId;
    if (sessionId == null || _busy) return;
    final pick = await confirmPermissionWrite(ref, value, () => widget.sessionId);
    if (pick == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final result = await pick.client.setPermissionPreset(sessionId, value);
      if (result.success) {
        pick.onApplied?.call();
      } else if (mounted) {
        _toast(context.l10n.featuresSwitchFailed);
      }
    } catch (e) {
      if (mounted) _toast(featureErrorText(context.l10n.featuresSwitchFailed, e));
    } finally {
      if (mounted) {
        ref.invalidate(permissionStateProvider(sessionId));
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _setDefault(String value, int? revision) async {
    final state = ref.read(permissionStateProvider(widget.sessionId)).value;
    final allowed = state?.defaultOptions ?? state?.options.where((o) => o.value != 'auto');
    if (_busy || revision == null || allowed?.any((o) => o.value == value) != true) return;
    final pick = await confirmPermissionWrite(ref, value, () => widget.sessionId, asDefault: true);
    if (pick == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final problem = await writePermissionDefault(ref, pick.client, value, revision);
      if (problem != null && mounted) _toast(problem);
    } finally {
      if (mounted) {
        ref.invalidate(permissionStateProvider(widget.sessionId));
        setState(() => _busy = false);
      }
    }
  }

  /// 访问手机文件: what AI may touch first, then the system's own grant; the
  /// engine restarts so its mounts follow.
  Future<void> _onPhoneFiles(bool next) async {
    final l10n = context.l10n;
    final notifier = ref.read(settingsProvider.notifier);
    if (next) {
      final ok = await confirmRisk(context, RiskNotices.phoneFiles);
      if (!ok || !mounted) return;
      final bridge = ref.read(runtimeBridgeProvider);
      var access = await bridge.requestStorage();
      if (!access.granted && access.permission && !access.legacy) {
        // Device ignores legacy storage: fall back to the "All files access" page.
        await bridge.openAllFilesAccess();
        access = await bridge.storageStatus();
      }
      if (!access.granted) {
        if (mounted) _toast(l10n.hubSettingsStorageDenied);
        return;
      }
    }
    await notifier.setPhoneStorage(next);
    // Binds are fixed at launch: restart a running engine so the change applies.
    if (!isDesktop && ref.read(localRuntimeProvider).status.phase == RuntimePhase.running && mounted) {
      unawaited(EngineControl.restart(ProviderScope.containerOf(context, listen: false)));
    }
  }

  Future<void> _resetDefault(int revision) async {
    final client = ref.read(activeConnectionProvider).value?.client;
    if (client == null || _busy) return;
    setState(() => _busy = true);
    try {
      await client.mutateSettings('permission', const [
        SettingsOp.unset(['defaultPreset']),
      ], expectedRevision: revision);
    } catch (error) {
      if (mounted) _toast(describeSettingsError(error));
    } finally {
      if (mounted) {
        ref.invalidate(permissionStateProvider(widget.sessionId));
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final connection = ref.watch(activeConnectionProvider).value;
    final connected = connection != null && connection.hasDsh;
    final state = connected
        ? ref.watch(permissionStateProvider(widget.sessionId))
        : const AsyncLoading<PermissionState>();
    final value = connected ? state.value : null;
    final autoApprove = ref.watch(settingsProvider.select((s) => s.autoApproveCommands));
    final isLocal = !isDesktop && (connection?.isLocal ?? false);
    // 「自动执行命令」 opens every new conversation on the phone with full access.
    final forced = isLocal && autoApprove && !ref.watch(localRuntimeProvider.select((s) => s.status.inSafeMode));

    List<Widget> options(List<PermissionOption> choices, String? selected, ValueChanged<String>? onPick) => [
      for (final o in choices)
        _PresetTile(
          title: permissionName(o.value, o.name),
          subtitle: permissionHint(o.value, o.description),
          selected: o.value == selected,
          onTap: _busy || onPick == null ? null : () => onPick(o.value),
        ),
    ];

    final phoneFiles = ref.watch(settingsProvider.select((s) => s.phoneStorage));
    final android = !isDesktop && ref.watch(androidSystemFeaturesProvider);
    final confirm = android ? ref.watch(phoneProvider.select((s) => s.policies?.confirmMode)) : null;
    final phone = ListPageCard(
      title: l10n.hubPermissionPhone,
      children: [
        // The phone's storage is this phone's engine's to mount.
        if (ref.watch(activeHostProvider).isLocal)
          MergeSemantics(
            child: ListPageRow(
              spot: Spots.phoneFiles,
              subtitle: l10n.hubSettingsPhoneFilesHint,
              onTap: () {
                Feel.toggle(!phoneFiles);
                unawaited(_onPhoneFiles(!phoneFiles));
              },
              trailing: Switch.adaptive(value: phoneFiles, onChanged: feelToggle((v) => unawaited(_onPhoneFiles(v)))),
            ),
          ),
        // The control itself stays on 手机操控: this opens it at that row.
        ListPageRow(
          spot: Spots.permissionPhoneConfirm,
          value: confirm?.label,
          onTap: () => unawaited(openSpot(context, Spots.phoneConfirm)),
        ),
      ],
    );

    return AppPage.list(
      title: l10n.featuresPermissions,
      subtitle: Text(l10n.featuresPermissionsSubtitle),
      actions: const [AskAiButton(AskAiTopic.fullAccess)],
      children: [
        if (!connected)
          const FeatureOffline()
        else if (value == null && state.hasError)
          FeatureMessage.error(
            title: l10n.featuresPermissionsReadFailed,
            error: state.error!,
            onRetry: () => ref.invalidate(permissionStateProvider(widget.sessionId)),
          )
        else if (value == null)
          const FeatureLoading()
        else ...[
          if (widget.sessionId != null && !value.invalidDefault) ...[
            ListPageCard(
              title: l10n.featuresCurrentChat,
              spot: Spots.permissionCurrent,
              children: options(value.options, value.current, (v) => unawaited(_setCurrent(v))),
            ),
            if (value.current == 'custom') FeatureNote(l10n.featuresPermissionCustomHint),
            const SizedBox(height: 24),
          ],
          if (value.invalidDefault)
            FeatureMessage(
              icon: AppIcons.permissions,
              title: l10n.featuresPermissionResetHint,
              action: switch (value.defaultRevision) {
                final revision? => (l10n.featuresPermissionResetDefault, () => unawaited(_resetDefault(revision))),
                null => null,
              },
            )
          else
            ListPageCard(
              title: l10n.featuresNewChatDefault,
              spot: Spots.permissionDefault,
              children: options(
                value.defaultOptions ?? value.options.where((o) => o.value != 'auto').toList(),
                forced ? 'danger-full-access' : value.hostDefault,
                value.defaultRevision == null ? null : (v) => unawaited(_setDefault(v, value.defaultRevision)),
              ),
            ),
        ],
        if (android) ...[
          const SizedBox(height: 24),
          phone,
        ] else if (!isDesktop && ref.watch(systemActionsProvider.select((s) => s.enabled)))
          FeatureNote(l10n.systemActionsPermissionNote),
      ],
    );
  }
}

class _PresetTile extends StatelessWidget {
  const _PresetTile({required this.title, required this.selected, required this.onTap, this.subtitle});

  final String title;
  final String? subtitle;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      child: ListPageRow(
        title: title,
        subtitle: subtitle,
        subtitleMaxLines: 2,
        onTap: onTap,
        trailing: AnimatedSwitcher(
          duration: AppMotion.of(context, AppMotion.quick),
          child: selected
              ? Icon(AppIcons.selected, key: const ValueKey(true), size: 22, color: scheme.primary)
              : const SizedBox.square(dimension: 22, key: ValueKey(false)),
        ),
      ),
    );
  }
}

import 'dart:io' show InternetAddress;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../runtime/runtime_bridge.dart';
import '../../runtime/runtime_state.dart';
import '../common/brief_notice.dart';
import '../phone/trace/phone_trace_page.dart';
import '../workspace/text_prompt.dart';
import 'settings_widgets.dart';

String tawcFailureHint(L10n l10n, RuntimeStatus status, {bool brief = false}) {
  final hint = brief ? l10n.phoneTawcLaunchFailed : l10n.phoneTawcFailedHint;
  final code = status.tawcFallbackExitCode;
  return code == null ? hint : '$hint · ${l10n.phoneLaunchExited('$code')}';
}

/// Direct launch (off by default) and tawcroot launch (on by default), at most one on; a
/// change applies only after a deliberate engine stop/start.
class DirectEngineSettings extends ConsumerStatefulWidget {
  const DirectEngineSettings({super.key});

  @override
  ConsumerState<DirectEngineSettings> createState() => _DirectEngineSettingsState();
}

class _DirectEngineSettingsState extends ConsumerState<DirectEngineSettings> {
  bool _saving = false;

  @override
  Widget build(BuildContext context) {
    final runtime = ref.watch(localRuntimeProvider);
    final status = runtime.status;
    final l10n = context.l10n;
    final stopped = !status.phase.isBusy && status.phase != RuntimePhase.running;
    final enabled =
        runtime.loaded && stopped && !_saving && (status.directEngineAvailable || status.directEngineEnabled);
    // Safe mode launches compatibly by design: not a sign the runtime needs it.
    // After Direct failed to launch, native reports the switch off until the
    // user turns it on again (a new try).
    final fallback = status.directEngineFallbackReason;
    final directFailed = fallback == 'directFailed' || fallback == 'directSyscallFilter';
    // A tawcroot start's fallback is the tawcroot switch's to explain.
    final runtimeNeedsCompatible =
        !status.tawcEngineEnabled &&
        fallback != null &&
        fallback != 'safeRecovery' &&
        !directFailed &&
        !fallback.startsWith('tawcroot');
    final tawcFailed = fallback == 'tawcrootFailed';
    final tawcEnabled =
        runtime.loaded && stopped && !_saving && (status.tawcEngineAvailable || status.tawcEngineEnabled);
    final tawcHint = !status.tawcEngineAvailable
        ? l10n.phoneTawcUnavailable
        : tawcFailed && !status.tawcEngineEnabled
        ? tawcFailureHint(l10n, status)
        : status.tawcEngineEnabled && fallback != null && fallback != 'safeRecovery'
        ? l10n.phoneDirectCompatibleHint
        : !stopped
        ? l10n.phoneDirectStopFirst
        : status.inSafeMode
        ? l10n.phoneDirectSafeHint
        : l10n.phoneTawcHint;
    final hint = !status.directEngineAvailable
        ? l10n.phoneDirectNeedsRuntime
        : directFailed && !status.directEngineEnabled
        ? (fallback == 'directSyscallFilter' ? l10n.phoneDirectSyscallFilter : l10n.phoneDirectFailedHint)
        : runtimeNeedsCompatible
        ? l10n.phoneDirectCompatibleHint
        : !stopped
        ? l10n.phoneDirectStopFirst
        : status.inSafeMode
        ? l10n.phoneDirectSafeHint
        : l10n.phoneDirectHint;

    return SettingsSection(
      title: l10n.phoneDeveloperOptions,
      children: [
        SettingsTile(
          title: '${l10n.phoneControlTitle} · ${l10n.activityTraceTitle}',
          onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const PhoneTracePage())),
        ),
        // Only after a direct launch failed: a fallback already runs compatibly
        // and the switch's hint says so.
        if (status.directEngineEnabled && status.launchSelectedMode == 'direct' && status.launchFailureReason != null)
          SettingsTile(
            title: l10n.phoneReturnCompatible,
            subtitle: stopped ? null : l10n.phoneDirectStopFirst,
            onTap: enabled ? () => _change(false) : null,
          ),
        SettingsSwitchTile(
          title: l10n.phoneDirectEngine,
          subtitle: hint,
          value: status.directEngineEnabled,
          onChanged: enabled ? _change : null,
        ),
        SettingsSwitchTile(
          title: l10n.phoneTawcEngine,
          subtitle: tawcHint,
          value: status.tawcEngineEnabled,
          onChanged: tawcEnabled ? _changeTawc : null,
        ),
        if (status.guestDns case final servers? when !status.remoteOnly)
          SettingsTile(
            title: l10n.engineGuestDns,
            subtitle: servers.isEmpty ? l10n.engineGuestDnsAuto : servers.join(', '),
            onTap: runtime.loaded && !_saving ? () => _changeGuestDns(servers) : null,
          ),
        if (status.startupTimeoutMinutes case final minutes?)
          SettingsSegmentTile<int>(
            title: l10n.phoneStartupTimeout,
            subtitle: l10n.phoneStartupTimeoutHint,
            segments: [
              for (final option in const [3, 5, 10]) PillSegment(option, l10n.engineFieldMinutes('$option')),
            ],
            selected: minutes,
            onChanged: runtime.loaded && !_saving ? _changeTimeout : null,
          ),
      ],
    );
  }

  Future<void> _changeGuestDns(List<String> current) async {
    final l10n = context.l10n;
    List<Uint8List>? parse(String value) {
      if (value.isEmpty) return const [];
      final addresses = <InternetAddress>{};
      for (final part in value.split(RegExp(r'[\s,，]+')).where((s) => s.isNotEmpty)) {
        final ip = InternetAddress.tryParse(part);
        if (ip == null || part.contains('%')) return null;
        addresses.add(ip);
      }
      if (addresses.isEmpty || addresses.length > 3) return null;
      return [for (final ip in addresses) ip.rawAddress];
    }

    final text = await showTextPrompt(
      context,
      title: l10n.engineGuestDns,
      initial: current.join(', '),
      hint: l10n.engineGuestDnsAuto,
      caption: l10n.engineGuestDnsHelp,
      mono: true,
      keyboardType: TextInputType.url,
      validate: (value) => parse(value) == null ? l10n.engineGuestDnsInvalid : null,
    );
    if (text == null || !mounted) return;
    setState(() => _saving = true);
    try {
      await ref.read(runtimeBridgeProvider).setGuestDns(parse(text)!);
    } catch (_) {
      if (mounted) showBriefNotice(context, l10n.commonSaveFailedRetry);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _changeTimeout(int minutes) async {
    setState(() => _saving = true);
    try {
      await ref.read(runtimeBridgeProvider).setStartupTimeoutMinutes(minutes);
    } catch (_) {
      if (mounted) showBriefNotice(context, context.l10n.commonSaveFailedRetry);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _changeTawc(bool value) async {
    setState(() => _saving = true);
    try {
      await ref.read(runtimeBridgeProvider).setTawcEngine(value);
    } catch (_) {
      if (mounted) showBriefNotice(context, context.l10n.phoneDirectChangeFailed);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _change(bool value) async {
    setState(() => _saving = true);
    try {
      await ref.read(runtimeBridgeProvider).setDirectEngine(value);
    } catch (_) {
      if (mounted) showBriefNotice(context, context.l10n.phoneDirectChangeFailed);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
}

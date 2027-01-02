// 宠物设置's 「App 外显示」 group (docs/design/pets.md §2.7, §6.4, §8): the
// switch, 有事时显示 / 一直显示, 闲着时变淡, 「未授权」 with a way back to the permission,
// 悬浮窗里显示 (the pixel pet or the companion from her room) with its 取景,
// the restricted-settings guide on Android 13+, and 今天不再显示. Mounted by
// `PetSettingsPage`.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../companion/companion_float.dart';
import '../../companion/companion_state.dart';
import '../../l10n/l10n.dart';
import '../../pets/overlay_channel.dart';
import '../../pets/pet_prefs.dart';
import '../common/expand_reveal.dart';
import '../common/risk_notice.dart';
import '../phone/restricted_settings_guide.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_icons.dart';
import 'pet_app_shortcuts.dart';

/// 「App 外显示」. Nothing without the native side (tests, desktop).
class PetOverlaySettingsSection extends ConsumerStatefulWidget {
  const PetOverlaySettingsSection({super.key});

  @override
  ConsumerState<PetOverlaySettingsSection> createState() => _PetOverlaySettingsSectionState();
}

class _PetOverlaySettingsSectionState extends ConsumerState<PetOverlaySettingsSection> {
  late final AppLifecycleListener _lifecycle;
  int? _previewOpacity;

  static int _percent(double value) => 5 + (value * 95).round();

  @override
  void initState() {
    super.initState();
    // Back from system settings: check for real (the switch there may lie).
    _lifecycle = AppLifecycleListener(onResume: () => unawaited(ref.read(petOverlayProvider.notifier).refresh()));
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  /// On; a permission still to grant is said first, then system settings.
  Future<void> _turnOn(PetOverlayStatus s) async {
    if (!s.permission.usable && !await confirmRisk(context, RiskNotices.petOverlay)) return;
    if (!mounted) return;
    await ref.read(petOverlayProvider.notifier).turnOn();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final s = ref.watch(petOverlayProvider);
    if (!s.native) return const SizedBox.shrink();
    final overlay = ref.read(petOverlayProvider.notifier);
    final savedOpacity = ref.watch(petPrefsProvider.select((p) => p.overlayOpacity));
    final opacity = _previewOpacity ?? savedOpacity;
    final on = s.working;
    final refused = s.refused || (s.enabled && !s.permission.usable);
    // Sideloaded on Android 13+: the system switch may be greyed out until
    // 「允许受限制的设置」. Offered once a trip there came back empty.
    final restricted = s.refused && s.sdk >= 33 && s.permission != PetOverlayPermission.blocked;
    return SettingsSection(
      children: [
        SettingsSwitchTile(
          spot: Spots.petOutsideApp,
          subtitle: refused ? l10n.botsPetNotAuthorized : null,
          value: on,
          onChanged: (v) => unawaited(v ? _turnOn(s) : overlay.turnOff()),
        ),
        ExpandReveal(
          open: on,
          child: SettingsSegmentTile<bool>(
            spot: Spots.petDisplayWhen,
            segments: [PillSegment(false, l10n.botsPetWhenActive), PillSegment(true, l10n.botsPetAlways)],
            selected: s.alwaysShow,
            onChanged: (v) => unawaited(overlay.setAlwaysShow(v)),
          ),
        ),
        // The iOS picture-in-picture pet has no dimming of its own.
        if (!s.ios)
          ExpandReveal(
            open: on,
            child: SettingsSwitchTile(
              spot: Spots.petOverlayFade,
              subtitle: l10n.botsPetFadeIdleHint,
              value: ref.watch(petPrefsProvider.select((p) => p.fade)),
              onChanged: (v) => unawaited(ref.read(petPrefsProvider.notifier).setFade(v)),
            ),
          ),
        if (on) const _OverlayRendererTile(),
        if (on) const _OverlayFramingTile(),
        if (on && !s.ios)
          Row(
            children: [
              Expanded(
                child: SettingsSliderTile(
                  title: l10n.botsPetOverlayOpacity,
                  value: (opacity - 5) / 95,
                  steps: 19,
                  label: (v) => SettingsSliderTile.percent(_percent(v) / 100),
                  onChanged: (v) => setState(() => _previewOpacity = _percent(v)),
                  onChangeEnd: (v) {
                    unawaited(ref.read(petPrefsProvider.notifier).setOverlayOpacity(_percent(v)));
                    setState(() => _previewOpacity = null);
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 16),
                child: Opacity(
                  key: const ValueKey('pet-opacity-preview'),
                  opacity: opacity / 100,
                  child: Icon(AppIcons.pet, size: 36, color: Theme.of(context).colorScheme.primary),
                ),
              ),
            ],
          ),
        if (on && !s.ios)
          SettingsSwitchTile(
            spot: Spots.petScreenshotHere,
            subtitle: l10n.botsPetScreenshotHereHint,
            value: ref.watch(petPrefsProvider.select((p) => p.screenshotHere)),
            onChanged: (v) => unawaited(ref.read(petPrefsProvider.notifier).setScreenshotHere(v)),
          ),
        if (on && !s.ios && ref.watch(petPrefsProvider.select((p) => p.overlayRenderer)) == PetOverlayRenderer.pixel)
          SettingsSwitchTile(
            title: l10n.botsPetAnimateIdle,
            subtitle: l10n.botsPetAnimateIdleHint,
            value: ref.watch(petPrefsProvider.select((p) => p.animateIdle)),
            onChanged: (v) => unawaited(ref.read(petPrefsProvider.notifier).setAnimateIdle(v)),
          ),
        if (restricted)
          SettingsTile(
            title: l10n.botsPetSwitchDisabled,
            value: Text(l10n.botsPetRestrictedSettings),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const RestrictedSettingsGuidePage(target: RestrictedTarget.overlay),
              ),
            ),
          ),
        if (on && s.snoozed)
          SettingsTile(
            title: l10n.botsPetHiddenToday,
            value: Text(l10n.botsPetRestore),
            chevron: false,
            onTap: () => unawaited(overlay.unsnooze()),
          ),
        if (on && !s.ios) ...[
          if (ref.watch(petPrefsProvider.select((p) => p.overlayRenderer)) == PetOverlayRenderer.pixel)
            SettingsSwitchTile(
              spot: Spots.petTapAsk,
              subtitle: l10n.botsPetTapAskHint,
              value: s.tapAsk,
              onChanged: (v) => unawaited(overlay.setTapAsk(v)),
            ),
          const PetAppShortcutsTile(),
          SettingsSwitchTile(
            spot: Spots.petAutoTuck,
            subtitle: l10n.botsPetAutoTuckHint,
            value: ref.watch(petPrefsProvider.select((p) => p.autoTuck)),
            onChanged: (v) => unawaited(ref.read(petPrefsProvider.notifier).setAutoTuck(v)),
          ),
        ],
      ],
    );
  }
}

/// 「悬浮窗里显示」: the pixel pet, or the companion from her room
/// (docs/design/companion.md). She can't be picked while her pack
/// is missing or broken, and the row says why; a choice already made can
/// always be taken back.
class _OverlayRendererTile extends ConsumerWidget {
  const _OverlayRendererTile();

  /// [CompanionPackStore.unavailableReason] and the float session's own
  /// codes, in the three things a person can do about them.
  static String _why(L10n l10n, String reason) => switch (reason) {
    'companion_runtime_missing' => l10n.botsPetOverlayNoPack,
    'companion_runtime_incomplete' ||
    'companion_runtime_mismatch' ||
    'companion_missing_index' ||
    'companion_bad_index' ||
    'companion_no_model' ||
    'companion_missing_model' ||
    'companion_bad_model' ||
    'companion_bad_moc' ||
    'companion_moc_version' ||
    'companion_bad_reference' ||
    'companion_missing_reference' ||
    'companion_missing_texture' ||
    'companion_missing_file' ||
    'companion_bad_json' ||
    'companion_unsafe_path' ||
    'companion_too_large' ||
    'companion_changed' => l10n.botsPetOverlayPackBroken,
    _ => l10n.botsPetOverlayUnavailable,
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The iOS PiP source renders pixel frames. It has no native WebView
    // configureCompanion endpoint, so offering this choice would only fail.
    if (ref.watch(petOverlayProvider.select((s) => s.ios))) return const SizedBox.shrink();
    final l10n = context.l10n;
    final availability = ref.watch(companionFloatAvailabilityProvider);
    final running = ref.watch(companionFloatProvider);
    final (fallback, problem) = ref.watch(petOverlayProvider.select((s) => (s.companionFallback, s.companionProblem)));
    final name = ref.watch(companionNameProvider);
    final selected = ref.watch(petPrefsProvider.select((p) => p.overlayRenderer)) == PetOverlayRenderer.companion;
    final available = availability is AsyncData<String?> && availability.value == null;
    final packProblem = availability.hasError ? 'companion_storage' : availability.asData?.value;
    final reason = selected ? packProblem ?? running.problem : running.problem ?? packProblem;
    final failed = selected && reason == null && fallback;
    final retryHint = switch (reason) {
      'companion_storage' => l10n.botsPetOverlayStorageFailed,
      'companion_server_failed' => l10n.botsPetOverlayPageFailed,
      'companion_channel_failed' => l10n.botsPetOverlayChannelFailed,
      _ => null,
    };
    final String? subtitle;
    if (selected && (availability.isLoading || running.loading)) {
      subtitle = l10n.botsPetOverlayLoading;
    } else if (reason != null) {
      subtitle = retryHint ?? _why(l10n, reason);
    } else if (selected && problem == 'companion_power_save') {
      subtitle = l10n.botsPetOverlayPowerSave;
    } else if (failed) {
      subtitle = switch (problem) {
        'companion_start_timeout' => l10n.botsPetOverlayTimeout,
        'companion_context_lost' ||
        'companion_renderer_gone' ||
        'companion_render_failed' ||
        'companion_hardware_unavailable' => l10n.botsPetOverlayGraphics,
        _ => l10n.botsPetOverlayFallback,
      };
    } else {
      subtitle = selected ? l10n.botsPetOverlayCompanionHint : null;
    }
    final theme = Theme.of(context);
    return SettingsSegmentTile<PetOverlayRenderer>(
      spot: Spots.petOverlayShows,
      subtitle: subtitle,
      subtitleAction: (failed || retryHint != null) && !availability.isLoading && !running.loading
          ? TextButton(
              onPressed: () {
                if (!available) ref.invalidate(companionFloatAvailabilityProvider);
                if (failed || running.problem != null) {
                  unawaited(ref.read(companionFloatProvider.notifier).retry());
                }
              },
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 40),
                padding: EdgeInsets.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                foregroundColor: theme.colorScheme.primary,
                textStyle: theme.textTheme.bodySmall,
              ),
              child: Text(l10n.commonRetry),
            )
          : null,
      segments: [
        PillSegment(PetOverlayRenderer.pixel, l10n.botsPetOverlayPixel),
        PillSegment(
          PetOverlayRenderer.companion,
          name == null ? l10n.botsPetOverlayCompanion : l10n.botsPetOverlayCompanionNamed(name),
        ),
      ],
      selected: selected ? PetOverlayRenderer.companion : PetOverlayRenderer.pixel,
      onChanged: selected || available
          ? (value) => unawaited(ref.read(petPrefsProvider.notifier).setOverlayRenderer(value))
          : null,
    );
  }
}

/// 「取景」, while she is the one in the window.
class _OverlayFramingTile extends ConsumerWidget {
  const _OverlayFramingTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final prefs = ref.watch(petPrefsProvider);
    return ExpandReveal(
      open: prefs.overlayRenderer == PetOverlayRenderer.companion,
      child: SettingsSegmentTile<PetOverlayFraming>(
        spot: Spots.petOverlayFraming,
        subtitle: l10n.botsPetOverlayFramingHint,
        segments: [
          PillSegment(PetOverlayFraming.full, l10n.botsPetOverlayFramingFull),
          PillSegment(PetOverlayFraming.half, l10n.botsPetOverlayFramingHalf),
        ],
        selected: PetOverlayFraming.of(prefs),
        onChanged: (framing) =>
            unawaited(ref.read(petPrefsProvider.notifier).setOverlayFraming(zoom: framing.zoom, y: framing.y)),
      ),
    );
  }
}

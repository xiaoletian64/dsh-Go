import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/phone_state.dart';
import '../../common/brief_notice.dart';
import '../../phone/phone_disclosure_sheet.dart';
import 'notice_row.dart';

/// Mounted only for the current writable local chat. The request is a hint to
/// recheck native status, never permission to open Settings or repeat a tool.
class PhoneAccessibilityBanner extends ConsumerStatefulWidget {
  const PhoneAccessibilityBanner({super.key, required this.sessionId});

  final String sessionId;

  @override
  ConsumerState<PhoneAccessibilityBanner> createState() => _PhoneAccessibilityBannerState();
}

class _PhoneAccessibilityBannerState extends ConsumerState<PhoneAccessibilityBanner> {
  late final StreamSubscription<String> _requests;
  ProviderSubscription<PhoneStatus>? _status;
  AppLifecycleListener? _lifecycle;
  PhoneA11yStatus? _needed;

  @override
  void initState() {
    super.initState();
    _requests = ref.read(phoneChannelProvider).accessibilityRequests.listen((sessionId) {
      if (sessionId != widget.sessionId) return;
      // The first subscription starts its own status read. Later requests must
      // get a fresh reply, even if a stale cached status appears connected.
      _status ??= ref.listenManual(phoneProvider.select((s) => s.status), (_, status) {
        if (!status.ready || !status.enabled || status.a11y.ok) {
          _hide();
          return;
        }
        _lifecycle ??= AppLifecycleListener(onResume: _refresh);
        setState(() => _needed = status.a11y);
      });
      if (ref.read(phoneProvider).loaded) _refresh();
    }, onError: (_) {});
  }

  void _refresh() => unawaited(ref.read(phoneProvider.notifier).refreshStatus());

  void _hide() {
    _status?.close();
    _status = null;
    _lifecycle?.dispose();
    _lifecycle = null;
    setState(() => _needed = null);
  }

  @override
  void dispose() {
    unawaited(_requests.cancel());
    _lifecycle?.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (!ref.read(phoneProvider).disclosureAccepted) {
      if (!await showPhoneDisclosure(context) || !mounted) return;
      await ref.read(phoneProvider.notifier).acceptDisclosure();
    }
    if (!mounted || _needed == null) return;
    final ok = await ref.read(phoneProvider.notifier).openAccessibilitySettings();
    if (!ok && mounted) showBriefNotice(context, context.l10n.phoneOpenAccessibilityFailed);
  }

  @override
  Widget build(BuildContext context) {
    final a11y = _needed;
    if (a11y == null) return const SizedBox.shrink();
    final l10n = context.l10n;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: ErrorBanner(
        info: true,
        message: a11y.enabled ? l10n.phoneControlAccessibilityReconnect : l10n.phoneChatAccessibilityNeeded,
        action: (label: l10n.accessOpenA11y, onPressed: _open),
        onDismiss: () {
          unawaited(_requests.cancel());
          _hide();
        },
      ),
    );
  }
}

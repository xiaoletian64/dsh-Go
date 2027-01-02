import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../phone/phone_channel.dart';
import '../common/app_dialog.dart';
import '../common/confirm_dialog.dart';

const phoneBackgroundGuideSeenKey = 'phone_background_guide_seen_v1';

/// Advice for the phone-control feature; opens only the standard App info
/// entry when chosen. Vendor menu names vary, so no private Intent is assumed.
Future<bool> showPhoneBackgroundGuide(BuildContext context, PhoneDevice device) async {
  final manufacturer = device.manufacturer?.toLowerCase() ?? '';
  final vendorHint = ['vivo', 'iqoo', 'xiaomi', 'redmi'].any(manufacturer.contains);
  final l10n = context.l10n;
  final open = await showAppDialog<bool>(
    context: context,
    builder: (_) => ConfirmDialog(
      key: const Key('phone-background-guide'),
      title: l10n.phoneBackgroundGuideTitle,
      body: [l10n.phoneBackgroundGuideBody, if (vendorHint) l10n.phoneBackgroundOemHint].join('\n\n'),
      cancel: l10n.phoneBackgroundGotIt,
      action: l10n.phoneBackgroundOpenSettings,
    ),
  );
  return open == true;
}

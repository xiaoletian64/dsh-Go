import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../l10n/l10n.dart';
import '../common/confirm_dialog.dart';

const marketDisclaimerAcceptedKey = 'plugin_market_disclaimer_accepted_v1';

final marketDisclaimerProvider = AsyncNotifierProvider<MarketDisclaimer, bool>(MarketDisclaimer.new);

class MarketDisclaimer extends AsyncNotifier<bool> {
  Future<bool>? _pending;
  SharedPreferences? _prefs;

  @override
  Future<bool> build() async {
    try {
      _prefs = await SharedPreferences.getInstance();
      return _prefs?.getBool(marketDisclaimerAcceptedKey) == true;
    } on Exception {
      debugPrint('Could not load the plugin market disclaimer preference.');
      return false;
    }
  }

  Future<bool> confirm(BuildContext context) => _pending ??= _confirm(context).whenComplete(() => _pending = null);

  Future<bool> _confirm(BuildContext context) async {
    final alreadyAccepted = await future;
    if (!context.mounted) return false;
    if (alreadyAccepted) return true;

    final l10n = context.l10n;
    final accepted = await showConfirm(
      context,
      title: l10n.marketDisclaimerTitle,
      body: l10n.marketDisclaimerBody,
      action: l10n.marketDisclaimerAccept,
      cancel: l10n.marketDisclaimerLeave,
    );
    if (!accepted) return false;
    // A storage failure may require acknowledgement again, but does not invalidate this one.
    final prefs = _prefs;
    try {
      if (prefs != null && !await prefs.setBool(marketDisclaimerAcceptedKey, true)) {
        debugPrint('Could not save the plugin market disclaimer acknowledgement.');
      }
    } on Exception {
      debugPrint('Could not save the plugin market disclaimer acknowledgement.');
    }
    if (ref.mounted) state = const AsyncData(true);
    return true;
  }
}

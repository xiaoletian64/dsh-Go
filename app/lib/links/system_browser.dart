import 'package:url_launcher/url_launcher.dart';

import '../app_platform.dart';
import '../desktop/platform.dart';

/// For validated links only. Prefer a system browser tab so Back goes
/// straight to the chat. HarmonyOS's in-app mode shows a developer toast.
Future<bool> openBrowserLink(Uri url) async {
  final web = url.isScheme('https') || url.isScheme('http');
  final modes = web && !isDesktop && appOperatingSystem != 'ohos'
      ? const [LaunchMode.inAppBrowserView, LaunchMode.externalApplication]
      : const [LaunchMode.externalApplication];
  for (final mode in modes) {
    try {
      if (await launchUrl(url, mode: mode)) return true;
    } on Object {
      // A device without a browser tab provider can still open the link.
    }
  }
  return false;
}

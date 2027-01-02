// ignore_for_file: depend_on_referenced_packages

import 'package:dsh_app/app_platform.dart';
import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/links/system_browser.dart';
import 'package:dsh_app/ui/chat/render/markdown_body.dart';
import 'package:dsh_app/ui/plugins/native/native_taps.dart' show openConfirmedLink;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../chat/support/harness.dart';

class _Launcher extends UrlLauncherPlatform {
  @override
  Null get linkDelegate => null;

  final calls = <(String, PreferredLaunchMode)>[];
  bool failTab = false;
  bool noBrowser = false;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    calls.add((url, options.mode));
    if (options.mode == PreferredLaunchMode.inAppBrowserView && failTab) throw UnsupportedError('unavailable');
    return !noBrowser;
  }
}

void main() {
  final link = Uri.parse('https://example.org/a?q=1#section');
  const tab = PreferredLaunchMode.inAppBrowserView;
  const external = PreferredLaunchMode.externalApplication;
  late _Launcher launcher;

  setUp(() {
    final previous = UrlLauncherPlatform.instance;
    final desktop = debugDesktop;
    addTearDown(() {
      debugDesktop = desktop;
      UrlLauncherPlatform.instance = previous;
    });
    UrlLauncherPlatform.instance = launcher = _Launcher();
    debugDesktop = false;
  });

  test('mobile keeps web links near the chat, with HarmonyOS going directly to the browser', () async {
    expect(await openBrowserLink(link), isTrue);
    expect(launcher.calls, [(link.toString(), appOperatingSystem == 'ohos' ? external : tab)]);
  });

  test('a failed mobile tab falls back once with the full original URL', () async {
    launcher.failTab = true;
    expect(await openBrowserLink(link), isTrue);
    expect(launcher.calls, [if (appOperatingSystem != 'ohos') (link.toString(), tab), (link.toString(), external)]);
    launcher.noBrowser = true;
    expect(await openBrowserLink(link), isFalse);
  });

  test('mail and desktop URLs keep using their external handlers', () async {
    final mail = Uri.parse('mailto:someone@example.org');
    expect(await openBrowserLink(mail), isTrue);
    debugDesktop = true;
    expect(await openBrowserLink(link), isTrue);
    expect(launcher.calls, [(mail.toString(), external), (link.toString(), external)]);
  });

  testWidgets('confirm a bare domain in chat or a plugin URL without changing the plugin browser contract', (
    tester,
  ) async {
    await tester.pumpWidget(
      testApp(const Scaffold(body: MarkdownBody(text: '[Site](example.org)', selectable: false))),
    );
    final text = find.byType(GptMarkdown);
    tester.widget<GptMarkdown>(text).onLinkTap!('example.org', '');
    await tester.pumpAndSettle();
    expect(launcher.calls, isEmpty);
    await tester.tap(find.byType(FilledButton).last);
    await tester.pumpAndSettle();
    expect(launcher.calls, [('https://example.org', appOperatingSystem == 'ohos' ? external : tab)]);

    final opened = openConfirmedLink(tester.element(text), link);
    await tester.pumpAndSettle();
    expect(launcher.calls, hasLength(1));
    await tester.tap(find.byType(FilledButton).last);
    await tester.pumpAndSettle();
    await opened;
    expect(launcher.calls.last, (link.toString(), external));
  });
}

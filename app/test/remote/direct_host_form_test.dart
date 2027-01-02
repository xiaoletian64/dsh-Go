import 'dart:convert';

import 'package:dsh_app/remote/direct/direct_host.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/direct_hosts_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/remote/direct_host_form.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';

void main() {
  testWidgets('paste separates the launch token from the address and never starts the connection', (tester) async {
    usePhoneSurface(tester);
    tester.view.physicalSize = const Size(640, 1160);
    SharedPreferences.setMockInitialValues({});
    final store = MemorySecretStore();
    final messenger = tester.binding.defaultBinaryMessenger;
    var clipboard = 'http://example.test/?token=reject';
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': clipboard};
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        overrides: [secretStoreProvider.overrideWithValue(store)],
        home: const DirectHostFormPage(),
      ),
    );
    await tester.pumpAndSettle();
    final address = find.byKey(const ValueKey('direct-address'));
    final token = find.byKey(const ValueKey('direct-token'));
    final paste = find.byTooltip('粘贴启动链接');
    await tester.tap(paste);
    await tester.pumpAndSettle();
    expect(find.textContaining('填 HTTPS 地址'), findsOneWidget);
    expect(tester.widget<TextField>(address).controller!.text, isEmpty);
    expect(tester.widget<TextField>(token).controller!.text, isEmpty);
    clipboard = 'dsh web: https://example.test:3443/web/?token=demo%2Bsession';
    await tester.tap(paste);
    await tester.pumpAndSettle();
    expect(find.textContaining('填 HTTPS 地址'), findsNothing);
    expect(tester.widget<TextField>(address).controller!.text, 'https://example.test:3443/web');
    final credential = tester.widget<TextField>(token);
    expect(credential.obscureText, isTrue);
    expect(credential.enableSuggestions, isFalse);
    expect(credential.controller!.text, 'demo+session');
    expect(store.values, isEmpty);
    expect((await SharedPreferences.getInstance()).containsKey(DirectHosts.prefsKey), isFalse);
    await Scrollable.ensureVisible(tester.element(find.text('登录并连接')), alignment: 0.5);
    await tester.pumpAndSettle();
    expect(find.text('登录并连接').hitTestable(), findsOneWidget);
    await tester.enterText(address, 'https://example.test:3443/web/');
    expect(credential.controller!.text, 'demo+session');
    await tester.enterText(address, 'https://example.test:3443/other');
    await tester.pump();
    expect(credential.controller!.text, isEmpty, reason: 'automatic credentials belong to one mount');
    await tester.enterText(token, 'manual');
    await tester.enterText(address, 'https://second.test');
    expect(credential.controller!.text, 'manual');
  });

  testWidgets('editing a server never redisplays its session and removing it requires confirmation', (tester) async {
    usePhoneSurface(tester);
    final existing = DirectHost.create('Lab', Uri.parse('https://example.test/dsh'));
    final store = MemorySecretStore();
    SharedPreferences.setMockInitialValues({
      DirectHosts.prefsKey: [jsonEncode(existing)],
    });
    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.dark,
        overrides: [secretStoreProvider.overrideWithValue(store)],
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () =>
                  Navigator.of(context)
                      .push<DirectHost>(MaterialPageRoute(builder: (_) => DirectHostFormPage(existing: existing))),
              child: const Text('Open host'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open host'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byKey(const ValueKey('direct-address'))).readOnly, isTrue);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('direct-token'))).controller!.text, isEmpty);
    expect(find.byTooltip('粘贴启动链接'), findsNothing);
    final prefs = await SharedPreferences.getInstance();
    for (final action in ['取消', '删除']) {
      final remove = find.text('移除主机');
      await tester.ensureVisible(remove);
      await tester.pumpAndSettle();
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(prefs.getStringList(DirectHosts.prefsKey), hasLength(1));
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
    }
    expect(find.text('Open host'), findsOneWidget);
    expect(prefs.getStringList(DirectHosts.prefsKey), isEmpty);
  });
}

import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/device_hub_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/ui/remote/devices_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';
import '../plugins/support/fake_plugin_host.dart';

final _zh = lookupL10n(AppLocale.zhCN);

DeviceInfo _device({String kind = 'unknown', String? model, DeviceBrowserInfo? browser}) =>
    DeviceInfo(id: 'd', kind: kind, secure: true, states: const [], model: model, browser: browser);

class _Selected extends ActiveHostController {
  @override
  HostRef build() => const HostRef.ssh('fixture');
}

class _Host extends FakePluginCarrier {
  _Host({this.current = 'here', this.host = 'one', this.canLogout = true}) {
    handlers['deviceHub/list'] = (_) => {
      'hostId': host,
      'currentDeviceId': current,
      'pollIntervalMs': 30000,
      'devices': [
        for (final id in ['here', 'other'])
          if (id != signedOut) {'id': id, 'kind': 'phone', 'model': '$host-$id', 'secure': true, 'states': []},
      ],
    };
    handlers['deviceHub/requestLogout'] = (args) {
      signedOut = args['deviceId'] as String;
      return {'status': 'completed', 'deviceId': signedOut, 'issuers': []};
    };
  }

  final String host;
  final bool canLogout;
  String? current;
  String? signedOut;
  late final client = DshClient.withCarrier(this);
  List<Map<String, Object?>> get writes => argsOf('deviceHub/requestLogout');

  @override
  bool allowsEndpoint(String endpoint) => endpoint != 'deviceHub/requestLogout' || canLogout;
}

void main() {
  late _Host active;
  late ProviderContainer container;

  Future<void> open(WidgetTester tester, _Host host) async {
    usePhoneView(tester);
    active = host;
    addTearDown(host.client.close);
    await tester.pumpWidget(
      testApp(
        const DevicesPage(),
        overrides: [
          activeHostProvider.overrideWith(_Selected.new),
          hostNameProvider.overrideWith((ref, host) => 'fixture'),
          readListLiveConnectionProvider.overrideWith((ref) => fakeHost(active.client, kind: HostKind.ssh)),
        ],
      ),
    );
    await pumpFrames(tester);
    container = ProviderScope.containerOf(tester.element(find.byType(DevicesPage)));
  }

  Future<void> prompt(WidgetTester tester) async {
    await tester.tap(find.text(_zh.devicesSignOutShort));
    await pumpFrames(tester);
    expect(find.text(_zh.devicesSignOutTitle('one-other')), findsOneWidget);
  }

  Future<void> confirm(WidgetTester tester) async {
    await tester.tap(find.text(_zh.devicesSignOut));
    await pumpFrames(tester);
  }

  testWidgets('an unrecognized owner sees a read-only device list', (tester) async {
    await open(tester, _Host(current: null));
    expect(find.text('one-other'), findsOneWidget);
    expect(find.text(_zh.devicesSignOutShort), findsNothing);
    expect(find.text(_zh.devicesReadOnly), findsOneWidget);
    expect(active.writes, isEmpty);
  });

  testWidgets('a read-only tunnel can list devices without offering a blocked operation', (tester) async {
    await open(tester, _Host(canLogout: false));
    expect(find.text('one-other'), findsOneWidget);
    expect(find.text(_zh.devicesSignOutShort), findsNothing);
    expect(find.text(_zh.devicesSignOutBlocked), findsOneWidget);
    expect(active.writes, isEmpty);
  });

  testWidgets('cancelling leaves the device signed in', (tester) async {
    await open(tester, _Host());
    await prompt(tester);
    await tester.tap(find.text(_zh.commonCancel));
    await pumpFrames(tester);
    expect(active.writes, isEmpty);
    expect(find.text('one-other'), findsOneWidget);
  });

  testWidgets('a new mux generation retires confirmation even on the same client', (tester) async {
    await open(tester, _Host());
    await prompt(tester);
    await active.client.mux.ready();
    await pumpFrames(tester);
    await confirm(tester);
    expect(active.writes, isEmpty);
    expect(active.argsOf('deviceHub/list').length, greaterThan(1));
  });

  testWidgets('a recognized device can sign out only the other row, once', (tester) async {
    await open(tester, _Host());
    expect(find.text(_zh.devicesCurrentHint), findsOneWidget);
    expect(find.text(_zh.devicesSignOutShort), findsOneWidget);
    await prompt(tester);
    expect(active.writes, isEmpty);
    await confirm(tester);
    expect(active.writes, [
      {'deviceId': 'other'},
    ]);
    expect(find.text('one-here'), findsOneWidget);
    expect(find.text('one-other'), findsNothing);
  });

  for (final entry in {
    'device-hub/current-device': _zh.devicesCurrentHint,
    'device-hub/device-required': _zh.devicesReadOnly,
    'METHOD_NOT_ALLOWED': _zh.devicesSignOutBlocked,
    'other': _zh.devicesSignOutFailed,
  }.entries) {
    testWidgets('logout reports ${entry.key} without retrying or hiding the device', (tester) async {
      final host = _Host();
      host.handlers['deviceHub/requestLogout'] = (_) => throw DshRemoteException(entry.key, 'private detail');
      await open(tester, host);
      await prompt(tester);
      await confirm(tester);
      expect(find.descendant(of: find.byType(SnackBar), matching: find.text(entry.value)), findsOneWidget);
      expect(find.textContaining('private detail'), findsNothing);
      expect(host.writes, hasLength(1));
      expect(find.text('one-other'), findsOneWidget);
    });
  }

  testWidgets('a changed current device invalidates an open logout confirmation', (tester) async {
    await open(tester, _Host());
    await prompt(tester);
    active.current = 'other';
    container.invalidate(deviceHubProvider);
    await pumpFrames(tester);
    await confirm(tester);
    expect(active.writes, isEmpty);
  });

  for (final pending in [false, true]) {
    testWidgets('switching hosts retires logout confirmation and late results (pending: $pending)', (tester) async {
      final before = _Host();
      final reply = Completer<Object?>();
      before.handlers['deviceHub/requestLogout'] = (_) => reply.future;
      await open(tester, before);
      await prompt(tester);
      if (pending) await confirm(tester);
      active = _Host(host: 'two');
      addTearDown(active.client.close);
      container.invalidate(readListLiveConnectionProvider);
      await pumpFrames(tester);
      if (!pending) await confirm(tester);
      reply.complete({'status': 'completed', 'deviceId': 'other', 'issuers': []});
      await pumpFrames(tester);
      expect(before.writes, hasLength(pending ? 1 : 0));
      expect(active.writes, isEmpty);
      expect(find.text('two-other'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
    });
  }

  test('a device is named by its model, then its browser, then its kind', () {
    expect(deviceName(_zh, _device(kind: 'phone', model: 'iPhone 17 Pro')), 'iPhone 17 Pro');
    expect(
      deviceName(
        _zh,
        _device(
          kind: 'browser',
          browser: const DeviceBrowserInfo(name: 'Chrome', version: '142'),
        ),
      ),
      'Chrome 142',
    );
    expect(
      deviceName(
        _zh,
        _device(
          kind: 'browser',
          browser: const DeviceBrowserInfo(name: 'Safari'),
        ),
      ),
      'Safari',
    );
    expect(deviceName(_zh, _device(kind: 'desktop')), _zh.devicesKindDesktop);
    expect(deviceName(_zh, _device(kind: 'plugin-supplied')), _zh.devicesKindOther);
  });
}

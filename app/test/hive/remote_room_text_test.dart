import 'package:dsh_app/desktop/platform.dart';
import 'package:dsh_app/desktop/this_computer.dart';
import 'package:dsh_app/state/hive_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/hive/hive_files.dart';
import 'package:dsh_app/ui/hive/hive_page.dart' show hiveClockProvider;
import 'package:dsh_app/ui/hive/hive_recipient.dart' show HiveDial;
import 'package:dsh_app/ui/hive/room_composer.dart';
import 'package:dsh_app/ui/hive/room_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import '../desktop/support.dart' show FakeComputer;
import 'hive_sample.dart';

class _Desktop extends FakeComputer {
  _Desktop() : super(const ThisComputer(phase: ThisComputerPhase.ready));

  final writes = <(String, String, String, String?)>[];
  bool denied = false;

  void publish(List<RemoteAccountHost> hosts, {bool signedIn = true, bool hostOnly = false, String account = 'first'}) {
    state = ThisComputer(
      phase: ThisComputerPhase.ready,
      remoteAccount: RemoteAccountState(signedIn: signedIn, hostOnly: hostOnly, hosts: hosts, account: account),
    );
  }

  @override
  Future<void> remoteRoomText(RemoteAccountHost target, String room, String text, {String? to}) async {
    if (denied) throw const DshHttpException(403, 'revoked');
    writes.add((target.id, room, text, to));
  }
}

void main() {
  setUpAll(loadTestFonts);
  testWidgets('only an authenticated direct Remote neighbour allows text, never files or room management', (
    tester,
  ) async {
    debugDesktop = true;
    addTearDown(() => debugDesktop = null);
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final desktop = _Desktop();
    final rooms = hiveSample()[1].view.rooms;
    for (final i in [4, 5]) {
      rooms['r1']!.know(
        RoomRecord.fromJson({
          'id': 'join-$i',
          'at': [100 + i, 'peer-node'],
          'time': hiveNow,
          'by': 'you',
          'seat': {'id': 'seat-$i', 'agent': 'dsh', 'name': '队员$i', 'node': 'peer-node'},
        })!,
      );
    }
    final other = HiveHostView(
      id: 'peer-node',
      name: 'Remote',
      agents: const [],
      sessions: const [],
      rooms: rooms,
      talk: const [],
      attachments: (maxFiles: 1, maxFileBytes: 1000, maxMessageBytes: 1000),
    );
    final sources = [
      HiveSource(
        host: HostRef.thisComputer,
        name: 'here',
        phone: true,
        view: HiveHostView(
          id: 'this-node',
          name: 'here',
          agents: const [],
          sessions: const [],
          rooms: const {},
          talk: const [],
          neighbours: [other],
        ),
      ),
      HiveSource(host: const HostRef.computer('peer-node'), name: other.name, phone: false, direct: false, view: other),
    ];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hiveSourcesProvider.overrideWithValue(sources),
          hiveClockProvider.overrideWithValue(() => hiveNow),
          thisComputerProvider.overrideWith(() => desktop),
        ],
        child: MaterialApp(
          theme: testTheme(Brightness.light),
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: const RoomPage(room: 'r1'),
        ),
      ),
    );
    await tester.pump();
    final composer = find.byType(RoomComposer);
    expect(composer, findsNothing);
    RemoteAccountHost peer(String link) => RemoteAccountHost.fromJson({
      'id': 'remote-device',
      'name': other.name,
      'online': true,
      'connected': true,
      'roomTextNode': other.id,
      'roomTextLink': link,
    });
    final target = peer('this-link');
    desktop.publish([target], hostOnly: true);
    await tester.pump();
    expect(composer, findsNothing);
    desktop.publish([target, target]);
    await tester.pump();
    expect(composer, findsNothing);
    desktop.publish([target]);
    await tester.pumpAndSettle();
    expect(composer, findsOneWidget);
    expect(find.byType(HiveAttachKey), findsNothing);
    expect(tester.widget<RoomComposer>(composer).room.source.watch, isNull);
    final input = find.descendant(of: composer, matching: find.byType(TextField));
    await tester.enterText(input, 'hello');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(desktop.writes, [('remote-device', 'r1', 'hello', null)]);

    // The last seat is only available via More. An authenticated Remote
    // writer can address it, but still cannot manage the room.
    final dial = find.byType(HiveDial);
    final finger = await tester.startGesture(tester.getCenter(dial));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 500));
    await finger.moveTo(tester.getCenter(find.bySemanticsLabel('更多')));
    await tester.pump(const Duration(milliseconds: 200));
    await finger.up();
    await tester.pumpAndSettle();
    final tail = find.byTooltip('对队员5说');
    expect(find.byKey(const ValueKey('room-members-delete-button')), findsNothing);
    await tester.tap(tail);
    await tester.pumpAndSettle();
    expect(tester.widget<HiveDial>(dial).selected, 'seat-5');
    await tester.enterText(input, 'only you');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(desktop.writes, [('remote-device', 'r1', 'hello', null), ('remote-device', 'r1', 'only you', 'seat-5')]);

    desktop.denied = true;
    await tester.enterText(input, 'unsent');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(input).controller!.text, 'unsent');
    expect(desktop.writes, hasLength(2));
    await tester.tap(dial);
    await tester.pumpAndSettle();
    expect(tail, findsOneWidget);
    desktop.publish([]);
    await tester.pumpAndSettle();
    expect(tail, findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(composer, findsNothing);
    desktop.publish([peer('new-link')]);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(input).controller!.text, 'unsent');
    expect(tester.widget<HiveDial>(dial).selected, 'seat-5');
    desktop.publish([target], signedIn: false);
    await tester.pump();
    expect(composer, findsNothing);
    desktop.publish([peer('other-link')], account: 'second');
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(input).controller!.text, isEmpty);
    expect(tester.widget<HiveDial>(dial).selected, isNull);
    expect(desktop.writes, hasLength(2));
  });
}

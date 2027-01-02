import 'dart:async';

import 'package:dsh_app/companion/companion_initiative.dart';
import 'package:dsh_app/companion/companion_initiative_owner.dart';
import 'package:dsh_app/companion/companion_touch_replies.dart';
import 'package:dsh_app/state/companion_agent_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'companion_hive_support.dart' show TestWords;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late TestWords model;
  late ProviderContainer container;
  late CompanionTouchReplies replies;
  int clock = 0;
  bool here = true;

  Future<void> open() async {
    container = ProviderContainer(
      overrides: [
        companionSocialRouteProvider.overrideWithValue(() async => model),
        companionInitiativeClockProvider.overrideWithValue(
          () => CompanionInitiativeClock(wallMs: clock, monoMs: clock),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(companionTouchRepliesProvider.future);
    replies = container.read(companionTouchRepliesProvider.notifier);
  }

  Future<String?> tap([String zone = 'head']) =>
      replies.reply(zone: zone, event: 'a tap', persona: () async => 'Snow', current: () => here);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    model = TestWords()..reply = 'Hey!';
    clock = 0;
    here = true;
    await open();
  });

  test('opt in, preserve the character, throttle by zone and cap requests across visits', () async {
    expect(await tap(), isNull);
    expect(model.inputs, isEmpty);
    await replies.set(true);
    expect(await tap(), 'Hey!');
    expect(model.systems.single, contains('Snow'));
    expect(model.inputs.single, contains('a tap'));
    clock = 2999;
    expect(await tap(), isNull);
    expect(await tap('tail'), 'Hey!');
    for (var i = 1; i <= 18; i++) {
      clock = i * 3000;
      expect(await tap(), 'Hey!');
    }
    await open();
    expect(await tap(), isNull);
    expect(model.inputs, hasLength(20));
    clock = Duration.millisecondsPerDay;
    expect(await tap(), 'Hey!');
  });

  test('offline, stale or overlapping touch returns control to the room', () async {
    await replies.set(true);
    model.reply = null;
    expect(await tap(), isNull);
    final started = Completer<void>(), resume = Completer<void>();
    model
      ..reply = 'Hey!'
      ..beforeReply = () async {
        started.complete();
        await resume.future;
      };
    final old = tap('face');
    await started.future;
    expect(await tap('tail'), isNull);
    here = false;
    resume.complete();
    expect(await old, isNull);
    expect(model.inputs, hasLength(1));
  });
}

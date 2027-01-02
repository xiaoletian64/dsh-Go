// 设置 → 通知, back from the system page where 实时活动 was just allowed: the
// running activity is offered again instead of waiting for it to change.
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/live_activity_state.dart';
import 'package:dsh_app/state/notify_state.dart';
import 'package:dsh_app/ui/settings/notification_settings.dart';
import 'package:flutter/widgets.dart' show Scrollable;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../access/support.dart' show awayAndBack;
import '../chat/support/harness.dart';
import 'support.dart';

class _Channel extends FakeNotifyChannel {
  final lives = <LivePush>[];

  @override
  Future<void> live(LivePush push) async => lives.add(push);
}

class _Prefs extends NotifyPrefsController {
  @override
  NotifyPrefs build() => const NotifyPrefs(loaded: true);
}

void main() {
  testWidgets('the status chip preference is offered on promoted notifications and saved', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      testApp(
        const NotificationSettingsPage(),
        overrides: [
          operatingSystemProvider.overrideWithValue('android'),
          notifyChannelProvider.overrideWithValue(_Channel()),
          liveSystemStatusProvider.overrideWith(
            (ref) async => const LiveSystemStatus(supported: true, allowed: true, canPromote: true),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    final chip = find.text('收起时显示状态');
    await tester.scrollUntilVisible(chip, 220, scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(settings.getBool('notify_live_chip_status'), isTrue);
    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(settings.getBool('notify_live_chip_status'), isFalse);
  });

  testWidgets('coming back to 设置 → 通知 offers the same live activity again', (tester) async {
    final channel = _Channel();
    const push = LivePush(enabled: true, packId: 'cat');
    await tester.pumpWidget(
      testApp(
        const NotificationSettingsPage(),
        overrides: [
          notifyChannelProvider.overrideWithValue(channel),
          notifyPrefsProvider.overrideWith(_Prefs.new),
          livePushProvider.overrideWithValue(push),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(channel.lives, isEmpty);
    expect(find.text('收起时显示状态'), findsNothing);

    await awayAndBack(tester);
    expect(channel.lives, [push]);
  });
}

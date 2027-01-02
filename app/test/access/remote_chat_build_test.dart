import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/access_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/ui/access/access_text.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('#4520 chat package has remote transport and Android alerts without device control', () {
    final scope = ProviderContainer(overrides: [operatingSystemProvider.overrideWithValue('android')]);
    addTearDown(scope.dispose);
    expect(scope.read(androidSystemFeaturesProvider), !remoteChatBuild);
    expect(scope.read(webRtcAvailableProvider), isTrue);
    expect(accessVoiceDownloads('android'), isTrue);
    expect(AccessItem.notifications.dialogOn('android'), isFalse);
    expect(AccessItem.notifications.why(appL10n, os: 'android'), appL10n.accessNotifyWhy);
    final features = accessFeaturesFor('android');
    if (remoteChatBuild) {
      expect(features, [AccessFeature.alerts, AccessFeature.voice]);
    } else {
      expect(features, containsAll([AccessFeature.phone, AccessFeature.pet, AccessFeature.files]));
    }
    expect(accessFeaturesFor('ohos'), contains(AccessFeature.systemActions));
    expect(accessFeaturesFor('ios'), isNot(contains(AccessFeature.phone)));
  });
}

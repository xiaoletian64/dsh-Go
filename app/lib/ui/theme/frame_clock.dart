import 'package:flutter/services.dart' show BinaryMessenger;
import 'package:flutter/widgets.dart';

import '../../app_platform.dart';
import '../../clipboard/paste_button_messenger.dart';
import '../../desktop/channels.dart';
import '../../desktop/platform.dart';
import '../../desktop/wheel_glide.dart';

/// 偶发的慢帧（如首次排版）最多让动画前进 [maxStep]，保留起始过渡。
/// 连续慢帧按实际间隔推进，避免在软件渲染的窗口里把短动画拖成几秒。
/// 帧率恢复后，下次单独卡顿仍会被平滑处理。
///
/// 只改动画看到的时间:`Timer`、`DateTime`、指针事件的时间都不受影响。
class FrameClock {
  FrameClock({this.maxStep = const Duration(milliseconds: 34)});

  /// [SteadyFrameBinding] 用的那一个;`lib/app.dart` 按灵动动效开关设置 [enabled]。
  static final instance = FrameClock();

  final Duration maxStep;

  /// 关掉后不再累计新的跳过量;已经跳过的继续扣掉,时间不会往回或往前突变。
  bool enabled = false;

  Duration? _last;
  bool _stalled = false;
  Duration _skipped = Duration.zero;

  /// 一帧的原始时间戳换算成动画看到的时间戳。
  Duration adjust(Duration raw) {
    final step = raw - (_last ?? raw);
    _last = raw;
    final stalled = enabled && step > maxStep;
    if (stalled && !_stalled) _skipped += step - maxStep;
    _stalled = stalled;
    return raw - _skipped;
  }

  @visibleForTesting
  void reset() {
    _last = null;
    _stalled = false;
    _skipped = Duration.zero;
    enabled = false;
  }
}

/// 把 [FrameClock] 接进帧调度。要在其他任何 binding 之前创建,而且只能建一次。
class SteadyFrameBinding extends WidgetsFlutterBinding {
  @override
  void handleBeginFrame(Duration? rawTimeStamp) {
    super.handleBeginFrame(rawTimeStamp == null ? null : FrameClock.instance.adjust(rawTimeStamp));
  }

  /// On a computer a wheel's notches are played out over a few frames (wheel_glide.dart).
  late final WheelGlide? _wheel = isDesktop ? WheelGlide(send: super.handlePointerEvent) : null;

  @override
  void handlePointerEvent(PointerEvent event) {
    if (_wheel?.take(event) ?? false) return;
    super.handlePointerEvent(event);
  }

  @override
  BinaryMessenger createBinaryMessenger() =>
      withDesktopChannels(clipboardMessengerFor(appOperatingSystem, super.createBinaryMessenger()));
}

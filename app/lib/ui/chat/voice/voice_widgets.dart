// Pieces of the composer while listening: the live level bars and the cancel
// key that takes the ＋ key's place.

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../common/pressable.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../run_info.dart' show formatClock;
import '../widgets/live_clock.dart';

/// A childless translucent target lets taps and drags reach the TextField below.
class VoicePressTarget extends StatelessWidget {
  const VoicePressTarget({super.key, required this.onStart, required this.onEnd, required this.child});

  final VoidCallback? onStart;
  final ValueChanged<bool> onEnd;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.passthrough,
    children: [
      child,
      if (onStart != null)
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            supportedDevices: const {PointerDeviceKind.touch},
            excludeFromSemantics: true,
            onLongPress: onStart,
            onLongPressMoveUpdate: (details) {
              if (details.offsetFromOrigin.dy <= -64) onEnd(true);
            },
            onLongPressUp: () => onEnd(false),
            onLongPressCancel: () => onEnd(true),
          ),
        ),
    ],
  );
}

/// 听写中的音量条:5 根圆头竖条,最新的音量从右边进来。最高 24,比两侧
/// 的 36 圆键矮;占发送键左边那个 36 高的小件位。
class VoiceWaveform extends StatefulWidget {
  const VoiceWaveform({super.key, required this.level, this.active = true, this.holding = false});

  final ValueListenable<double> level;

  /// False while transcribing: the bars rest flat.
  final bool active;
  final bool holding;

  static const bars = 5;
  static const barWidth = 3.0;
  static const gap = 3.5;
  static const minHeight = 4.0;
  static const maxHeight = 24.0;
  static const width = bars * barWidth + (bars - 1) * gap + 8;

  @override
  State<VoiceWaveform> createState() => _VoiceWaveformState();
}

class _VoiceWaveformState extends State<VoiceWaveform> {
  final List<double> _history = List.filled(VoiceWaveform.bars, 0, growable: true);
  DateTime? _heldSince;

  @override
  void initState() {
    super.initState();
    widget.level.addListener(_onLevel);
    if (widget.active && widget.holding) _heldSince = runClock();
  }

  @override
  void didUpdateWidget(VoiceWaveform oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && widget.holding) {
      _heldSince ??= runClock();
    } else {
      _heldSince = null;
    }
    if (oldWidget.level != widget.level) {
      oldWidget.level.removeListener(_onLevel);
      widget.level.addListener(_onLevel);
    }
  }

  @override
  void dispose() {
    widget.level.removeListener(_onLevel);
    super.dispose();
  }

  void _onLevel() {
    setState(() {
      _history
        ..removeAt(0)
        ..add(widget.level.value);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = Theme.of(context).colorScheme;
    final color = colors.onSurface.withValues(alpha: widget.active ? 0.6 : 0.25);
    final duration = AppMotion.of(context, AppMotion.press);
    final bars = Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < VoiceWaveform.bars; i++) ...[
          if (i > 0) const SizedBox(width: VoiceWaveform.gap),
          AnimatedContainer(
            duration: duration,
            curve: AppMotion.std,
            width: VoiceWaveform.barWidth,
            height: widget.active
                ? VoiceWaveform.minHeight + _history[i] * (VoiceWaveform.maxHeight - VoiceWaveform.minHeight)
                : VoiceWaveform.minHeight,
            decoration: ShapeDecoration(color: color, shape: const StadiumBorder()),
          ),
        ],
      ],
    );
    return Semantics(
      label: widget.active ? l10n.chatListening : l10n.chatTranscribing,
      child: SizedBox(
        width: VoiceWaveform.width,
        height: 36,
        child: _heldSince == null
            ? bars
            : Column(
                children: [
                  Expanded(child: bars),
                  SizedBox(
                    height: 13,
                    child: LiveElapsed(
                      since: _heldSince,
                      builder: (context, elapsed) => FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(formatClock(elapsed!), style: Theme.of(context).textTheme.labelSmall),
                      ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

/// 听写中替换 ＋ 键的 ✕:同样 36 的圆、同样的淡底,镜像右边的停止键。
class VoiceCancelKey extends StatelessWidget {
  const VoiceCancelKey({super.key, required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: l10n.chatCancelVoiceInput,
      child: Pressable(
        behavior: HitTestBehavior.translucent,
        child: InkResponse(
          onTap: () {
            Feel.tick();
            onPressed();
          },
          radius: 22,
          child: Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(color: scheme.onSurface.withValues(alpha: 0.06), shape: BoxShape.circle),
            child: Icon(AppIcons.close, size: 22, color: scheme.onSurface),
          ),
        ),
      ),
    );
  }
}

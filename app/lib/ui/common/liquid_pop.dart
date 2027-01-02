import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import '../theme/motion.dart';

/// How a dialog or a notice comes and goes: it swells out of [anchor], the height a little behind
/// the width as a drop would, and draws in while it fades. Without the fluid tier it grows with
/// no bounce; with animations off it only is there or not.
///
/// [animation] runs 0 to 1 in [duration] and back in [exit]. Turned round halfway, it goes on
/// from the size it has.
class LiquidPop extends StatefulWidget {
  const LiquidPop({
    super.key,
    required this.animation,
    this.anchor = Alignment.center,
    this.from = 0.86,
    required this.child,
  });

  final Animation<double> animation;
  final Alignment anchor;

  /// The size it starts at.
  final double from;
  final Widget child;

  static final duration = AppMotion.liquidCurve.duration;
  static const exit = Duration(milliseconds: 200);
  static const _small = 0.92;

  @override
  State<LiquidPop> createState() => _LiquidPopState();
}

typedef _Look = ({double x, double y, double opacity});

class _LiquidPopState extends State<LiquidPop> {
  /// How it looked, and how far [LiquidPop.animation] was, when it turned to go. Set on the turn,
  /// cleared when it comes again.
  (_Look, double)? _leaving;
  var _fluid = false;

  @override
  void initState() {
    super.initState();
    widget.animation.addStatusListener(_turned);
  }

  @override
  void didUpdateWidget(LiquidPop old) {
    super.didUpdateWidget(old);
    if (old.animation == widget.animation) return;
    old.animation.removeStatusListener(_turned);
    widget.animation.addStatusListener(_turned);
  }

  @override
  void dispose() {
    widget.animation.removeStatusListener(_turned);
    super.dispose();
  }

  void _turned(AnimationStatus status) {
    if (status == AnimationStatus.reverse) {
      _leaving ??= (_arriving, widget.animation.value);
    } else if (status == AnimationStatus.forward) {
      _leaving = null;
    }
  }

  _Look get _arriving {
    final t = widget.animation.value;
    // Each spring at its own pace on the one clock.
    final width = math.min(1.0, t * (LiquidPop.duration.inMicroseconds / AppMotion.popCurve.duration.inMicroseconds));
    double size(Curve curve, double at) => lerpDouble(widget.from, 1, curve.transform(at))!;
    return (
      x: _fluid ? size(AppMotion.popCurve, width) : size(AppMotion.enter, t),
      y: _fluid ? size(AppMotion.liquidCurve, t) : size(AppMotion.enter, t),
      // The spring passes 1, an opacity may not.
      opacity: const Interval(0, 0.35, curve: Curves.easeOut).transform(t),
    );
  }

  _Look get _look {
    final leaving = _leaving;
    if (leaving == null) return _arriving;
    final (start, at) = leaving;
    final left = at == 0 ? 0.0 : (widget.animation.value / at).clamp(0.0, 1.0);
    final size = Curves.easeOut.transform(left);
    return (
      x: lerpDouble(LiquidPop._small, start.x, size)!,
      y: lerpDouble(LiquidPop._small, start.y, size)!,
      opacity: start.opacity * left,
    );
  }

  @override
  Widget build(BuildContext context) {
    _fluid = AppMotion.fluid(context);
    final still = AppMotion.reduced(context);
    return AnimatedBuilder(
      animation: widget.animation,
      child: widget.child,
      builder: (context, child) {
        final look = still ? (x: 1.0, y: 1.0, opacity: 1.0) : _look;
        return Opacity(
          opacity: look.opacity,
          child: Transform.scale(scaleX: look.x, scaleY: look.y, alignment: widget.anchor, child: child),
        );
      },
    );
  }
}

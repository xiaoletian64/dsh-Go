import 'dart:math' as math;

import 'package:flutter/gestures.dart' show HitTestResult;
import 'package:flutter/material.dart';

import '../theme/theme.dart';
import 'liquid_pop.dart';

/// The app's [ScaffoldMessenger]: every notice, whoever shows it, is a small pane of glass as
/// wide as its words. It goes by itself, also with an action on it, and at once when tapped.
/// It never stands on an input ([NoticeClearance]): the field and the mic stay free.
class AppMessenger extends ScaffoldMessenger {
  const AppMessenger({super.key, required super.child});

  @override
  ScaffoldMessengerState createState() => _AppMessengerState();
}

class _AppMessengerState extends ScaffoldMessengerState {
  /// One for all: the messenger drops its controller, notice and all, when it changes.
  static final _style = AnimationStyle(duration: LiquidPop.duration, reverseDuration: LiquidPop.exit);

  @override
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason> showSnackBar(
    SnackBar snackBar, {
    AnimationStyle? snackBarAnimationStyle,
  }) => super.showSnackBar(
    _PoppingBar(
      snackBar,
      margin: snackBar.margin ?? (snackBar.width == null ? NoticeClearance.marginOf(context) : null),
      // A screen reader needs the time to reach the action.
      persist: snackBar.persist && MediaQuery.accessibleNavigationOf(context),
    ),
    snackBarAnimationStyle: _style,
  );

  /// Tapped away it leaves as it does by itself. One that makes room for the next goes at once.
  @override
  void removeCurrentSnackBar({SnackBarClosedReason reason = SnackBarClosedReason.remove}) =>
      reason == SnackBarClosedReason.dismiss
      ? hideCurrentSnackBar(reason: reason)
      : super.removeCurrentSnackBar(reason: reason);
}

/// [bar] on glass (or on the surface it brings), coming and going as a [LiquidPop].
class _PoppingBar extends SnackBar {
  _PoppingBar(this.bar, {super.margin, super.persist})
    : super(key: bar.key, content: bar.content, width: bar.width, duration: bar.duration);

  final SnackBar bar;

  @override
  SnackBar withAnimation(Animation<double> newAnimation, {Key? fallbackKey}) => SnackBar(
    key: key ?? fallbackKey,
    content: LiquidPop(
      animation: newAnimation,
      anchor: Alignment.bottomCenter,
      from: 0.8,
      child: bar.backgroundColor == Colors.transparent ? bar.content : _Notice(bar, newAnimation),
    ),
    padding: EdgeInsets.zero,
    backgroundColor: Colors.transparent,
    elevation: 0,
    behavior: SnackBarBehavior.floating,
    margin: margin,
    width: width,
    duration: duration,
    persist: persist,
    animation: _InPlace(newAnimation),
    onVisible: bar.onVisible,
    dismissDirection: bar.dismissDirection,
    clipBehavior: Clip.none,
  );
}

/// Tells the SnackBar when it comes and goes, and leaves it nothing to animate.
class _InPlace extends Animation<double> with AnimationWithParentMixin<double> {
  const _InPlace(this.parent);

  @override
  final Animation<double> parent;

  @override
  double get value => 1;
}

/// The inputs notices stay clear of. One adds its context in `initState` and removes it in
/// `dispose`; only those that can be touched right now count.
abstract final class NoticeClearance {
  static final _inputs = <BuildContext>[];
  static const _gap = 8.0, _safeMinimum = 8.0;

  static void add(BuildContext input) => _inputs.add(input);
  static void remove(BuildContext input) => _inputs.remove(input);

  /// Just above the highest input in front (a question over the composer); null without one. One
  /// that fills most of the page is left out.
  static EdgeInsets? marginOf(BuildContext context) {
    final view = View.of(context), media = MediaQuery.of(context);
    var slot = 0.0;
    for (final input in _inputs) {
      final box = input.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize || box.size.isEmpty) continue;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      final needed = media.size.height - media.viewInsets.bottom - rect.top;
      if (needed <= slot || needed > media.size.height / 2) continue;
      // Under a drawer, a sheet or another page it is not in the way.
      final hit = HitTestResult();
      WidgetsBinding.instance.hitTestInView(hit, rect.center, view.viewId);
      if (hit.path.any((entry) => entry.target == box)) slot = needed;
    }
    if (slot == 0) return null;
    final lift = math.max(0.0, slot - math.max(media.padding.bottom, _safeMinimum));
    return EdgeInsets.fromLTRB(16, 0, 16, lift + _safeMinimum + _gap);
  }
}

/// Something to tap that stands over an input: notices stay clear of it too ([NoticeClearance]).
class ClearOfNotices extends StatefulWidget {
  const ClearOfNotices({super.key, required this.child});

  final Widget child;

  @override
  State<ClearOfNotices> createState() => _ClearOfNoticesState();
}

class _ClearOfNoticesState extends State<ClearOfNotices> {
  @override
  void initState() {
    super.initState();
    NoticeClearance.add(context);
  }

  @override
  void dispose() {
    NoticeClearance.remove(context);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _Notice extends StatelessWidget {
  const _Notice(this.bar, this.motion);

  final SnackBar bar;
  final Animation<double> motion;

  static const _radius = 22.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), action = bar.action;
    return Center(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => ScaffoldMessenger.of(context).removeCurrentSnackBar(reason: SnackBarClosedReason.dismiss),
          child: SlidingGlass(
            motion: motion,
            tier: GlassTier.chrome,
            borderRadius: BorderRadius.circular(_radius),
            child: DefaultTextStyle.merge(
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurface),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Padding(
                      padding: bar.padding ?? EdgeInsets.fromLTRB(18, 12, action == null ? 18 : 4, 12),
                      child: bar.content,
                    ),
                  ),
                  if (action != null)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 6),
                      child: TextButtonTheme(
                        data: TextButtonThemeData(
                          style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12)),
                        ),
                        child: action,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

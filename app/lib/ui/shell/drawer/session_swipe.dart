import 'package:dsh_client/dsh_client.dart' show SessionSummary;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/session_deletion_state.dart';
import '../../theme/app_icons.dart';
import '../../theme/motion.dart';
import '../drawer_drag.dart';
import 'session_deletion.dart';

enum SessionSwipeAction { archive, delete }

/// Right reveals shortcuts. Left still closes the drawer unless it first
/// needs to put the buttons away. No drag by itself changes a session.
class SessionSwipe extends StatefulWidget {
  const SessionSwipe({super.key, required this.session, required this.onAction, required this.child});

  final SessionSummary session;
  final ValueChanged<SessionSwipeAction> onAction;
  final Widget child;

  @override
  State<SessionSwipe> createState() => _SessionSwipeState();
}

class _SessionSwipeState extends State<SessionSwipe> with SingleTickerProviderStateMixin {
  static const _width = 96.0;
  late final _slide = AnimationController(vsync: this);
  Map<Type, GestureRecognizerFactory> get _gestures {
    final settings = MediaQuery.maybeGestureSettingsOf(context);
    return {
      DrawerDragRecognizer: GestureRecognizerFactoryWithHandlers<DrawerDragRecognizer>(
        () => DrawerDragRecognizer(
          isOpen: () => _slide.value > 0,
          onStart: _slide.stop,
          onDelta: (dx) => _slide.value += dx / _width,
          onEnd: (_) => _settle(_slide.value >= .5),
        ),
        (recognizer) => recognizer.gestureSettings = settings,
      ),
    };
  }

  void _settle(bool open) =>
      _slide.animateTo(open ? 1 : 0, duration: AppMotion.of(context, AppMotion.quick), curve: AppMotion.std);

  void _choose(SessionSwipeAction action) {
    _settle(false);
    widget.onAction(action);
  }

  @override
  void dispose() {
    _slide.dispose();
    super.dispose();
  }

  // Only the row whose actions are revealed should trigger a capability probe.
  Widget _actions(BuildContext context, WidgetRef ref, Widget? _) {
    final l10n = context.l10n;
    final session = widget.session;
    final reason = sessionDeletionDisabledReason(
      context,
      available: ref.watch(sessionDeletionAvailableProvider),
      busy: ref.watch(sessionDeletionBusyProvider),
      sessions: [session],
      ids: [session.sessionId],
    );
    return Row(
      children: [
        Expanded(
          child: IconButton(
            key: const ValueKey('swipe-archive'),
            tooltip: session.running ? '${l10n.shellArchive} · ${l10n.shellArchiveStopsTurn}' : l10n.shellArchive,
            icon: const Icon(AppIcons.archive),
            onPressed: () => _choose(SessionSwipeAction.archive),
          ),
        ),
        Expanded(
          child: IconButton(
            key: const ValueKey('swipe-delete'),
            tooltip: reason ?? l10n.shellDeletePermanently,
            icon: const Icon(AppIcons.delete),
            color: Theme.of(context).colorScheme.error,
            onPressed: reason == null ? () => _choose(SessionSwipeAction.delete) : null,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => RawGestureDetector(
    gestures: _gestures,
    child: AnimatedBuilder(
      animation: _slide,
      child: widget.child,
      builder: (context, child) {
        final dx = _width * _slide.value;
        return TapRegion(
          enabled: dx > 0,
          onTapOutside: (_) => _settle(false),
          child: ClipRect(
            child: Stack(
              children: [
                Transform.translate(offset: Offset(dx, 0), child: child),
                if (dx > 0) ...[
                  Positioned.fill(
                    left: dx,
                    child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => _settle(false)),
                  ),
                  Positioned(
                    top: 0,
                    bottom: 0,
                    left: dx - _width,
                    width: _width,
                    child: Consumer(builder: _actions),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    ),
  );
}

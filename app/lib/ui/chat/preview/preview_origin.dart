// A file preview outside a conversation: what the page asks of whoever holds the file.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/artifact_files.dart' show artifactErrorText;
import '../../common/brief_notice.dart';
import '../../common/expand_reveal.dart';
import '../../common/fluid_bits.dart' show DrawnCheck;
import '../../shell/page_frame.dart' show GlassIconButton;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';

/// Around a preview whose file no conversation holds (what a room's task made). Its session id
/// is made up, so nothing there may reach a Host by it: the providers the page reads files
/// through are overridden around it as well, and plugins' actions stay away.
class PreviewOrigin extends InheritedWidget {
  const PreviewOrigin({super.key, this.refresh, required this.hostPath, this.note, required super.child});

  /// Checks the file again; what changed arrives through the file's watch. Throws when it can't.
  /// Null: the file cannot change.
  final Future<void> Function()? refresh;

  /// The path to show and copy for a file the preview knows by [Artifact.path].
  final String Function(String path) hostPath;

  /// One quiet line under the title; null: nothing to say.
  final String? note;

  static PreviewOrigin? maybeOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<PreviewOrigin>();

  @override
  bool updateShouldNotify(PreviewOrigin old) => old.note != note;
}

/// The line under a title: what the file is, which gives way, and its [size], which never does.
class PreviewMeta extends StatelessWidget {
  const PreviewMeta(this.text, {super.key, this.size, this.style});

  final String text;

  /// Null: [text] says all there is.
  final String? size;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final about = Text(
      text,
      key: const ValueKey('preview-frame-meta'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      // Cut short, it is as wide as what is left of it: the size follows at once.
      textWidthBasis: TextWidthBasis.longestLine,
      style: style,
    );
    if (size case final size?) {
      return Row(
        children: [
          Flexible(child: about),
          Text(' · $size', maxLines: 1, style: style == null ? null : AppType.tabular(style!)),
        ],
      );
    }
    return about;
  }
}

/// Checks the file again. A tick takes the icon's place for a moment once that worked, also when
/// nothing was new; what changed shows on the page itself.
class PreviewRefreshKey extends StatefulWidget {
  const PreviewRefreshKey(this.origin, {super.key, this.glass = true});

  final PreviewOrigin origin;

  /// False in the video player's plain bar.
  final bool glass;

  @override
  State<PreviewRefreshKey> createState() => _PreviewRefreshKeyState();
}

class _PreviewRefreshKeyState extends State<PreviewRefreshKey> {
  bool _checking = false;
  bool _checked = false;
  Timer? _rest;

  @override
  void dispose() {
    _rest?.cancel();
    super.dispose();
  }

  Future<void> _check() async {
    if (_checking) return;
    _checking = true;
    try {
      await widget.origin.refresh!();
      if (!mounted) return;
      setState(() => _checked = true);
      _rest?.cancel();
      _rest = Timer(const Duration(milliseconds: 900), () => setState(() => _checked = false));
    } catch (error) {
      if (mounted) showBriefNotice(context, artifactErrorText(error));
    } finally {
      _checking = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.glass ? 22.0 : 24.0;
    final color = widget.glass ? Theme.of(context).colorScheme.onSurface : Colors.white;
    final glyph = AnimatedSwitcher(
      duration: AppMotion.of(context, AppMotion.quick),
      child: _checked && AppMotion.fluid(context)
          ? DrawnCheck(key: const ValueKey(true), size: size, color: color)
          : Icon(_checked ? AppIcons.done : AppIcons.refresh, key: ValueKey(_checked), size: size, color: color),
    );
    final tooltip = context.l10n.roomMadeRefresh;
    return widget.glass
        ? GlassIconButton(icon: AppIcons.refresh, glyph: glyph, tooltip: tooltip, onPressed: _check)
        : IconButton(tooltip: tooltip, onPressed: feelTap(_check), icon: glyph);
  }
}

/// [child] fades in once, when it first comes. Only with a [PreviewOrigin].
class PreviewArrival extends StatefulWidget {
  const PreviewArrival({super.key, required this.child});

  final Widget child;

  @override
  State<PreviewArrival> createState() => _PreviewArrivalState();
}

class _PreviewArrivalState extends State<PreviewArrival> with SingleTickerProviderStateMixin {
  AnimationController? _fade;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_fade != null || PreviewOrigin.maybeOf(context) == null) return;
    _fade = AnimationController(vsync: this, duration: AppMotion.quick, value: AppMotion.reduced(context) ? 1 : 0)
      ..forward();
  }

  @override
  void dispose() {
    _fade?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => switch (_fade) {
    final fade? => FadeTransition(
      opacity: fade.drive(CurveTween(curve: AppMotion.std)),
      child: widget.child,
    ),
    null => widget.child,
  };
}

/// [child], a sign of waiting, only once the wait is long enough to notice.
class PreviewWait extends StatefulWidget {
  const PreviewWait({super.key, required this.child});

  final Widget child;

  @override
  State<PreviewWait> createState() => _PreviewWaitState();
}

class _PreviewWaitState extends State<PreviewWait> {
  bool _long = false;
  late final _timer = Timer(const Duration(milliseconds: 200), () => setState(() => _long = true));

  @override
  void initState() {
    super.initState();
    _timer;
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TickerMode(
    enabled: _long,
    child: AnimatedOpacity(
      opacity: _long ? 1 : 0,
      duration: AppMotion.of(context, AppMotion.quick),
      child: widget.child,
    ),
  );
}

/// [PreviewOrigin.note] under a title. It keeps its words while it closes.
class PreviewNote extends StatefulWidget {
  const PreviewNote(this.text, {super.key, this.padding = EdgeInsets.zero, this.color, this.onEnd});

  final String? text;
  final EdgeInsetsGeometry padding;

  /// Null: the theme's secondary text.
  final Color? color;
  final VoidCallback? onEnd;

  @override
  State<PreviewNote> createState() => _PreviewNoteState();
}

class _PreviewNoteState extends State<PreviewNote> {
  late String _said = widget.text ?? '';

  @override
  void didUpdateWidget(PreviewNote old) {
    super.didUpdateWidget(old);
    _said = widget.text ?? _said;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ExpandReveal(
      open: widget.text != null,
      onEnd: widget.onEnd,
      child: Padding(
        padding: widget.padding,
        child: Text(
          _said,
          key: const ValueKey('preview-note'),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(color: widget.color ?? theme.colorScheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

/// A preview's body under its [note]. While the note opens or closes the body is as tall as
/// without one and only moves: a WebView would lay its page out again on every frame.
class PreviewNotedBody extends StatefulWidget {
  const PreviewNotedBody({super.key, required this.note, required this.padding, this.color, required this.child});

  final String? note;
  final EdgeInsetsGeometry padding;

  /// The note's, as [PreviewNote.color].
  final Color? color;
  final Widget child;

  @override
  State<PreviewNotedBody> createState() => _PreviewNotedBodyState();
}

class _PreviewNotedBodyState extends State<PreviewNotedBody> {
  bool _moving = false;

  @override
  void didUpdateWidget(PreviewNotedBody old) {
    super.didUpdateWidget(old);
    if ((old.note == null) != (widget.note == null)) _moving = !AppMotion.reduced(context);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, whole) => Column(
      children: [
        PreviewNote(
          widget.note,
          padding: widget.padding,
          color: widget.color,
          onEnd: () {
            if (_moving) setState(() => _moving = false);
          },
        ),
        Expanded(
          child: ClipRect(
            clipBehavior: _moving ? Clip.hardEdge : Clip.none,
            child: OverflowBox(
              alignment: Alignment.topCenter,
              minHeight: _moving ? whole.maxHeight : null,
              maxHeight: _moving ? whole.maxHeight : null,
              child: widget.child,
            ),
          ),
        ),
      ],
    ),
  );
}

/// Completes once the page [context] is in has come to rest: a WebView made while the page still
/// slides in drops its frames. Never, when the page leaves first.
Future<void> pageSettled(BuildContext context) {
  final entrance = ModalRoute.of(context)?.animation;
  if (entrance == null || entrance.isCompleted) return Future.value();
  final settled = Completer<void>();
  void heard(AnimationStatus status) {
    if (status.isAnimating) return;
    entrance.removeStatusListener(heard);
    if (status.isCompleted) settled.complete();
  }

  entrance.addStatusListener(heard);
  return settled.future;
}

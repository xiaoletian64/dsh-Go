import 'dart:async';

import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

import '../../../state/artifacts.dart';

/// One transient hint per reply. Keep links as spans so a long label still
/// wraps, selects and reveals as part of the surrounding paragraph.
class MarkdownLinkHover {
  MarkdownLinkHover(this._baseDir);

  final String? Function() _baseDir;
  Timer? _delay;
  OverlayEntry? _hint;

  void hide() {
    _delay?.cancel();
    _hint?.remove();
    _hint?.dispose();
    _hint = null;
  }

  InlineSpan build(LinkBuildDetails link) {
    // Flutter hit-tests the leaves, not the LinkTextSpan around the label.
    InlineSpan interactive(InlineSpan span) {
      if (span is! TextSpan || span is TappableTextSpan) return span;
      final label = TextSpan(
        text: span.text,
        style: span.style,
        children: span.children?.map(interactive).toList(),
        recognizer: span.recognizer,
        mouseCursor: SystemMouseCursors.click,
        semanticsLabel: span.semanticsLabel,
        semanticsIdentifier: span.semanticsIdentifier,
        locale: span.locale,
        spellOut: span.spellOut,
        onEnter: (event) {
          span.onEnter?.call(event);
          hide();
          _delay = Timer(const Duration(milliseconds: 400), () => _show(link.context, link.url, event.position));
        },
        onExit: (event) {
          span.onExit?.call(event);
          hide();
        },
      );
      // Preserve the renderer's inline-code background around the tagged text.
      return span is CodeTextSpan ? CodeTextSpan.revealing(children: [label], codeStyle: span.codeStyle) : label;
    }

    return link.defaultSpan(children: link.labelSpans.map(interactive).toList());
  }

  static final _drive = RegExp(r'^[A-Za-z]:[\\/]');

  void _show(BuildContext context, String url, Offset pointer) {
    if (!context.mounted) return;
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    final path = resolveWorkspaceLink(url, baseDir: _baseDir());
    final target = path != null && _drive.hasMatch(path) ? path.replaceAll('/', r'\') : path ?? url;
    final offset = (overlay.context.findRenderObject()! as RenderBox).globalToLocal(pointer);
    final hint = _hint = OverlayEntry(
      builder: (_) => IgnorePointer(
        child: CustomSingleChildLayout(
          delegate: _LinkHintLayout(offset),
          child: Material(
            color: Colors.black87,
            borderRadius: BorderRadius.circular(6),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Text(target, style: const TextStyle(fontSize: 13, color: Colors.white)),
            ),
          ),
        ),
      ),
    );
    overlay.insert(hint);
  }
}

class _LinkHintLayout extends SingleChildLayoutDelegate {
  const _LinkHintLayout(this.pointer);

  final Offset pointer;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen().deflate(const EdgeInsets.all(8));

  @override
  Offset getPositionForChild(Size size, Size childSize) =>
      positionDependentBox(size: size, childSize: childSize, target: pointer, verticalOffset: 18, preferBelow: true);

  @override
  bool shouldRelayout(_LinkHintLayout oldDelegate) => pointer != oldDelegate.pointer;
}

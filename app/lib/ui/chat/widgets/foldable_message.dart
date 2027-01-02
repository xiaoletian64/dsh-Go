// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: MIT
// See THIRD_PARTY_NOTICES.md.

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../../l10n/l10n.dart';
import '../../theme/theme.dart';

/// Clip the actual message layout so Markdown, mentions and secret masking
/// remain identical when expanded. The full body stays available for copying.
class FoldableMessage extends StatefulWidget {
  const FoldableMessage({super.key, required this.lines, required this.child, this.color});

  final int lines;
  final Widget child;
  final Color? color;

  @override
  State<FoldableMessage> createState() => _FoldableMessageState();
}

class _FoldableMessageState extends State<FoldableMessage> {
  bool _expanded = false;
  double _height = 0;

  void _measured(double height) {
    if (mounted && _height != height) setState(() => _height = height);
  }

  @override
  Widget build(BuildContext context) {
    final probe = TextPainter(
      text: TextSpan(text: ' ', style: AppType.chatBody(context)),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    );
    final limit = (probe.preferredLineHeight * widget.lines).ceilToDouble();
    probe.dispose();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRect(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: _expanded ? double.infinity : limit),
            child: OverflowBox(
              fit: OverflowBoxFit.deferToChild,
              alignment: Alignment.topLeft,
              maxHeight: double.infinity,
              child: _Measure(onHeight: _measured, child: widget.child),
            ),
          ),
        ),
        if (_height > limit)
          SelectionContainer.disabled(
            child: TextButton(
              style: TextButton.styleFrom(
                foregroundColor: widget.color,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () => setState(() => _expanded = !_expanded),
              child: Text(_expanded ? context.l10n.commonCollapse : context.l10n.chatTimelineReadMore),
            ),
          ),
      ],
    );
  }
}

class _Measure extends SingleChildRenderObjectWidget {
  const _Measure({required this.onHeight, required super.child});

  final ValueChanged<double> onHeight;

  @override
  RenderObject createRenderObject(BuildContext context) => _MeasureBox(onHeight);
}

class _MeasureBox extends RenderProxyBox {
  _MeasureBox(this.onHeight);

  final ValueChanged<double> onHeight;
  double? _height;

  @override
  void performLayout() {
    super.performLayout();
    final height = size.height;
    if (_height == height) return;
    _height = height;
    WidgetsBinding.instance.addPostFrameCallback((_) => onHeight(height));
  }
}

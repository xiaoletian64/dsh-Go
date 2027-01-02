// The whole-turn fold (DSH Web's foldCompletedTurns, dsh-TUI's settled groups)
// for the native chat list.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

import '../../../l10n/l10n.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../chat_rows.dart';
import '../reply_feel.dart' show isPhoneQueryTool;
import '../turn_summary.dart';
import 'stream_row.dart';
import 'tool_images.dart';

/// 一轮结束后收起的过程:一行安静的摘要,点开在下面按原样列出思考、
/// 工具调用和中间消息,左边一道细线表示"属于这一轮"([StreamThread])。
///
/// ```
/// ✓ 这一轮已完成 · 7 次工具调用 · 1 条消息  ⌄
/// │ ⚛ 思考 · 先看 pubspec…
/// │ ▣ 读取 · lib/main.dart
/// ```
///
/// 用时不写在这里:回答下面的回合脚注已经有了。
///
/// 打开会话时已有的行在列表里是"往上长"的(见 ChatList 的两段 sliver),
/// 直接展开会把摘要行顶上去。这里自己驱动展开动画,每一帧在布局之前把
/// 滚动位置补回长出来的高度:摘要行不动,内容向下展开。上面的内容不够
/// 一屏时滚到顶就停(不留空白),摘要行只上移到顶上内容允许的位置。
class TurnProcess extends StatefulWidget {
  const TurnProcess({
    super.key,
    required this.row,
    required this.buildRow,
    required this.gapBefore,
    this.settle = false,
  });

  final TurnProcessRow row;

  /// 这一轮刚在眼前结束:先按展开的样子出现,再收成摘要。
  final bool settle;

  /// 展开后每一行怎么画(就是列表自己的行)。
  final Widget Function(ChatRow row) buildRow;

  /// 行与行之间的间距(列表的规则)。
  final double Function(ChatRow row, ChatRow? previous) gapBefore;

  @override
  State<TurnProcess> createState() => _TurnProcessState();
}

/// The host reports how a turn ended, not whether its tools fulfilled the user's goal.
(String, IconData) _turnSummary(TurnProcessRow row) {
  var failed = 0;
  var phoneQueries = row.toolCalls > 0;
  for (final tool in _toolsInRows(row.rows)) {
    if (isToolFailure(tool)) failed++;
    if (!isPhoneQueryTool(tool.name)) phoneQueries = false;
  }
  final (status, icon) = switch (row.trace.endReason?.kind) {
    null when row.trace.running => (appL10n.chatGenerating, AppIcons.loading),
    'completed' when phoneQueries => (appL10n.chatPhoneQueries, AppIcons.thisPhone),
    'completed' => (appL10n.chatTurnCompleted, AppIcons.completed),
    'aborted' => (appL10n.commonStopped, AppIcons.stopped),
    'error' => (appL10n.commonFailed, AppIcons.error),
    'max-tokens' => (appL10n.activityTraceOutputLimit, AppIcons.warning),
    'interrupted' => (appL10n.activityTraceEngineRestarted, AppIcons.stopped),
    'blocked' => (appL10n.activityTraceBlocked, AppIcons.warning),
    _ => (appL10n.activityTraceTitle, AppIcons.trajectory),
  };
  late final thoughts = row.rows.whereType<AssistantRow>().where((r) => r.item.reasoning.trim().isNotEmpty).length;
  late final calls = appL10n.chatTurnToolCalls(row.toolCalls);
  final label = [
    status,
    if (row.toolCalls > 0) failed > 0 ? appL10n.chatToolFailures(calls, failed) : calls,
    if (row.messages > 0) appL10n.chatTurnMessages(row.messages),
    if (row.toolCalls == 0 && row.messages == 0 && thoughts > 0) appL10n.chatTurnThoughts(thoughts),
  ].join(' · ');
  return (label, failed > 0 && row.trace.endReason?.isCompleted == true ? AppIcons.warning : icon);
}

String turnProcessLabel(TurnProcessRow row) => _turnSummary(row).$1;

Iterable<ToolChatItem> _toolsInRows(List<ChatRow> rows) sync* {
  for (final row in rows) {
    switch (row) {
      case ToolCallRow(:final item):
        yield item;
      case ToolGroupRow(:final tools):
        yield* tools;
      default:
        break;
    }
  }
}

class _TurnProcessState extends State<TurnProcess> with SingleTickerProviderStateMixin {
  late final AnimationController _reveal = AnimationController(vsync: this, duration: AppMotion.collapse)
    ..addListener(_holdHeader)
    ..addStatusListener((status) {
      // 收完了:把内容从树上拿掉。
      if (status == AnimationStatus.dismissed && mounted) setState(() {});
    });
  late final CurvedAnimation _factor = CurvedAnimation(parent: _reveal, curve: AppMotion.collapseCurve);
  late final Animation<double> _summaryFactor = ReverseAnimation(_factor);

  // 展开时先让出空间再淡入,收起时先淡出再收高度(同 ExpandReveal)。
  late final CurvedAnimation _fade = CurvedAnimation(
    parent: _reveal,
    curve: const Interval(0.3, 1, curve: Curves.easeOut),
  );
  final _body = GlobalKey();

  /// 已经补进滚动位置的高度(内容在动画途中还可能变高,按高度记账)。
  double _held = 0;

  /// Automatic completion follows ChatList's content boundary, without the
  /// title compensation used when the person manually expands the process.
  late bool _settling = widget.settle;
  List<ChatRow>? _settlingTail;

  bool get _open => _reveal.status == AnimationStatus.forward || _reveal.status == AnimationStatus.completed;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _settle();
  }

  @override
  void didUpdateWidget(TurnProcess oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.settle && oldWidget.row.trace.running && _reveal.isDismissed && oldWidget.row.liveTail.isNotEmpty) {
      _settling = true;
      _settlingTail = oldWidget.row.liveTail;
      _settle();
    }
  }

  void _settle() {
    _reveal.duration = AppMotion.of(context, _settling ? AppMotion.standard : AppMotion.collapse);
    if (!_settling || !_reveal.isDismissed) return;
    if (_reveal.duration == Duration.zero) {
      _settling = false;
      _settlingTail = null;
      return;
    }
    // Match the reply action row's reveal: the old process shrinks while
    // its summary and the actions grow by the same progress. Start in this
    // frame, too; a post-frame start would leave the actions one frame ahead.
    _factor.reverseCurve = AppMotion.std.flipped;
    _reveal.value = 1;
    _reveal.reverse().whenCompleteOrCancel(() {
      if (!mounted) return;
      _settling = false;
      _settlingTail = null;
      _factor.reverseCurve = null;
      _reveal.duration = AppMotion.of(context, AppMotion.collapse);
    });
  }

  @override
  void dispose() {
    _fade.dispose();
    _factor.dispose();
    _reveal.dispose();
    super.dispose();
  }

  void _toggle() {
    if (_open) {
      _reveal.reverse();
    } else {
      _reveal.forward();
    }
    setState(() {});
  }

  /// 动画的每一帧(布局之前):在往上长的那段里,把长出来的高度从滚动
  /// 位置里扣掉。内容高度要等第一次布局后才知道,那之前先记着,帧后再补。
  void _holdHeader() {
    if (!mounted || _settling) return;
    final box = _body.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) {
      if (_factor.value > 0) {
        SchedulerBinding.instance.addPostFrameCallback((_) => _holdHeader());
      }
      return;
    }
    final shown = _factor.value * box.size.height;
    final delta = shown - _held;
    if (delta.abs() < 0.01) return;
    _held = shown;
    final sliver = context.findAncestorRenderObjectOfType<RenderSliver>();
    if (sliver == null || sliver.constraints.growthDirection != GrowthDirection.reverse) {
      return;
    }
    final position = Scrollable.maybeOf(context)?.position;
    if (position == null || !position.hasPixels) return;
    position.jumpTo(position.pixels - delta);
  }

  @override
  Widget build(BuildContext context) {
    final (label, icon) = _turnSummary(widget.row);
    final rows = _settlingTail ?? widget.row.rows;
    final open = _open;
    final stripImages = open ? const <ToolImageRef>[] : collectToolImageRefs(_toolsInRows(rows));

    final header = StreamRowFrame(
      onTap: _toggle,
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              button: true,
              expanded: open,
              label: label,
              excludeSemantics: true,
              onTap: _toggle,
              child: Row(
                children: [
                  StreamLead(
                    child: widget.row.trace.running && !MediaQuery.disableAnimationsOf(context)
                        ? SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 1.6,
                              color: DshColors.of(context).textTertiary,
                            ),
                          )
                        : Icon(
                            icon,
                            size: 18,
                            color: icon == AppIcons.warning
                                ? DshColors.of(context).warning
                                : DshColors.of(context).textTertiary,
                          ),
                  ),
                  const SizedBox(width: StreamRow.gap),
                  Expanded(
                    child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: StreamRow.label(context)),
                  ),
                ],
              ),
            ),
          ),
          if (stripImages.isNotEmpty) ...[const SizedBox(width: 8), ToolImageStrip(images: stripImages)],
          const SizedBox(width: 4),
          ExcludeSemantics(child: StreamChevron(open: open)),
        ],
      ),
    );

    Widget body() => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < rows.length; i++)
          Padding(
            key: ValueKey(rows[i].key),
            padding: EdgeInsets.only(
              top: widget.gapBefore(
                rows[i],
                i > 0
                    ? rows[i - 1]
                    : _settlingTail == null
                    ? null
                    : widget.row,
              ),
            ),
            child: widget.buildRow(rows[i]),
          ),
      ],
    );
    if (_settling) {
      // Keep the running rows' width and spacing until they disappear. Adding
      // the expanded thread's indent/padding would change their height at t=0.
      // The emerging summary becomes interactive when this brief handoff ends.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_settlingTail != null)
            IgnorePointer(child: header)
          else
            SizeTransition(
              sizeFactor: _summaryFactor,
              alignment: AlignmentDirectional.topCenter,
              child: FadeTransition(
                opacity: _summaryFactor,
                child: IgnorePointer(child: header),
              ),
            ),
          SizeTransition(
            sizeFactor: _factor,
            alignment: AlignmentDirectional.topCenter,
            child: FadeTransition(
              opacity: _fade,
              child: KeyedSubtree(key: _body, child: body()),
            ),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        header,
        if (_reveal.status != AnimationStatus.dismissed)
          SizeTransition(
            sizeFactor: _factor,
            alignment: AlignmentDirectional.topCenter,
            child: FadeTransition(
              opacity: _fade,
              child: Padding(
                key: _body,
                padding: const EdgeInsets.only(top: 4, bottom: 4),
                child: StreamThread(child: body()),
              ),
            ),
          ),
      ],
    );
  }
}

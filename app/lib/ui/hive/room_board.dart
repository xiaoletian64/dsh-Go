// A room's tasks, pinned over what is said in it. One line each: how far, what, who. A
// tap opens one: its steps, what came of it, and a line to add a word for whoever does
// it, or whom to give it to while nobody has it.

import 'dart:async';
import 'dart:math';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/hive_state.dart';
import '../common/expand_reveal.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'hive_bits.dart';
import 'hive_doing.dart';
import 'hive_map.dart' show HiveTint;
import 'room_made.dart';

class RoomBoard extends StatefulWidget {
  const RoomBoard({
    super.key,
    required this.room,
    required this.model,
    required this.now,
    this.most,
    this.folded = false,
  });

  final HiveRoom room;
  final HiveModel model;
  final int now;

  /// The tallest its list gets; by default under half the page, so the talk stays in view.
  final double? most;

  /// Starts as one line that says how far things are, so the talk has the page; a tap opens it.
  final bool folded;

  @override
  State<RoomBoard> createState() => _RoomBoardState();
}

class _RoomBoardState extends State<RoomBoard> {
  late bool _folded = widget.folded;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context), room = widget.room, tasks = room.view.tasks.values.toList();
    if (tasks.isEmpty) return const SizedBox.shrink();
    final quiet = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    // Never more than half of the page: the talk stays in view.
    final most =
        widget.most ?? MediaQuery.sizeOf(context).height * (MediaQuery.viewInsetsOf(context).bottom > 0 ? 0.2 : 0.42);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: HivePane(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: feelTap(() => setState(() => _folded = !_folded)),
              child: Semantics(
                button: true,
                expanded: !_folded,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(15, 11, 15, 9),
                  child: Column(
                    spacing: 8,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              l10n.roomBoard,
                              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          Text(l10n.roomProgress(tasks.length, room.done), style: quiet),
                          const SizedBox(width: 6),
                          AnimatedRotation(
                            turns: _folded ? 0 : 0.25,
                            duration: AppMotion.of(context, AppMotion.standard),
                            curve: AppMotion.glide,
                            child: Icon(AppIcons.disclosure, size: 12, color: DshColors.of(context).textTertiary),
                          ),
                        ],
                      ),
                      HiveSegments(room.view),
                      // Folded, it still says what is going on now.
                      ExpandReveal(
                        open: _folded,
                        child: Builder(
                          builder: (context) {
                            final (status, mine) = roomStatus(l10n, room, widget.model, widget.now);
                            return Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: Text(
                                status,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: mine ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
                                  fontWeight: mine ? FontWeight.w600 : null,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            ExpandReveal(
              open: !_folded,
              child: RoomTaskList(room: room, model: widget.model, now: widget.now, most: most),
            ),
          ],
        ),
      ),
    );
  }
}

/// The tasks one under another, each opening to its steps and what can be done about it, and
/// a line to add one. Scrolls once it is taller than [most].
class RoomTaskList extends StatefulWidget {
  const RoomTaskList({super.key, required this.room, required this.model, required this.now, required this.most});

  final HiveRoom room;
  final HiveModel model;
  final int now;
  final double most;

  @override
  State<RoomTaskList> createState() => _RoomTaskListState();
}

class _RoomTaskListState extends State<RoomTaskList> {
  String? _open;
  bool _adding = false;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context), room = widget.room, tasks = room.view.tasks.values.toList();
    final laterChanges = _laterChanges(room);
    final quiet = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.most),
      child: SingleChildScrollView(
        key: ValueKey((room.source.host, room.source.view.id, room.id)),
        padding: const EdgeInsets.only(bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final task in tasks) ...[
              _TaskRow(
                key: ValueKey(task.id),
                task: task,
                sourcesChanged: laterChanges.containsKey(task.id),
                room: room,
                at: widget.model.cells[room.cells[task.who]],
                now: widget.now,
                onTap: () => setState(() => _open = _open == task.id ? null : task.id),
              ),
              ExpandReveal(
                key: ValueKey('${task.id}+'),
                open: _open == task.id,
                child: _More(task: task, room: room, laterChanges: laterChanges[task.id] ?? const {}),
              ),
            ],
            if (room.source.watch case final watch?)
              Padding(
                padding: const EdgeInsets.fromLTRB(15, 4, 15, 4),
                child: _adding
                    ? HiveInput(
                        height: 36,
                        autofocus: true,
                        hint: l10n.roomNewTask,
                        onSend: (text) async {
                          final added = await hiveTry(context, () => watch.addTask(room.id, text));
                          if (added && mounted) setState(() => _adding = false);
                          return added;
                        },
                      )
                    : GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: feelTap(() => setState(() => _adding = true)),
                        child: Semantics(
                          button: true,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Row(
                              spacing: 9,
                              children: [
                                Icon(AppIcons.add, size: 16, color: DshColors.of(context).textTertiary),
                                Text(l10n.roomAddTask, style: quiet),
                              ],
                            ),
                          ),
                        ),
                      ),
              ),
          ],
        ),
      ),
    );
  }
}

/// The member reports its checks. Only the file chips below come from the Host's file lookup.
extension on RoomTask {
  Iterable<String> _reported(String key) => switch (report?[key]) {
    final List entries => entries.whereType<String>(),
    _ => const [],
  };

  Iterable<({String name, String state})> get _checks sync* {
    if (report?['checks'] case final List checks) {
      for (final check in checks) {
        if (check case {'name': final String name, 'state': final String state}) {
          yield (name: name, state: state);
        }
      }
    }
  }

  bool get _needsReview =>
      filesPredatingTask.isNotEmpty ||
      _reported('remaining').isNotEmpty ||
      _checks.any((check) => check.state != 'passed');
}

// Members report their own paths. Compare only explicit changes to the same file
// in the same workspace, including sources named by a task's direct prerequisites.
Map<String, Set<String>> _laterChanges(HiveRoom room) {
  final tasks = room.view.tasks;
  final latest = <(String, String, String), int>{};
  Iterable<(String, String, String)> paths(RoomTask task) sync* {
    final seat = room.view.seats[task.who] ?? room.view.formerSeats[task.who];
    if (seat == null || seat.node.isEmpty) return;
    final cwd = seat.cwd ?? (seat.node == room.source.view.id ? room.view.cwd : null);
    if (cwd == null || cwd.isEmpty) return;
    for (final path in task._reported('changed')) {
      if (path.isNotEmpty) yield (seat.node, cwd, path);
    }
  }

  for (final task in tasks.values) {
    if (task.state != RoomTaskState.done) continue;
    for (final path in paths(task)) {
      latest[path] = max(latest[path] ?? 0, task.time);
    }
  }
  final changes = <String, Set<String>>{};
  if (latest.isEmpty) return changes;
  for (final task in tasks.values) {
    if (task.state != RoomTaskState.done || (task._checks.isEmpty && task.made.isEmpty)) continue;
    for (final id in [task.id, ...task.needs]) {
      final source = tasks[id];
      if (source == null) continue;
      for (final path in paths(source)) {
        if ((latest[path] ?? 0) > task.time) (changes[task.id] ??= {}).add(path.$3);
      }
    }
  }
  return changes;
}

class _TaskRow extends StatelessWidget {
  const _TaskRow({
    super.key,
    required this.task,
    required this.sourcesChanged,
    required this.room,
    required this.at,
    required this.now,
    required this.onTap,
  });

  final RoomTask task;
  final bool sourcesChanged;
  final HiveRoom room;

  /// Whoever has it.
  final HiveCell? at;
  final int now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context), scheme = theme.colorScheme, seat = room.view.seats[task.who];
    final waits = task.needs
        .map((id) => room.view.tasks[id])
        .nonNulls
        .where((each) => each.state != RoomTaskState.done);
    final done = task.state == RoomTaskState.done, mine = task.state == RoomTaskState.need;
    final review = done && (task._needsReview || sourcesChanged);
    final state = switch (task.state) {
      RoomTaskState.done => review ? l10n.roomReportReview : hiveAgo(l10n, task.time, now),
      RoomTaskState.need => l10n.roomYourCall,
      RoomTaskState.doing when task.step > 0 && at?.still == null => '${task.step}/${task.steps.length}',
      RoomTaskState.doing => hiveNowText(l10n, at, now) ?? l10n.hiveBusy,
      RoomTaskState.open => waits.isEmpty ? l10n.roomNobody : l10n.roomWaitsFor(waits.first.title),
    };
    return InkWell(
      onTap: feelTap(onTap),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 6),
        child: Row(
          spacing: 9,
          children: [
            _Check(task),
            Expanded(
              child: Text(
                task.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(color: done ? DshColors.of(context).textTertiary : null),
              ),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 150),
              child: Text(
                state,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: AppType.tabular(
                  theme.textTheme.bodySmall!.copyWith(
                    color: mine || review ? scheme.primary : scheme.onSurfaceVariant,
                    fontWeight: mine ? FontWeight.w600 : null,
                  ),
                ),
              ),
            ),
            if (seat != null) HiveGlyph(seat.agent, name: seat.label, size: 16),
          ],
        ),
      ),
    );
  }
}

/// How far a task is, as a ring: dashed while nobody has it.
class _Check extends StatelessWidget {
  const _Check(this.task);

  final RoomTask task;

  @override
  Widget build(BuildContext context) {
    final tint = HiveTint.of(context);
    return TweenAnimationBuilder<double>(
      tween: Tween(end: task.progress),
      duration: AppMotion.of(context, AppMotion.slow),
      curve: AppMotion.glide,
      builder: (context, value, _) => CustomPaint(
        size: const Size.square(16),
        painter: _CheckPainter(
          task.state,
          value,
          tint,
          DshColors.of(context).textTertiary,
          Theme.of(context).colorScheme.primary,
        ),
      ),
    );
  }
}

class _CheckPainter extends CustomPainter {
  _CheckPainter(this.state, this.part, this.tint, this.faint, this.accent);

  final RoomTaskState state;
  final double part;
  final HiveTint tint;
  final Color faint;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final ring = Rect.fromCircle(center: size.center(Offset.zero), radius: size.width / 2 - 0.9);
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.7
      ..strokeCap = StrokeCap.round;
    if (state == RoomTaskState.open) {
      line.color = faint;
      for (var i = 0; i < 10; i++) {
        canvas.drawArc(ring, i * pi / 5, pi / 10, false, line);
      }
      return;
    }
    if (part < 1) canvas.drawOval(ring, line..color = faint.withValues(alpha: 0.35));
    if (part > 0) canvas.drawArc(ring, -pi / 2, pi * 2 * part, false, line..color = tint.honey);
    if (state == RoomTaskState.done) {
      final at = size.width / 20;
      canvas.drawPath(
        Path()
          ..moveTo(6.4 * at, 10.2 * at)
          ..lineTo(8.9 * at, 12.7 * at)
          ..lineTo(13.5 * at, 7.6 * at),
        line..color = tint.honey,
      );
    } else if (state == RoomTaskState.need) {
      line.color = accent;
      canvas
        ..drawLine(size.center(const Offset(0, -3.4)), size.center(const Offset(0, 0.6)), line)
        ..drawLine(size.center(const Offset(0, 3.4)), size.center(const Offset(0, 3.45)), line);
    }
  }

  @override
  bool shouldRepaint(_CheckPainter old) => old.state != state || old.part != part || old.tint != tint;
}

class _Report extends StatelessWidget {
  const _Report(this.task);

  final RoomTask task;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context);
    final style = theme.textTheme.bodySmall;
    String label(String state) => switch (state) {
      'passed' => l10n.roomReportPassed,
      'failed' => l10n.roomReportFailed,
      'skipped' => l10n.roomReportSkipped,
      _ => l10n.roomReportReview,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        Text(l10n.roomReportMember, style: theme.textTheme.labelMedium),
        if (task.report?['summary'] case final String summary when summary != task.result) Text(summary, style: style),
        for (final check in task._checks)
          Text(
            '${label(check.state)} · ${check.name}',
            style: check.state == 'failed' ? style?.copyWith(color: theme.colorScheme.error) : style,
          ),
        for (final item in task._reported('remaining')) Text('${l10n.roomReportRemaining} · $item', style: style),
        for (final path in task._reported('changed')) Text('${l10n.roomReportChanged} · $path', style: style),
      ],
    );
  }
}

class _More extends StatelessWidget {
  const _More({required this.task, required this.room, required this.laterChanges});

  final Set<String> laterChanges;

  final RoomTask task;
  final HiveRoom room;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context), watch = room.source.watch, seat = room.view.seats[task.who];
    final quiet = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final name = seat == null ? '' : hiveSeatName(seat), since = task.since;
    return Padding(
      padding: const EdgeInsets.fromLTRB(40, 2, 15, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          if (task.steps.isNotEmpty) HiveSteps(task),
          if (task.details case final details? when task.state != RoomTaskState.done)
            Text(details, maxLines: 6, overflow: TextOverflow.ellipsis, style: quiet),
          if (task.result case final result? when headlineOf(result).isNotEmpty)
            Text(headlineOf(result), maxLines: 3, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodySmall),
          if (task.filesPredatingTask.isNotEmpty) ...[
            Text(l10n.hiveReportOlderOutput, style: TextStyle(color: theme.colorScheme.primary)),
            for (final path in task.filesPredatingTask) Text(path, style: quiet),
          ],
          if (laterChanges.isNotEmpty) ...[
            Text(l10n.hiveReportLaterChange, style: TextStyle(color: theme.colorScheme.primary)),
            for (final path in laterChanges) Text(path, style: quiet),
          ],
          if (task.report?.isNotEmpty == true) _Report(task),
          if (task.made.isNotEmpty) RoomMadeChips(room: room, task: task, most: 3),
          if (task.state == RoomTaskState.done && since != null)
            Text(l10n.roomTook(name, max(1, (task.time - since) ~/ 60000)), style: quiet),
          if (watch != null && task.state == RoomTaskState.done && (task.report != null || task.made.isNotEmpty))
            HiveInput(
              height: 36,
              hint: l10n.roomReportNewReview,
              onSend: (text) =>
                  hiveTry(context, () => watch.addTask(room.id, l10n.roomReportReviewTask(task.id, text))),
            ),
          if (watch != null && task.state == RoomTaskState.open)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 10,
              runSpacing: 8,
              children: [
                Text(l10n.roomGiveTo, style: quiet),
                for (final each in room.view.seats.values)
                  if (room.view.held(each.id) == null)
                    Semantics(
                      button: true,
                      label: hiveSeatName(each),
                      child: GestureDetector(
                        onTap: () {
                          Feel.tap();
                          unawaited(hiveTry(context, () => watch.assign(room.id, task.id, each.id)));
                        },
                        child: HiveMark(each.agent, name: each.label, size: 26),
                      ),
                    ),
              ],
            ),
          if (watch != null && task.state == RoomTaskState.doing && seat != null)
            HiveInput(
              height: 36,
              hint: l10n.roomAddTo(name),
              onSend: (text) =>
                  hiveTry(context, () => watch.say(room.id, l10n.roomAbout(task.title, text), to: seat.id)),
            ),
        ],
      ),
    );
  }
}

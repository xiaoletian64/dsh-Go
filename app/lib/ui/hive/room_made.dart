// What the tasks of a room produced. Whoever finishes a task names the files that are its
// result; they are named under the line that says the task is done, and all of them are at
// the room's side. A tap shows one, read from the Host that holds it.
//
// ```
//        ◉ Codex 做完了「写调研」
//      ▤ plain-language.md  ▤ 03-relay-tunnels.md  +3
// ```

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../state/artifacts.dart' show artifactKindOf;
import '../../state/hive_state.dart';
import '../chat/artifact_preview.dart' show openPreview;
import '../chat/widgets/artifact_card.dart' show artifactIcon;
import '../common/app_sheet.dart';
import '../common/smooth_size.dart';
import '../theme/theme.dart';
import 'hive_bits.dart';
import 'room_made_page.dart';

/// What a file is called, off its [path].
String madeName(String path) => path.split(RegExp(r'[/\\]')).last;

/// What [task] made, by name; [most] of them and how many more.
class RoomMadeChips extends StatelessWidget {
  const RoomMadeChips({super.key, required this.room, required this.task, this.most, this.centred = false});

  final HiveRoom room;
  final RoomTask task;

  /// How many are named before the rest is a number; null: all.
  final int? most;
  final bool centred;

  @override
  Widget build(BuildContext context) {
    final made = task.made, shown = most == null ? made : made.take(most!).toList();
    if (made.isEmpty) return const SizedBox.shrink();
    return Wrap(
      alignment: centred ? WrapAlignment.center : WrapAlignment.start,
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final each in shown) _MadeChip(room: room, task: task, made: each),
        if (shown.length < made.length)
          HiveChip(
            label: '+${made.length - shown.length}',
            onTap: () => unawaited(
              showAppSheet<void>(
                context,
                isScrollControlled: true,
                builder: (context) => SafeArea(
                  top: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SheetHeader(task.title, maxLines: 2),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                        child: RoomMadeChips(room: room, task: task),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// One file, by the kind it is and its name; a tap shows it. One out of reach says where it is.
class _MadeChip extends StatelessWidget {
  const _MadeChip({required this.room, required this.task, required this.made});

  final HiveRoom room;
  final RoomTask task;
  final RoomMade made;

  @override
  Widget build(BuildContext context) {
    final watch = made.here ? room.source.watch : null;
    final chip = HiveChip(
      label: madeName(made.path),
      faint: watch == null,
      icon: artifactIcon(artifactKindOf(made.path)),
      onTap: watch == null
          ? null
          : () {
              CardOrigin.remember(context, radius: AppShape.sm, solid: true);
              unawaited(showRoomMade(context, room, watch, task, made));
            },
    );
    // Over the chip, not a notice at the page's foot: it may be in a sheet, which covers that.
    return watch == null
        ? Tooltip(message: context.l10n.hiveFilesElsewhere, triggerMode: TooltipTriggerMode.tap, child: chip)
        : chip;
  }
}

/// Shows one thing [task] made, read through [watch].
Future<void> showRoomMade(BuildContext context, HiveRoom room, HiveWatch watch, RoomTask task, RoomMade made) =>
    openPreview(context, RoomMadePage(room: room, watch: watch, task: task, made: made));

/// Every file the tasks of [room] made, the latest first; a few, and the rest when asked.
class RoomMadeList extends StatefulWidget {
  const RoomMadeList({super.key, required this.room});

  final HiveRoom room;

  static bool has(HiveRoom room) => room.view.allTasks.values.any((task) => task.made.isNotEmpty);

  @override
  State<RoomMadeList> createState() => _RoomMadeListState();
}

class _RoomMadeListState extends State<RoomMadeList> {
  static const _few = 8;
  bool _all = false;

  @override
  Widget build(BuildContext context) {
    final room = widget.room, tasks = room.latestTasksFirst;
    final made = [
      for (final task in tasks)
        for (final each in task.made) (task, each),
    ];
    return SmoothSize(
      duration: AppMotion.of(context, AppMotion.collapse),
      curve: AppMotion.collapseCurve,
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final (task, each) in _all ? made : made.take(_few)) _MadeChip(room: room, task: task, made: each),
          if (!_all && made.length > _few)
            HiveChip(label: '+${made.length - _few}', onTap: () => setState(() => _all = true)),
        ],
      ),
    );
  }
}

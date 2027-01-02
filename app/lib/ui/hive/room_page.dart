// A room: what its members say and settle down the page, and under it what goes on right now,
// what waits for the person, and the line they write on. On a phone the rest of what there is
// to know about it is a pull to the left away; on a wide page its tasks stand beside the talk.
//
// ```
//  (‹) (⬡ 登录重构                 )      (✳◎🐋)     room_header.dart
//        3 个 Agent
//
//   ◎ Codex                                          room_talk.dart, room_rows.dart
//   找到了：连点两次会发出两个请求。
//   看原文 · 197 字 ⌄
//                         ( 好，先发测试版。 )
//
//   ( ⬡ Codex  编辑 login_test.dart  +1 ⌃ ) (■)      room_dock.dart
//   ( +  对大家说…                      ↑ )          room_composer.dart
// ```

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show HiveWatch;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/this_computer.dart';
import '../../desktop/ui/file_drop_overlay.dart';
import '../../l10n/l10n.dart';
import '../../state/hive_state.dart';
import '../../state/hive_talk_style.dart';
import '../chat/widgets/notice_row.dart' show ErrorBanner;
import '../common/empty_view.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';
import 'hive_ask.dart';
import 'hive_bits.dart';
import 'hive_front.dart';
import 'hive_items.dart';
import 'hive_page.dart' show HivePage, hiveClockProvider;
import 'hive_panel.dart' show openHiveSession;
import 'hive_question.dart';
import 'room_board.dart';
import 'room_composer.dart';
import 'room_dock.dart';
import 'room_header.dart';
import 'room_members.dart';
import 'room_side.dart';
import 'room_talk.dart';

class RoomPage extends ConsumerStatefulWidget {
  const RoomPage({super.key, required this.room});

  final String room;

  static Route<void> route(String room) => MaterialPageRoute<void>(builder: (_) => RoomPage(room: room));

  @override
  ConsumerState<RoomPage> createState() => _RoomPageState();
}

// Keep the same controls across layout changes, but never between rooms.
class _RoomControls {
  final draft = RoomDraft();
  String? sendError;
  final talk = GlobalKey(), side = GlobalKey<RoomSideSheetState>(), dial = GlobalKey();
}

class _RoomPageState extends ConsumerState<RoomPage> with HiveVisibility<RoomPage> {
  late String _selected = widget.room;
  (HiveWatch, String)? _remembered;
  Timer? _clock;
  final _rooms = <(String, String, String?, Object?), _RoomControls>{};
  late _RoomControls _controls;
  RoomDraft get _draft => _controls.draft;

  @override
  void didUpdateWidget(RoomPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.room != oldWidget.room) _selected = widget.room;
  }

  @override
  void onHiveVisibilityChanged() {
    _clock?.cancel();
    if (!hiveVisible) _remembered = null;
    if (hiveVisible) _clock = Timer.periodic(const Duration(seconds: 10), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _clock?.cancel();
    for (final room in _rooms.values) {
      room.draft.dispose();
    }
    super.dispose();
  }

  void _sayTo(String? seat) {
    setState(() => _draft.to = seat);
    _draft.composer.currentState?.focus();
  }

  void _left(String seat) {
    if (mounted && _draft.to == seat && _draft.text.isEmpty && _draft.files.isEmpty) {
      setState(() => _draft.to = null);
    }
  }

  /// Into [cell]'s own conversation, laid over this room: the room stays as it is to come back to.
  void _enter(HiveModel model, HiveRoom room, HiveCell cell) {
    if (cell.isYou || model.devices.length <= cell.device || cell.device < 0) return;
    unawaited(openHiveSession(ref, Navigator.of(context), model, cell, from: room.view.title));
  }

  Future<void> _members(HiveRoom room) async {
    final draft = _draft;
    final picked = await showRoomMembers(context, room: room, onSeatRemoved: _left);
    if (picked == null || !mounted || draft != _draft) return;
    if (picked.deleted) return unawaited(Navigator.of(context).maybePop());
    if (picked.enter case final target?) return _enter(target.model, room, target.cell);
    _sayTo(picked.sayTo);
  }

  @override
  Widget build(BuildContext context) => HiveInFront(room: _selected, child: _body(context));

  Widget _body(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context), size = MediaQuery.sizeOf(context);
    final model = ref.watch(hiveProvider), room = model.room(_selected), now = ref.read(hiveClockProvider)();
    if (room == null) {
      return AppPage.list(
        title: '',
        children: [EmptyView(title: l10n.agentSettingsUnavailable)],
      );
    }
    final remote = remoteRoomWriter(ref, model, room);
    final watch = room.source.watch, wide = size.width >= HivePage.wideMin;
    // A Remote neighbour has no direct watch. Keep the draft through a
    // tunnel reconnect, scoped to the account that selected the recipient.
    final account = remote == null ? null : ref.read(thisComputerProvider).remoteAccount;
    final owner = account == null
        ? watch?.roomOwner
        : (account.serverUrl, account.provider, account.account, account.hostDeviceId);
    final scope = (room.source.view.id, room.id, remote?.id, owner);
    _controls = _rooms.putIfAbsent(scope, _RoomControls.new);
    if (hiveVisible && room.source.direct && watch != null && _remembered != (watch, room.id)) {
      _remembered = (watch, room.id);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && hiveVisible && _remembered == (watch, room.id)) watch.preferRoom(room.id);
      });
    }
    final tabs = model.rooms.length < 2
        ? null
        : _RoomTabs(
            key: ValueKey((room.id, wide)),
            rooms: model.rooms,
            selected: room,
            wide: wide,
            onPick: (id) => setState(() => _selected = id),
          );
    void enter(HiveCell cell) => _enter(model, room, cell);
    void sendError(String? error) {
      if (_controls.sendError != error) setState(() => _controls.sendError = error);
    }

    final talk = Column(
      children: [
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              RoomTalk(
                key: _controls.talk,
                room: room,
                model: model,
                now: now,
                style: ref.watch(hiveTalkStyleProvider),
                onEnter: enter,
              ),
              // A bottom SnackBar covers the send key. Keep the error within
              // the space left by the keyboard, file tray and room controls.
              if (_controls.sendError case final error?)
                Align(
                  alignment: Alignment.bottomCenter,
                  child: SingleChildScrollView(
                    child: ErrorBanner(
                      message: l10n.roomFailed(error),
                      maxLines: null,
                      onDismiss: () => sendError(null),
                    ),
                  ),
                ),
            ],
          ),
        ),
        // What waits under the talk: work going on, what is held up, the line to write on.
        RoomDock(room: room, model: model, now: now, stuck: model.stuck(room, now), opens: !wide, onOpen: enter),
        HiveAsks(
          asks: hiveAsksOf(model, room: room.id),
          titled: false,
          padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
          onAnswer: (ask, {option, text}) => answerHiveAsk(model, ask, option: option, text: text),
          onAllowForRoom: (ask) => allowHiveAskForRoom(model, ask, room: room),
          onApproveAllOnce: (asks) => approveAllHiveAskViewsOnce(model, asks),
          onOpen: (ask) {
            if (model.cells[ask.cell] case final cell?) enter(cell);
          },
          also: _waits(room, model, enter),
        ),
        if (!room.over && room.away.isNotEmpty)
          Container(
            alignment: AlignmentDirectional.centerStart,
            padding: const EdgeInsets.fromLTRB(20, 2, 20, 6),
            child: Text(
              l10n.roomAway(room.away.map((seat) => hiveSeatName(seat)).join('、')),
              style: theme.textTheme.labelMedium?.copyWith(color: DshColors.of(context).textTertiary),
            ),
          ),
        if (watch != null || remote != null)
          Padding(
            padding: EdgeInsets.fromLTRB(
              12,
              4,
              12,
              10 + (MediaQuery.viewInsetsOf(context).bottom > 0 ? 0 : MediaQuery.paddingOf(context).bottom),
            ),
            child: RoomComposer(
              draft: _draft,
              room: room,
              watch: watch,
              remote: remote,
              onEverybody: () => setState(() => _draft.to = null),
              onSendError: sendError,
            ),
          ),
      ],
    );

    return DesktopDropOverlay(
      enabled: watch != null && room.source.view.attachments != null,
      onDrop: (paths) => unawaited(_draft.composer.currentState?.drop(paths)),
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: dshSystemOverlay(theme.brightness),
        child: HiveBackdrop(
          child: RoomSideSheet(
            key: _controls.side,
            keepOut: _controls.dial,
            side: wide ? null : _about(room, model, now),
            child: Scaffold(
              backgroundColor: Colors.transparent,
              body: SafeArea(
                bottom: false,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: wide ? 16 : AppPage.sideFor(size.width)),
                  child: Column(
                    children: [
                      RoomHeader(
                        room: room,
                        model: model,
                        dial: _controls.dial,
                        to: _draft.to,
                        onTo: _sayTo,
                        onMembers: () => unawaited(_members(room)),
                        onSide: wide ? null : () => _controls.side.currentState?.open(),
                        onManage: wide ? () => unawaited(_members(room)) : null,
                      ),
                      if (!wide && tabs != null) tabs,
                      Expanded(
                        child: !wide
                            ? talk
                            : Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                spacing: 20,
                                children: [
                                  ?tabs,
                                  Expanded(
                                    child: Align(
                                      alignment: Alignment.topCenter,
                                      child: ConstrainedBox(
                                        constraints: const BoxConstraints(maxWidth: AppSpace.readingWidth + 40),
                                        child: talk,
                                      ),
                                    ),
                                  ),
                                  // The tasks beside the talk, all of them in view.
                                  SizedBox(
                                    width: 360,
                                    child: SingleChildScrollView(
                                      padding: const EdgeInsets.only(bottom: 16),
                                      child: RoomBoard(room: room, model: model, now: now, most: double.infinity),
                                    ),
                                  ),
                                ],
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _about(HiveRoom room, HiveModel model, int now) => RoomSide(
    room: room,
    model: model,
    now: now,
    onEnter: (cell) {
      _controls.side.currentState?.close();
      _enter(model, room, cell);
    },
    onSayTo: (seat) {
      _controls.side.currentState?.close();
      _sayTo(seat);
    },
    onSeatRemoved: _left,
    onDeleted: () {
      if (_selected != room.id) return;
      _controls.side.currentState?.close();
      if (mounted) unawaited(Navigator.of(context).maybePop());
    },
  );

  /// What else waits for the person: a choice about a task, and those whose Host does not say
  /// what they ask, which is answered in their own conversation.
  List<HiveItem> _waits(HiveRoom room, HiveModel model, ValueChanged<HiveCell> enter) => [
    for (final cell in model.heldUp(room))
      if (cell.asks.isEmpty) (id: 'held ${cell.id}', child: _HeldUp(cell, onTap: () => enter(cell))),
    if (room.question case final task? when room.source.watch != null)
      (id: 'question ${task.rev}', child: HiveQuestionCard(room: room, task: task, where: task.title)),
  ];
}

/// Only group conversations appear here. A switch reuses the route, so Back
/// returns to the hive and each room keeps its own unsent text and files.
class _RoomTabs extends StatefulWidget {
  const _RoomTabs({super.key, required this.rooms, required this.selected, required this.wide, required this.onPick});

  final List<HiveRoom> rooms;
  final HiveRoom selected;
  final bool wide;
  final ValueChanged<String> onPick;

  @override
  State<_RoomTabs> createState() => _RoomTabsState();
}

class _RoomTabsState extends State<_RoomTabs> {
  double get _extent => widget.wide ? 48 : 156;
  late final _scroll = ScrollController(
    initialScrollOffset: (widget.rooms.indexOf(widget.selected) - 1).clamp(0, widget.rooms.length) * _extent,
    keepScrollOffset: false,
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      width: widget.wide ? 168 : null,
      height: widget.wide ? null : 46,
      child: ListView.builder(
        controller: _scroll,
        scrollDirection: widget.wide ? Axis.vertical : Axis.horizontal,
        itemExtent: _extent,
        itemCount: widget.rooms.length,
        itemBuilder: (context, index) {
          final room = widget.rooms[index];
          final selected = room.id == widget.selected.id;
          return Padding(
            padding: const EdgeInsets.all(2),
            child: Semantics(
              selected: selected,
              child: Tooltip(
                message: '${room.view.title} · ${room.source.name}',
                child: TextButton(
                  key: ValueKey('room-tab-${room.id}'),
                  onPressed: () => widget.onPick(room.id),
                  style: TextButton.styleFrom(
                    alignment: widget.wide ? AlignmentDirectional.centerStart : Alignment.center,
                    backgroundColor: selected ? colors.secondaryContainer : null,
                    foregroundColor: selected ? colors.onSecondaryContainer : colors.onSurfaceVariant,
                    shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusSm),
                  ),
                  child: Text(room.view.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _HeldUp extends StatelessWidget {
  const _HeldUp(this.cell, {required this.onTap});

  final HiveCell cell;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, theme = Theme.of(context);
    return HivePane(
      solid: true,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 16, 12),
        child: Row(
          spacing: 10,
          children: [
            HiveGlyph.of(cell, size: 18),
            Expanded(
              child: Text(
                l10n.roomHeldUp(cell.name),
                style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            Text(
              l10n.roomSee,
              style: theme.textTheme.labelLarge?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

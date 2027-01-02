import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/clipboard_attachments.dart';
import '../../desktop/platform.dart';
import '../../desktop/this_computer.dart';
import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/attachments.dart';
import '../../state/hive_state.dart';
import '../common/app_messenger.dart' show NoticeClearance;
import '../common/pressable.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'hive_bits.dart';
import 'hive_files.dart';

/// Mesh presence alone grants no write access. Match the node seen from
/// this computer with the unique live tunnel advertised by its own host.
RemoteAccountHost? remoteRoomWriter(WidgetRef ref, HiveModel model, HiveRoom room) {
  if (!isDesktop || room.source.direct) return null;
  final node = room.source.view.id;
  final here = model.devices.where((source) => source.host.isThisComputer).firstOrNull;
  if (here == null || !here.view.neighbours.any((n) => n.id == node && n.rooms.containsKey(room.id))) return null;
  final computer = ref.watch(thisComputerProvider);
  final account = computer.remoteAccount;
  if (computer.phase != ThisComputerPhase.ready || account == null || !account.signedIn || account.hostOnly) {
    return null;
  }
  final matching = account.hosts.where((host) => host.roomTextNode == node);
  if (matching.length != 1) return null;
  final host = matching.single;
  return host.online && host.connected && host.roomTextLink?.isNotEmpty == true ? host : null;
}

/// Page-owned so a temporary loss of the room does not discard the draft.
class RoomDraft extends HiveDraft {
  final composer = GlobalKey<RoomComposerState>();
  final files = <DraftAttachment>[];
  String? to;
}

/// The line to write on in a room, as the chat's own is: whom the words are for, the words
/// with what goes along, and sending them. What is not sent yet is kept here.
class RoomComposer extends ConsumerStatefulWidget {
  RoomComposer({
    required this.room,
    required this.watch,
    required this.remote,
    required this.draft,
    required this.onEverybody,
    required this.onSendError,
  }) : super(key: draft.composer);

  final RoomDraft draft;

  final HiveRoom room;
  final HiveWatch? watch;
  final RemoteAccountHost? remote;
  final ValueChanged<String?> onSendError;

  /// The words are for everybody again.
  final VoidCallback onEverybody;

  @override
  ConsumerState<RoomComposer> createState() => RoomComposerState();
}

class RoomComposerState extends ConsumerState<RoomComposer> {
  final _line = FocusNode();
  List<DraftAttachment> get _files => widget.draft.files;

  /// What this Host takes; null: words alone.
  HiveAttachmentLimits? get _limits => widget.watch == null ? null : widget.room.source.view.attachments;

  @override
  void initState() {
    super.initState();
    NoticeClearance.add(context);
  }

  @override
  void dispose() {
    NoticeClearance.remove(context);
    _line.dispose();
    super.dispose();
  }

  void focus() => _line.requestFocus();

  void _add(HiveAttachmentLimits limits, List<DraftAttachment> picked, {String? problem}) {
    final (:ok, problem: said) = admitHiveDrafts(limits, _files, picked, problem: problem);
    if (ok.isNotEmpty) {
      Feel.tick();
      setState(() => _files.addAll(ok));
    }
    if (said != null) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(said)));
  }

  Future<bool> _paste(HiveAttachmentLimits limits) async {
    final room = widget.room.id, big = appL10n.hiveFilesTooBig(hiveFileSize(limits.maxFileBytes));
    final picked = await readDesktopClipboardAttachments(
      ref.read(desktopClipboardProvider),
      limit: limits.maxFiles - _files.length,
      heldBytes: totalAttachmentBytes(_files),
      maxFile: limits.maxFileBytes,
      maxImage: limits.maxFileBytes,
      maxTotal: limits.maxMessageBytes,
      maxCount: limits.maxFiles,
      countLimitMessage: appL10n.hiveFilesTooMany(limits.maxFiles),
      imageLimitMessage: big,
      fileLimitMessage: big,
      totalLimitMessage: big,
    );
    if (picked == null) return false;
    if (mounted && widget.room.id == room) _add(limits, picked.attachments, problem: picked.problem);
    return true;
  }

  /// Files let go of over the page.
  Future<void> drop(List<String> paths) async {
    final limits = _limits, room = widget.room.id;
    if (paths.isEmpty || limits == null) return;
    final big = appL10n.hiveFilesTooBig(hiveFileSize(limits.maxFileBytes));
    final picked = await readAttachmentFilePaths(
      paths,
      limit: limits.maxFiles - _files.length,
      heldBytes: totalAttachmentBytes(_files),
      maxFile: limits.maxFileBytes,
      maxImage: limits.maxFileBytes,
      maxTotal: limits.maxMessageBytes,
      maxCount: limits.maxFiles,
      countLimitMessage: appL10n.hiveFilesTooMany(limits.maxFiles),
      imageLimitMessage: big,
      fileLimitMessage: big,
      totalLimitMessage: big,
    );
    if (mounted && widget.room.id == room) _add(limits, picked.attachments, problem: picked.problem);
  }

  Future<bool> _send(String text) async {
    final draft = widget.draft, files = List.of(_files);
    widget.onSendError(null);
    try {
      if (widget.remote case final remote?) {
        await ref.read(thisComputerProvider.notifier).remoteRoomText(remote, widget.room.id, text, to: draft.to);
        return true;
      }
      await widget.watch!.say(
        widget.room.id,
        text.isEmpty ? context.l10n.hiveFilesOnly : text,
        to: draft.to,
        attachments: [
          for (final file in files)
            (name: file.name, mediaType: file.mediaType ?? 'application/octet-stream', bytes: file.bytes),
        ],
      );
    } on DshException catch (error) {
      if (mounted) widget.onSendError(error.message);
      return false;
    }
    if (files.isNotEmpty) {
      draft.files.removeWhere(files.contains);
      draft.composer.currentState?.setState(() {});
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n, limits = _limits, desk = isDesktop && limits != null;
    // A different device can remove a seat while we're typing. Only an
    // explicit choice of Everybody may turn the directed draft into a post.
    final id = widget.draft.to, view = widget.room.view;
    final to = view.seats[id], expired = id != null && to == null;
    final former = view.formerSeats[id];
    return GlassSurface(
      tier: GlassTier.chrome,
      borderRadius: const BorderRadius.all(Radius.circular(AppShape.xl)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          HiveFileTray(files: _files, onRemove: (file) => setState(() => _files.remove(file))),
          if (expired)
            TextButton.icon(
              onPressed: widget.onEverybody,
              icon: const Icon(AppIcons.close, size: 16),
              label: Text(
                '${l10n.hiveRecipientKey(former == null ? id : hiveSeatName(former))} · ${l10n.viewUiExpired}',
              ),
            ),
          Padding(
            padding: EdgeInsets.fromLTRB(limits == null ? 14 : 7, 7, 7, 7),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                // Pictures and files, where this Host takes them.
                if (limits != null)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(bottom: 2, end: 8),
                    child: HiveAttachKey(
                      limits: limits,
                      held: _files,
                      onPicked: (picked) => setState(() => _files.addAll(picked)),
                    ),
                  ),
                AnimatedSize(
                  duration: AppMotion.of(context, AppMotion.standard),
                  curve: AppMotion.glide,
                  alignment: AlignmentDirectional.centerStart,
                  child: to == null ? const SizedBox(height: 40) : _For(to, onTap: widget.onEverybody),
                ),
                Expanded(
                  child: HiveInput(
                    controller: widget.draft,
                    height: 40,
                    bare: true,
                    focusNode: _line,
                    sendEmpty: _files.isNotEmpty,
                    onDesktopPaste: desk ? () => _paste(limits) : null,
                    hasDesktopClipboardAttachment: desk
                        ? () => ref.read(desktopClipboardProvider).hasAttachment()
                        : null,
                    hint: expired
                        ? l10n.viewUiExpired
                        : hiveSayTo(l10n, to == null ? l10n.hiveEverybody : hiveSeatName(to)),
                    onSend: expired ? null : _send,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 「@ ◉」 before the words for as long as they are for one alone, the hint being gone with the
/// first of them. A tap makes them everybody's again.
class _For extends StatelessWidget {
  const _For(this.seat, {required this.onTap});

  final RoomSeat seat;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), scheme = theme.colorScheme;
    return Pressable(
      onTap: feelTap(onTap),
      semanticLabel: context.l10n.hiveRecipientKey(hiveSeatName(seat)),
      child: Container(
        height: 28,
        margin: const EdgeInsetsDirectional.only(bottom: 6, end: 6),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: ShapeDecoration(
          color: scheme.primary.withValues(alpha: theme.brightness == Brightness.dark ? 0.2 : 0.1),
          shape: const StadiumBorder(),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 3,
          children: [
            Text(
              '@',
              style: theme.textTheme.labelLarge?.copyWith(
                color: scheme.primary,
                fontWeight: FontWeight.w600,
                height: 1.1,
              ),
            ),
            HiveGlyph(seat.agent, name: hiveSeatName(seat), size: 16),
          ],
        ),
      ),
    );
  }
}

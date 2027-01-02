// One file a finished task of a room made, in the app's own file preview. The preview reads
// files through the conversation it is in; around this one the same providers read from the
// Host that holds what the room made, and so do the pages it opens (a picture in a document,
// another result it links to).

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../l10n/l10n.dart';
import '../../state/artifact_files.dart';
import '../../state/artifacts.dart';
import '../../state/hive_made_files.dart';
import '../../state/hive_state.dart';
import '../../state/workspace_state.dart';
import '../chat/artifact_preview.dart';
import '../chat/preview/preview_origin.dart';
import '../chat/render/markdown_image.dart';

class RoomMadePage extends ConsumerStatefulWidget {
  const RoomMadePage({super.key, required this.room, required this.watch, required this.task, required this.made});

  final HiveRoom room;
  final HiveWatch watch;
  final RoomTask task;
  final RoomMade made;

  @override
  ConsumerState<RoomMadePage> createState() => _RoomMadePageState();
}

class _RoomMadePageState extends ConsumerState<RoomMadePage> {
  late final HiveMadeOrigin _origin;

  /// The pictures in a document, kept until the file is read again.
  late CachedImageReader _pictures;
  late final StreamSubscription<DshWorkspaceWatchFrame> _changes;

  @override
  void initState() {
    super.initState();
    _origin = ref.read(hiveMadeOpenerProvider)(
      watch: widget.watch,
      host: widget.room.source.view.id,
      room: widget.room.id,
      task: widget.task,
      made: widget.made,
    );
    _pictures = CachedImageReader(ArtifactImageReader(_origin.files));
    _changes = _origin.source.watch(_origin.artifact.path).listen((frame) {
      if (frame is! DshWorkspaceWatchChange) return;
      setState(() => _pictures = CachedImageReader(ArtifactImageReader(_origin.files)));
    });
  }

  @override
  void dispose() {
    unawaited(_changes.cancel());
    _origin.close();
    super.dispose();
  }

  /// The preview has a `/` before a path that is relative to where the member works.
  String _hostPath(String path) =>
      _origin.artifact.path == widget.made.path || widget.task.made.any((each) => each.path == path)
      ? path
      : path.substring(1);

  /// What the page opens in turn: another result with an origin of its own, as from its chip;
  /// what belongs to this one (a picture in a document) through this one.
  void _show(ProviderContainer container, Widget page) {
    final listed = page is ArtifactPreviewPage && page.gallery == null ? _origin.listedAt(page.artifact.path) : null;
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => listed != null
              ? RoomMadePage(room: widget.room, watch: widget.watch, task: widget.task, made: listed)
              : UncontrolledProviderScope(container: container, child: _within(container, page)),
        ),
      ),
    );
  }

  Widget _within(ProviderContainer container, Widget page, {String? note}) => PreviewHost(
    show: (page) => _show(container, page),
    child: PreviewOrigin(refresh: _origin.refresh, hostPath: _hostPath, note: note, child: page),
  );

  @override
  Widget build(BuildContext context) => ProviderScope(
    overrides: [
      artifactFilesProvider.overrideWithValue(_origin.files),
      workspaceSourceProvider.overrideWith((ref, _) => _origin.source),
      // It reads through [artifactFilesProvider], but the app's own one.
      workspaceImageReaderProvider.overrideWithValue(_pictures),
    ],
    child: ListenableBuilder(
      listenable: Listenable.merge([_origin.state, _origin.size]),
      builder: (context, _) {
        final l10n = context.l10n, artifact = _origin.artifact;
        return _within(
          ProviderScope.containerOf(context, listen: false),
          ArtifactPreviewPage(
            sessionId: _origin.sessionId,
            artifact: Artifact(
              path: artifact.path,
              origin: artifact.origin,
              turn: artifact.turn,
              description: artifact.description,
              bytes: _origin.size.value ?? artifact.bytes,
            ),
          ),
          note: switch (_origin.state.value) {
            (changed: true, mtimeMs: final ms?) => l10n.roomMadeChanged(
              // The time stays in one piece where the line has to break.
              DateFormat.MMMd(l10n.localeName)
                  .add_Hm()
                  .format(DateTime.fromMillisecondsSinceEpoch(ms))
                  .replaceAll(' ', '\u00A0'),
            ),
            _ => null,
          },
        );
      },
    ),
  );
}

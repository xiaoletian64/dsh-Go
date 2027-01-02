// What a tap on an attached file does: the app's own preview, or another app for what it can't show.

import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../../state/android_features.dart' show operatingSystemProvider;
import '../../../state/artifact_files.dart';
import '../../../state/artifacts.dart';
import '../../../state/connection_state.dart';
import '../../../state/held_file.dart';
import '../../../state/workspace_state.dart';
import '../../../ui_config/ui_config_source.dart' show DshUiRemoteHost, dshHomeFromSkillPath;
import '../artifact_preview.dart';
import '../preview/preview_origin.dart';
import '../render/markdown_image.dart';

Artifact _attached(String path, int? bytes) {
  final file = Artifact(path: path, origin: ArtifactOrigin.linked, turn: 0, bytes: bytes);
  // Where it is kept says nothing to a person; what it is does.
  return Artifact(path: path, origin: file.origin, turn: 0, bytes: bytes, description: file.typeLabel);
}

Future<void> _show(
  BuildContext context,
  ArtifactFiles files,
  String sessionId,
  Artifact artifact,
  Widget Function() page,
) async {
  if (artifactPreviewable(artifact, officeToPdf: files.canConvertOffice)) return openPreview(context, page());
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    await files.open(sessionId, artifact);
  } catch (error) {
    messenger?.showSnackBar(SnackBar(content: Text(artifactErrorText(error))));
  }
}

/// Opens the file at [path] on the Host of [sessionId].
Future<void> openSessionFile(BuildContext context, String sessionId, String path, {int? bytes}) {
  final files = ProviderScope.containerOf(context, listen: false).read(artifactFilesFor(sessionId));
  final artifact = _attached(path, bytes);
  return _show(
    context,
    files,
    sessionId,
    artifact,
    () => ArtifactPreviewPage(sessionId: sessionId, artifact: artifact),
  );
}

/// Where DSH keeps a sent file under its [home] (`storedFilePath` in dsh-attachment-local). The
/// engine reads images by reference but has no such call for files, only the path the agent gets.
String storedAttachmentPath(String home, FileAttachment file) {
  final digest = file.attachmentId!.split(':').last;
  final separator = home.contains(r'\') ? r'\' : '/';
  return [home, 'attachments', 'v1', 'files', digest.substring(0, 2), digest, file.name!].join(separator);
}

/// Opens a [file] sent in the DSH session [sessionId].
Future<void> openSentFile(BuildContext context, String sessionId, FileAttachment file) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final client = ProviderScope.containerOf(context, listen: false).read(activeConnectionProvider).value?.client;
  final host = client == null ? null : DshUiRemoteHost(client);
  // A Host can keep its DSH home elsewhere; the app's own skill tells where.
  final skill = await host?.skillFile(sessionId).then<String?>((path) => path, onError: (Object _) => null);
  final user = host?.userHome ?? '';
  final home =
      (skill == null ? null : dshHomeFromSkillPath(skill)) ??
      (user.isEmpty ? null : '$user${user.contains(r'\') ? r'\' : '/'}.dsh');
  if (!context.mounted) return;
  if (home == null) {
    messenger?.showSnackBar(SnackBar(content: Text(artifactErrorText(const ArtifactError('offline')))));
    return;
  }
  await openSessionFile(context, sessionId, storedAttachmentPath(home, file), bytes: file.bytes);
}

/// Opens a file no session holds. [id] names it among those; [load] gives its bytes.
Future<void> openHeldFile(
  BuildContext context, {
  required String id,
  required String name,
  required int bytes,
  required Future<Uint8List> Function() load,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final cache = await getTemporaryDirectory();
  if (!context.mounted) return;
  final folder = safeArtifactName(id);
  final files = HeldFiles(
    path: '${cache.path}/artifacts/held-$folder/${safeArtifactName(name)}',
    load: load,
    channel: container.read(filesChannelProvider),
    operatingSystem: container.read(operatingSystemProvider),
  );
  final artifact = _attached(files.path, bytes), sessionId = 'held-file:$folder';
  await _show(
    context,
    files,
    sessionId,
    artifact,
    () => HeldFilePage(
      files: files,
      child: ArtifactPreviewPage(sessionId: sessionId, artifact: artifact),
    ),
  );
}

/// The preview of a held file, and the pages it opens in turn: all read through [files].
class HeldFilePage extends StatelessWidget {
  const HeldFilePage({super.key, required this.files, required this.child});

  final HeldFiles files;
  final Widget child;

  @override
  Widget build(BuildContext context) => ProviderScope(
    overrides: [
      artifactFilesProvider.overrideWithValue(files),
      workspaceSourceProvider.overrideWith((ref, _) => HeldFileSource(files)),
      workspaceImageReaderProvider.overrideWithValue(CachedImageReader(ArtifactImageReader(files))),
    ],
    child: PreviewHost(
      show: (page) => unawaited(
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => HeldFilePage(files: files, child: page),
          ),
        ),
      ),
      child: PreviewOrigin(hostPath: (path) => path, child: child),
    ),
  );
}

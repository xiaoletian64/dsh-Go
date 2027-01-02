import 'package:dsh_client/dsh_client.dart';

import '../l10n/l10n.dart';
import 'attachments.dart';

/// File staging and inline pictures share a batch budget. Only pictures
/// consume image slots. Check the current tray again when the picker returns.
({List<DraftAttachment> ok, String? problem}) admitBotDrafts(
  List<DraftAttachment> held,
  PickedAttachments picked,
  DsBotTeam team, {
  required bool files,
  required bool photos,
}) {
  final images = held.where((item) => item.isImage);
  final types = team.imageTypes;
  final imageLimit = team.maxImagesPerMessage ?? maxAttachments;
  final batchLimit = team.maxBatchBytes ?? maxMessageBytes;
  final fileLimit = team.maxFileBytes ?? maxFileBytes;
  var count = images.length;
  var bytes = totalAttachmentBytes(images);
  var total = totalAttachmentBytes(held);
  final accepted = <DraftAttachment>[];
  String? check(DraftAttachment item) {
    final invalid = attachmentProblem(item);
    if (invalid != null) return invalid;
    if (held.length + accepted.length >= maxAttachments) return appL10n.chatAttachmentLimit(maxAttachments);
    if (item.isImage) {
      if (!photos || (types.isNotEmpty && !types.contains(item.mediaType))) return appL10n.chatReadImageFailed;
      if (count >= imageLimit) return appL10n.chatAttachmentLimit(imageLimit);
      if (item.size > (team.maxImageBytes ?? maxImageBytes)) return appL10n.chatImageTooLarge;
      if (bytes + item.size > (team.maxMessageImageBytes ?? maxMessageBytes)) return appL10n.stateChatImagesTooLarge;
    } else {
      if (!files) return appL10n.stateShareFileUnreadable;
      if (item.size > fileLimit) return appL10n.hiveFilesTooBig(formatBytes(fileLimit));
    }
    if (total + item.size > batchLimit) return appL10n.botsBatchTooLarge(formatBytes(batchLimit));
    return attachmentBudgetProblem(total, item);
  }

  var problem = picked.problem;
  for (final item in picked.attachments) {
    if (check(item) case final reason?) {
      problem ??= reason;
      continue;
    }
    accepted.add(item);
    total += item.size;
    if (item.isImage) {
      count++;
      bytes += item.size;
    }
  }
  return (ok: accepted, problem: problem);
}

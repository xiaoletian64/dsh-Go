import '../../l10n/l10n.dart';

/// Short date for a chat: the time today, 昨天, `M月d日` this year, else
/// `yyyy/M/d`.
String searchDateLabel(DateTime at, DateTime now) {
  final local = at.toLocal();
  // Compare calendar dates on a fixed-length day axis, including across DST.
  final today = DateTime.utc(now.year, now.month, now.day);
  final day = DateTime.utc(local.year, local.month, local.day);
  final diff = today.difference(day).inDays;
  if (diff <= 0) return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  if (diff == 1) return appL10n.commonYesterday;
  if (local.year == now.year) return appL10n.monthDay(local);
  return '${local.year}/${local.month}/${local.day}';
}

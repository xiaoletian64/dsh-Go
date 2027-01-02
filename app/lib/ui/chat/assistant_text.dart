/// The text shown by default also bounds automatic translation and speech.
/// Only a deliberate action on the expanded reply can include hidden context.
class AssistantText {
  AssistantText._(this.original, this.reasoning, this.body);

  factory AssistantText(String text, {String reasoning = '', bool streaming = false}) {
    final (original, thought) = _messageParts(text.trimRight(), reasoning.trim(), streaming);
    final end = _contextStart(original);
    return AssistantText._(original, thought, end == null ? original : original.substring(0, end).trimRight());
  }

  final String original;
  final String reasoning;
  final String body;
  bool get hasContext => original.length != body.length;

  // Exact, stand-alone tool closers only. Leave examples inside prose alone.
  static const strayClosers = '</｜｜DSML｜｜ invoke>\n</｜｜DSML｜｜ calls>';
  String get automaticBody => body == strayClosers ? '' : body;

  /// Some providers prepend their reasoning to the text channel as a block.
  /// Only split a leading block. Inline examples and unfinished stored text
  /// remain intact, as does the original transcript used for exports.
  static (String, String) _messageParts(String text, String native, bool streaming) {
    const open = '<thinking>';
    const close = '</thinking>';
    if (!text.startsWith(open)) return (text, native);
    final end = text.indexOf(close, open.length);
    if (end < 0 && !streaming) return (text, native);
    final after = end < 0 ? '' : text.substring(end + close.length);
    if (after.isNotEmpty && !after.startsWith('\n') && !after.startsWith('\r\n')) return (text, native);
    final tagged = text.substring(open.length, end < 0 ? text.length : end).trim();
    final reasoning = native.isEmpty || tagged == native
        ? tagged
        : tagged.isEmpty
        ? native
        : '$native\n\n$tagged';
    // Only drop the block separator. Indentation can mark a code block.
    return (after.replaceFirst(RegExp(r'^(?:\r?\n)+'), ''), reasoning);
  }

  // Some replies echo a complete DSH time annotation after a role boundary,
  // or a runtime snapshot including the working directory. This is still
  // model-authored text: offer the original, never rewrite the transcript.
  static const _snapshotHeader = 'Current runtime context. This snapshot supersedes earlier runtime-context snapshots.';

  // Walk role boundaries in display order. A quote or code example can itself
  // contain a literal role, and must not hide a real echo further down.
  static final _contextToken = RegExp(
    r'^ {0,3}(?<fence>`{3,}|~{3,})(?<info>[^\r\n]*)'
    r'|^(?: {0,3}>| {4}|\t)[^\r\n]*|\\[\\`]'
    r'|(?<ticks>`+)|(?<paragraph>\r?\n[ \t]*\r?\n)'
    r'|(?<prefix>^|(?:[。！？.!?…]|\p{So}[\uFE0E\uFE0F]?\p{Emoji_Modifier}?)[^\S\r\n]+)'
    r'user\s*\(Time sampled while preparing turn \d+, step \d+: '
    r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d(?:\[[^\]\r\n]+\])?\)(?=\s|$)'
    r'|(?<snapshot>^user\r?\n'
    '${RegExp.escape(_snapshotHeader)})',
    multiLine: true,
    unicode: true,
  );

  static int? _contextStart(String text) {
    const cwd = '\nCurrent working directory: "';
    final snapshot = text.contains(_snapshotHeader);
    if (!snapshot && !text.contains('Time sampled while preparing turn ')) return null;
    final directory = snapshot ? text.lastIndexOf(cwd) : -1;
    if (directory != -1 &&
        (text.startsWith(_snapshotHeader) ||
            text.startsWith('<system-reminder>\n$_snapshotHeader') ||
            text.startsWith('<system-reminder>\r\n$_snapshotHeader'))) {
      return 0;
    }
    String? fence;
    var ticks = 0;
    for (final match in _contextToken.allMatches(text)) {
      if (match.namedGroup('fence') case final run?) {
        if (fence == null) {
          fence = run;
          ticks = 0;
        } else if (run.startsWith(fence) && match.namedGroup('info')!.trim().isEmpty) {
          fence = null;
        }
        continue;
      }
      if (fence != null) continue;
      if (match.namedGroup('ticks') case final span?) {
        if (ticks == 0) {
          ticks = span.length;
        } else if (ticks == span.length) {
          ticks = 0;
        }
        continue;
      }
      if (match.namedGroup('paragraph') != null) ticks = 0;
      if (ticks != 0) continue;
      if (match.namedGroup('prefix') case final prefix?) return match.start + prefix.length;
      if (directory >= match.end && match.namedGroup('snapshot') != null) return match.start;
    }
    return null;
  }
}

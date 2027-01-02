import 'package:flutter/widgets.dart' show StringCharacters;

/// [text] on one line, cut with an ellipsis after [max] characters: a name inside a question.
String clipWords(String text, [int max = 40]) {
  final line = text.trim().replaceAll(RegExp(r'\s+'), ' ').characters;
  return line.length <= max ? line.string : '${line.take(max).string.trimRight()}…';
}

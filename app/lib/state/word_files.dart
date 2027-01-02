part of 'sheet_files.dart';

/// Shared DOCX/PPTX text blocks. Links contribute only their visible label.
sealed class OfficeTextBlock {
  const OfficeTextBlock();
}

class SlideHeader extends OfficeTextBlock {
  const SlideHeader(this.number);
  final int number;
}

class WordParagraph extends OfficeTextBlock {
  const WordParagraph(this.text, {this.heading = 0, this.listed = false});
  final String text;
  final int heading;
  final bool listed;
}

class WordTable extends OfficeTextBlock {
  const WordTable(this.grid);
  final SheetGrid grid;
}

final _headingStyle = RegExp(r'^(?:heading|标题)\s*([1-9])$', caseSensitive: false);

List<OfficeTextBlock> parseDocx(Uint8List bytes, {int maxXmlBytes = 16 * 1024 * 1024}) {
  final Uint8List? xml;
  try {
    xml = _Zip(bytes).read('word/document.xml', maxBytes: maxXmlBytes);
  } on archive.ArchiveException {
    throw const SheetFormatException('unreadable Word document');
  } on FormatException {
    throw const SheetFormatException('invalid Word document');
  }
  if (xml == null) throw const SheetFormatException('no Word document');

  final blocks = _officeText(decodeTableText(xml));
  if (blocks.isEmpty) throw const SheetFormatException('no text');
  return blocks;
}

/// Resolve slide order through the presentation, not the ZIP member names.
/// Only internal slide parts are read. Speaker notes and media stay unopened.
List<OfficeTextBlock> parsePptx(Uint8List bytes, {int maxXmlBytes = 16 * 1024 * 1024}) {
  try {
    final zip = _Zip(bytes);
    var remaining = maxXmlBytes;
    String? part(String path) {
      if (remaining <= 0) throw const SheetFormatException('oversized presentation');
      final data = zip.read(path, maxBytes: remaining);
      if (data == null) return null;
      remaining -= data.length;
      return decodeTableText(data);
    }

    final root = _relationships(part('_rels/.rels'), '');
    final presentation =
        root.values.where((r) => r.type.endsWith('/officeDocument')).firstOrNull?.target ?? 'ppt/presentation.xml';
    final xml = part(presentation);
    if (xml == null) throw const SheetFormatException('no presentation');
    final base = presentation.substring(0, presentation.lastIndexOf('/') + 1);
    final rels = _relationships(part('${base}_rels/${presentation.substring(base.length)}.rels'), base);
    final blocks = <OfficeTextBlock>[];
    var inList = false;
    var number = 0;
    for (final tag in _Xml(xml).tags()) {
      if (tag.name == 'sldIdLst') inList = !tag.closing && !tag.selfClosing;
      if (!inList || tag.name != 'sldId' || tag.closing) continue;
      number++;
      final link = rels[tag.attrs['id']];
      if (link == null || !link.type.endsWith('/slide')) continue;
      final slide = part(link.target);
      if (slide == null) continue;
      blocks.add(SlideHeader(number));
      blocks.addAll(_officeText(slide));
    }
    if (blocks.every((block) => block is SlideHeader)) throw const SheetFormatException('no text');
    return blocks;
  } on archive.ArchiveException {
    throw const SheetFormatException('unreadable presentation');
  } on FormatException {
    throw const SheetFormatException('invalid presentation');
  }
}

List<OfficeTextBlock> _officeText(String xml) {
  final blocks = <OfficeTextBlock>[];
  final paragraph = StringBuffer();
  final cell = <String>[];
  var rows = <List<String>>[];
  var row = <String>[];
  var depth = 0;
  var heading = 0;
  var title = false;
  var listed = false;
  var inText = false;
  var skip = 0;
  for (final token in _Xml(xml).tokens()) {
    if (token is _Text) {
      if (inText && skip == 0) paragraph.write(token.text);
      continue;
    }
    final tag = token as _Tag;
    if (skip > 0) {
      if (!tag.selfClosing) skip += tag.closing ? -1 : 1;
      continue;
    }
    if (tag.closing) {
      switch (tag.name) {
        case 'sp':
          title = false;
        case 't':
          inText = false;
        case 'p':
          final text = paragraph.toString().trim();
          if (text.isEmpty) continue;
          if (depth > 0) {
            cell.add(text);
          } else {
            blocks.add(WordParagraph(text, heading: heading, listed: listed));
          }
        case 'tc' when depth == 1:
          row.add(cell.join('\n'));
          cell.clear();
        case 'tr' when depth == 1:
          if (row.isNotEmpty) rows.add(row);
          row = [];
        case 'tbl':
          depth--;
          if (depth == 0 && rows.isNotEmpty) {
            blocks.add(WordTable(SheetGrid(name: '', rows: rows)));
            rows = [];
          }
      }
      continue;
    }
    switch (tag.name) {
      case 'del' || 'moveFrom' || 'drawing' || 'pict' || 'object':
        if (!tag.selfClosing) skip = 1;
      case 'tbl':
        if (!tag.selfClosing) depth++;
      case 'ph':
        title = tag.attrs['type'] == 'title' || tag.attrs['type'] == 'ctrTitle';
      case 'p':
        paragraph.clear();
        heading = title ? 1 : 0;
        listed = false;
      case 'pStyle':
        final style = tag.attrs['val'] ?? '';
        final level = _headingStyle.firstMatch(style)?[1];
        if (level != null) heading = int.parse(level);
        if (style == 'Title') heading = 1;
        if (style.startsWith('ListBullet') || style.startsWith('ListNumber')) listed = true;
      case 'outlineLvl':
        final level = int.tryParse(tag.attrs['val'] ?? '');
        if (level != null && level < 9) heading = level + 1;
      case 'buChar' || 'buAutoNum':
        listed = true;
      case 'numId':
        listed = tag.attrs['val'] != '0';
      case 't':
        inText = !tag.selfClosing;
      case 'tab':
        paragraph.write('\t');
      case 'br' || 'cr':
        paragraph.writeln();
    }
  }
  return blocks;
}

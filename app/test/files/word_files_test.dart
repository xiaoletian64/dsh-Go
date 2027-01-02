import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/sheet_files.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';
import 'support/files_harness.dart';

Uint8List _docx(String body) => Uint8List.fromList(
  ZipEncoder().encode(
    Archive()
      ..add(ArchiveFile.string('word/document.xml', '<w:document xmlns:w="word"><w:body>$body</w:body></w:document>'))
      ..add(ArchiveFile.string('word/_rels/document.xml.rels', 'external resource'))
      ..add(ArchiveFile.string('word/header1.xml', 'header')),
  ),
);

const _sample = '''
<w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>周报</w:t></w:r></w:p>
<w:p><w:r><w:t>摘要</w:t><w:br/><w:t>第一行</w:t></w:r><w:r><w:t> &amp; 第二行</w:t></w:r></w:p>
<w:p><w:pPr><w:numPr><w:ilvl w:val="1"/><w:numId w:val="3"/></w:numPr></w:pPr>
<w:hyperlink><w:r><w:t>任务列表</w:t></w:r></w:hyperlink></w:p>
<w:tbl>
<w:tr><w:tc><w:p><w:r><w:t>名称</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>份数</w:t></w:r></w:p></w:tc></w:tr>
<w:tr><w:tc><w:p><w:r><w:t>报告</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>185</w:t></w:r></w:p></w:tc></w:tr>
</w:tbl>
''';

Uint8List _slides({String first = '第一张', String last = '最后一张'}) {
  String slide(String body) => '<p:sld><p:cSld><p:spTree>$body</p:spTree></p:cSld></p:sld>';
  return Uint8List.fromList(
    ZipEncoder().encode(
      Archive()
        ..add(
          ArchiveFile.string(
            '_rels/.rels',
            '<Relationship Id="root" Type="http://example.test/officeDocument" Target="/deck/main.xml"/>',
          ),
        )
        ..add(
          ArchiveFile.string('deck/main.xml', """
<p:presentation><p:sldIdLst>
  <p:sldId rel:id="b" id="258"/>
  <p:sldId id="259" rel:id="external"/>
  <p:sldId id="257" rel:id="a"/>
</p:sldIdLst></p:presentation>"""),
        )
        ..add(
          ArchiveFile.string('deck/_rels/main.xml.rels', """
<Relationships>
  <Relationship Id="a" Type="t/slide" Target="slides/slide1.xml"/>
  <Relationship Id="b" Type="t/slide" Target="../deck/slides/slide2.xml"/>
  <Relationship Id="external" Type="t/slide" TargetMode="External" Target="slides/slide3.xml"/>
</Relationships>"""),
        )
        ..add(
          ArchiveFile.string(
            'deck/slides/slide1.xml',
            slide('<p:sp><a:p><a:pPr><a:buChar char="•"/></a:pPr><a:r><a:t>$last</a:t></a:r></a:p></p:sp>'),
          ),
        )
        ..add(
          ArchiveFile.string(
            'deck/slides/slide2.xml',
            slide("""
<p:sp><p:nvSpPr><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr>
<p:txBody><a:p><a:r><a:t>$first</a:t></a:r></a:p></p:txBody></p:sp>
<a:tbl><a:tr><a:tc><a:txBody><a:p><a:r><a:t>表格单元</a:t></a:r></a:p></a:txBody></a:tc></a:tr></a:tbl>"""),
          ),
        )
        ..add(ArchiveFile.string('deck/slides/slide3.xml', slide('<a:p><a:t>外部引用</a:t></a:p>')))
        ..add(ArchiveFile.string('deck/notesSlides/notesSlide1.xml', '<a:p><a:t>私有备注</a:t></a:p>')),
    ),
  );
}

class _WordFiles extends ArtifactFiles {
  _WordFiles(this.file, this.convertible) : super(connection: null, channel: const FilesChannel());

  final File file;
  final bool convertible;
  final loaded = <String>[];
  final converted = <String>[];
  final conversion = Completer<File>();

  @override
  bool get isLocal => true;

  @override
  bool get canFetch => true;

  @override
  bool get canConvertOffice => convertible;

  @override
  Future<File> materialize(
    String sessionId,
    Artifact artifact, {
    void Function(double? progress)? onProgress,
    int maxBytes = maxRemoteArtifactBytes,
    bool asked = false,
  }) async {
    loaded.add(artifact.path);
    return file;
  }

  @override
  Future<File> officePdf(String sessionId, Artifact artifact) {
    converted.add(artifact.path);
    return conversion.future;
  }
}

void main() {
  setUpAll(loadTestFonts);

  test('PPTX follows the presentation relationship order and skips notes and external parts', () {
    final blocks = parsePptx(_slides());
    expect(blocks.whereType<SlideHeader>().map((b) => b.number), [1, 3]);
    final paragraphs = blocks.whereType<WordParagraph>();
    expect(paragraphs.map((p) => p.text), ['第一张', '最后一张']);
    expect(paragraphs.first.heading, 1);
    expect(paragraphs.last.heading, 0);
    expect(paragraphs.last.listed, isTrue);
    expect(blocks.whereType<WordTable>().single.grid.rows.single.single, '表格单元');
  });

  test('PPTX counts uncompressed XML across all slides, even when individual parts fit', () {
    final data = _slides(first: 'x' * 3000, last: 'y' * 3000);
    expect(() => parsePptx(data, maxXmlBytes: 5500), throwsA(isA<SheetFormatException>()));
    expect(parsePptx(data, maxXmlBytes: 8500).whereType<SlideHeader>(), hasLength(2));
    expect(() => parsePptx(_docx(_sample)), throwsA(isA<SheetFormatException>()));
  });

  test('Word reads paragraphs, list markers and tables in order', () {
    final blocks = parseDocx(_docx(_sample));
    expect(blocks, hasLength(4));
    expect((blocks.first as WordParagraph).heading, 1);
    expect((blocks[1] as WordParagraph).text, '摘要\n第一行 & 第二行');
    expect((blocks[2] as WordParagraph).listed, isTrue);
    expect((blocks.last as WordTable).grid.rows, [
      ['名称', '份数'],
      ['报告', '185'],
    ]);
  });

  test('Word omits deleted runs, drawings and field commands while keeping visible labels', () {
    final blocks = parseDocx(
      _docx('''
<w:p><w:r><w:instrText>INCLUDETEXT "remote"</w:instrText></w:r>
<w:del><w:r><w:t>旧文</w:t></w:r></w:del><w:r><w:drawing><a:t>图注</a:t></w:drawing></w:r>
<w:r><w:t>新文</w:t><w:tab/><w:t>内容</w:t></w:r></w:p>
'''),
    );
    expect((blocks.single as WordParagraph).text, '新文\t内容');
  });

  test('invalid or image-only Word files offer the original instead of an empty document', () {
    expect(() => parseDocx(Uint8List(3)), throwsA(isA<SheetFormatException>()));
    expect(() => parseDocx(_docx('<w:p><w:drawing/></w:p>')), throwsA(isA<SheetFormatException>()));
    expect(() => parseDocx(_docx(_sample), maxXmlBytes: 100), throwsA(isA<SheetFormatException>()));
  });

  for (final convert in [false, true]) {
    testWidgets('PPTX keeps the Host PDF default and only downloads the outline when requested ($convert)', (
      tester,
    ) async {
      usePhoneView(tester);
      final dir = Directory.systemTemp.createTempSync('slides');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/talk.pptx')..writeAsBytesSync(_slides());
      final files = _WordFiles(file, convert);
      const path = '/root/work/talk.pptx';
      await tester.pumpWidget(
        filesApp(
          const ArtifactPreviewPage(
            sessionId: 's1',
            artifact: Artifact(path: path, origin: ArtifactOrigin.linked, turn: 1),
          ),
          sampleWorkspace(),
          overrides: [artifactFilesProvider.overrideWithValue(files)],
        ),
      );
      await pumpFrames(tester);
      if (convert) {
        expect(files.converted, [path]);
        expect(files.loaded, isEmpty);
        await tester.tap(find.byTooltip('预览正文'));
        await pumpFrames(tester);
      } else {
        expect(files.converted, isEmpty);
      }
      for (var i = 0; i < 100 && find.text('第一张').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(files.loaded, [path]);
      expect(find.text('第 1 页'), findsOneWidget);
      expect(find.text('第一张'), findsOneWidget);
      expect(find.textContaining('最后一张'), findsOneWidget);
      expect(find.text('私有备注'), findsNothing);
      expect(find.byTooltip('查看 PDF 版式'), convert ? findsOneWidget : findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('Word text preview on this device with PDF conversion $convert', (tester) async {
      usePhoneView(tester);
      final dir = Directory.systemTemp.createTempSync('docx');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/weekly.docx')..writeAsBytesSync(_docx(_sample));
      final files = _WordFiles(file, convert);
      const path = '/root/work/weekly.docx';
      await tester.pumpWidget(
        filesApp(
          const ArtifactPreviewPage(
            sessionId: 's1',
            artifact: Artifact(path: path, origin: ArtifactOrigin.linked, turn: 1),
          ),
          sampleWorkspace(),
          overrides: [artifactFilesProvider.overrideWithValue(files)],
        ),
      );
      await pumpFrames(tester);
      expect(files.loaded, [path]);
      for (var i = 0; i < 100 && find.text('周报').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(find.text('周报'), findsOneWidget);
      expect(find.text('摘要\n第一行 & 第二行'), findsOneWidget);
      expect(find.textContaining('任务列表'), findsOneWidget);
      expect(find.text('185'), findsOneWidget);
      expect(files.converted, isEmpty);
      final layout = find.byTooltip('查看 PDF 版式');
      if (convert) {
        await tester.tap(layout);
        await pumpFrames(tester);
        expect(files.converted, [path]);
        expect(find.text('正在转换为 PDF 预览…'), findsOneWidget);
        await tester.tap(find.byTooltip('预览正文'));
        await pumpFrames(tester);
        expect(files.loaded, [path, path]);
        expect(find.text('weekly.docx'), findsOneWidget);
      } else {
        expect(layout, findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
    });
  }
}

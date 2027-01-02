import 'package:dsh_app/state/artifacts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('many links keep first resolved occurrence order across duplicates and filtered targets', () {
    final markdown = StringBuffer();
    final expected = <String>[];
    for (var i = 511; i >= 0; i--) {
      markdown.write('[first](reports/a%20$i.pdf) [alias](<reports/a%20$i.pdf>) ');
      markdown.write('[web](https://example.invalid/$i.pdf) [anchor](#a$i) [duplicate](reports/a%20$i.pdf) ');
      expected.add('/work/reports/a $i.pdf');
    }
    final paths = linkedPaths(markdown.toString(), cwd: '/work');
    expect(paths, expected);
    paths.add('/work/extra.pdf');
    expect(paths.removeLast(), '/work/extra.pdf');
    paths[0] = '/work/replaced.pdf';
    expect(paths.length, 512);
  });

  test('local file cards keep spaces and balanced parentheses up to the real link boundary', () {
    const markdown =
        r'[site](D:\work\(draft)\index.html)[pdf](out/report (Q1 (final)).pdf) '
        r'![image](fig(1).png "closing ) in title") [plain](read me.txt) [last](last.pdf)';
    expect(linkedPaths(markdown, cwd: '/work'), [
      r'D:\work\(draft)\index.html',
      '/work/out/report (Q1 (final)).pdf',
      '/work/fig(1).png',
      '/work/read me.txt',
      '/work/last.pdf',
    ]);
  });

  test('long title separators preserve file spaces and stop before the next link', () {
    final gap = ' \t' * 16000;
    final markdown =
        '[说明](out/一　月  报告 (终版).pdf$gap"说明 )") '
        "[sheet](out/my file.csv \t 'remarks') "
        '[图](out/图 (2).png\n  "图示")\n'
        '[bad](unfinished.pdf$gap"open\n[next](last.pdf)';
    expect(linkedPaths(markdown, cwd: '/work'), [
      '/work/out/一　月  报告 (终版).pdf',
      '/work/out/my file.csv',
      '/work/out/图 (2).png',
      '/work/last.pdf',
    ]);
  });

  test('an unfinished destination does not swallow the next local link', () {
    expect(linkedPaths('[bad](unfinished(report.pdf [good](ok.pdf)'), ['ok.pdf']);
  });

  test('empty result remains growable', () {
    final paths = linkedPaths('[web](https://example.invalid/a.pdf) [anchor](#a)');
    expect(paths, isEmpty);
    paths.add('/a.pdf');
    expect(paths, ['/a.pdf']);
    paths.clear();
    expect(paths, isEmpty);
  });

  test('distinct Unicode and Windows paths retain order without normalizing case or whitespace', () {
    const markdown =
        '[a](report.pdf%20) [b](report.pdf) [c](报告.pdf) '
        '[d](REPORT.pdf) [e](C:/work/报告.pdf#L2) [f](C:/work/报告.pdf) [again](报告.pdf)';
    expect(linkedPaths(markdown, cwd: '/work'), [
      '/work/report.pdf ',
      '/work/report.pdf',
      '/work/报告.pdf',
      '/work/REPORT.pdf',
      'C:/work/报告.pdf',
    ]);
  });
}

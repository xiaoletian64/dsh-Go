"""python3 -m unittest discover -s tooling -p 'test_bundle_dart_tests.py'"""
import contextlib
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bundle_dart_tests


PLAIN = "import 'package:test/test.dart';\nvoid main() {\n  test('x', () {});\n}\n"
TAGGED = "@Tags(['live'])\nlibrary;\nimport 'package:test/test.dart';\nvoid main() {\n  test('x', () {});\n}\n"


class BundleDartTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(work.name)
        for path, body in {
            'test/a_test.dart': PLAIN,
            'test/sub/b_test.dart': PLAIN,
            'test/live_test.dart': TAGGED,
        }.items():
            Path(path).parent.mkdir(parents=True, exist_ok=True)
            Path(path).write_text(body, encoding='utf-8')

    def run_tool(self, fn, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            fn(*args)
        return out.getvalue().split()

    def test_bundles_plain_files_and_keeps_annotated_files_solo(self):
        targets = self.run_tool(bundle_dart_tests.build, 1)
        self.assertEqual(targets, ['test/_bundles/bundle_0_test.dart', 'test/live_test.dart'])
        content = Path('test/_bundles/bundle_0_test.dart').read_text(encoding='utf-8')
        self.assertIn("import '../a_test.dart' as t0;", content)
        self.assertIn("import '../sub/b_test.dart' as t1;", content)
        self.assertIn("_bundled('test/a_test.dart', t0.main);", content)
        self.assertIn("_bundled('test/sub/b_test.dart', t1.main);", content)

    def test_failed_extracts_failing_and_unreached_members(self):
        self.run_tool(bundle_dart_tests.build, 1)
        root = Path.cwd().as_posix()
        events = [
            {'type': 'suite', 'suite': {'id': 0, 'path': f'{root}/test/_bundles/bundle_0_test.dart'}},
            {'type': 'group', 'group': {'suiteID': 0, 'name': 'test/a_test.dart', 'testCount': 1}},
            {'type': 'testStart', 'test': {'id': 1, 'name': 'test/a_test.dart x', 'suiteID': 0}},
            {'type': 'testDone', 'testID': 1, 'result': 'failure', 'hidden': False},
            {'type': 'done', 'success': False},
        ]
        Path('report.json').write_text('\n'.join(json.dumps(e) for e in events), encoding='utf-8')
        self.assertEqual(
            self.run_tool(bundle_dart_tests.failed, 'report.json'),
            ['test/a_test.dart', 'test/sub/b_test.dart'],
        )

    def test_failed_preserves_unicode_line_separators_inside_json_events(self):
        self.run_tool(bundle_dart_tests.build, 1)
        root = Path.cwd().as_posix()
        events = [
            {'type': 'suite', 'suite': {'id': 0, 'path': f'{root}/test/_bundles/bundle_0_test.dart'}},
            {'type': 'group', 'group': {'suiteID': 0, 'name': 'test/a_test.dart', 'testCount': 1}},
            {'type': 'group', 'group': {'suiteID': 0, 'name': 'test/sub/b_test.dart', 'testCount': 1}},
            {'type': 'testStart', 'test': {'id': 1, 'name': 'test/a_test.dart line\u2028sep\u2029case', 'suiteID': 0}},
            {'type': 'testDone', 'testID': 1, 'result': 'failure', 'hidden': False},
            {'type': 'testStart', 'test': {'id': 2, 'name': 'test/sub/b_test.dart ok', 'suiteID': 0}},
            {'type': 'testDone', 'testID': 2, 'result': 'success', 'hidden': False},
            {'type': 'done', 'success': False},
        ]
        Path('report.json').write_text(
            '\n'.join(json.dumps(e, ensure_ascii=False) for e in events), encoding='utf-8'
        )
        self.assertEqual(
            self.run_tool(bundle_dart_tests.failed, 'report.json'),
            ['test/a_test.dart'],
        )


if __name__ == '__main__':
    unittest.main()

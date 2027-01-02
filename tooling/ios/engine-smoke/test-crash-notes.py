#!/usr/bin/env python3
"""Exercise public CI annotations and local Apple crash summaries with fake reports."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def notes(*args):
    return subprocess.run(
        [sys.executable, Path(__file__).with_name('crash-notes.py'), *args],
        env={**os.environ, 'HOME': home}, check=True, capture_output=True, text=True,
    ).stdout


with tempfile.TemporaryDirectory() as home:
    folder = Path(home) / 'Library/Logs/DiagnosticReports'
    folder.mkdir(parents=True)
    report = folder / 'private-file.ips'
    report.write_text('{"meta":"private-name"}\n{"body":"private-address"')
    output = notes('120')
    assert '::notice' in output and 'private-' not in output, output

    image_id = '7c9eacc4-c868-4f44-a67f-fdbadad95168'
    data = {
        'exception': {'type': 'EXC_BAD_ACCESS', 'signal': 'SIGSEGV', 'message': 'private-message'},
        'faultingThread': 1,
        'usedImages': [{'name': 'App', 'uuid': image_id, 'path': '/private-dir/App'}],
        'threads': [
            {'frames': [{'imageIndex': 0, 'symbol': 'wrongThread'}]},
            {'frames': [{'imageIndex': 0, 'imageOffset': 123, 'symbol': 'kDartSnapshotText'}]},
        ],
    }
    report.write_text(json.dumps(data, indent=2))
    local = notes('--file', report)
    assert 'SIGSEGV' in local and 'kDartSnapshotText' in local
    assert 'App+0x7b' in local and image_id in local
    assert 'private-' not in local and 'wrongThread' not in local and '::error' not in local

    data.pop('faultingThread')
    data['threads'][1]['triggered'] = True
    data['threads'][1]['frames'].append({
        'imageIndex': 0, 'symbol': 'foo%bar', 'symbolLocation': 4,
        'sourceFile': '/private-path/View.swift', 'sourceLine': 20,
    })
    report.write_text('{"incident_id":"private-incident"}\n' + json.dumps(data))
    ci = notes('120')
    assert '::error' in ci and 'SIGSEGV' in ci and 'foo%25bar+4' in ci and 'View.swift:20' in ci
    assert 'wrongThread' not in ci and 'private-' not in ci and len(ci.splitlines()) == 1
    report.unlink()
    assert 'none in the last' in notes('120')
print('PASS: Apple crash report parsing and redaction')

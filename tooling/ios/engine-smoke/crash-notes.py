#!/usr/bin/env python3
"""Summarize recent simulator crashes for CI or inspect one local Apple .ips report."""
import argparse
import json
from pathlib import Path
import time


def summary(report):
    text = report.read_text(errors='replace')
    try:
        data = json.loads(text)
    except ValueError:
        # Apple usually puts a separate metadata object on the first line.
        data = json.loads(text.partition('\n')[2])
    images = data.get('usedImages', [])
    threads = data.get('threads', [])
    thread = next((item for item in threads if item.get('triggered')), None)
    index = data.get('faultingThread')
    if thread is None and isinstance(index, int) and 0 <= index < len(threads):
        thread = threads[index]
    exception = data.get('exception', {})
    termination = data.get('termination', {})
    lines = [' '.join(str(field) for field in (
        data.get('procName'), exception.get('type'), exception.get('signal'),
        termination.get('namespace'), termination.get('code'),
    ) if field is not None)]
    if not thread:
        lines.append('no faulting thread')
        return lines
    frames = thread.get('frames', [])
    lines.append(f'{len(frames)} frames')
    seen = set()
    for frame in frames[:24]:
        index = frame.get('imageIndex')
        image = images[index] if isinstance(index, int) and 0 <= index < len(images) else {}
        name = Path(image.get('name', '?')).name
        if image.get('uuid') and index not in seen:
            lines.append(f"{name} UUID {image['uuid']}")
            seen.add(index)
        location = name
        if 'imageOffset' in frame:
            location += f"+{frame['imageOffset']:#x}"
        if 'symbol' in frame:
            location += f" {frame['symbol']}+{frame.get('symbolLocation', 0)}"
        if 'sourceFile' in frame:
            location += f" {Path(frame['sourceFile']).name}:{frame.get('sourceLine', '')}"
        lines.append(location)
    return lines


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('minutes', nargs='?', type=float, help='look back this many minutes for CI')
    mode.add_argument('--file', type=Path, help='print a local summary without CI annotations')
    args = parser.parse_args()
    if args.file:
        reports = [args.file]
    else:
        since = time.time() - args.minutes * 60
        folder = Path.home() / 'Library/Logs/DiagnosticReports'
        reports = sorted(p for p in folder.glob('*.ips') if p.stat().st_mtime >= since)[:6]
        if not reports:
            print(f'::notice title=crash reports::none in the last {args.minutes:g} minutes')
    for number, report in enumerate(reports, 1):
        try:
            lines = summary(report)
        except (OSError, ValueError, TypeError, AttributeError):
            # Reports contain device IDs, paths and arbitrary process data. Never
            # put the file name, raw text or exception into public annotations.
            if args.file:
                parser.error('could not read an Apple crash report')
            print(f'::notice title=crash {number}::unreadable Apple crash report')
            continue
        if args.file:
            print(*lines, sep='\n')
        else:
            note = ' | '.join(lines).replace('%', '%25').replace('\r', '%0D').replace('\n', '%0A')
            print(f'::error title=crash {number}::{note[:3500]}')


if __name__ == '__main__':
    main()

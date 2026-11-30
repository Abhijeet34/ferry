"""Compares the format lists of two or more probe results.

Usage: python3 compare_formats.py NAME=FILE [NAME=FILE ...]
Each FILE is a ferry_probe.py result or a `yt-dlp -j` info JSON.
"""

import collections
import json
import sys


def load(path):
    with open(path, encoding='utf-8') as fh:
        data = json.load(fh)
    return data.get('formats') or []


def kind(f):
    video = f.get('vcodec') not in (None, 'none')
    audio = f.get('acodec') not in (None, 'none')
    return f"{f.get('protocol')}:{'video' if video else ''}{'+' if video and audio else ''}{'audio' if audio else ''}"


def main(args):
    runs = {}
    for arg in args:
        name, path = arg.split('=', 1)
        runs[name] = load(path)
    names = list(runs)
    for name, formats in runs.items():
        https = [f for f in formats if f.get('protocol') == 'https']
        top = max((f.get('height') or 0 for f in https), default=0)
        print(f'{name}: {len(formats)} formats, {len(https)} over https, tallest https video {top}p')
        for k, n in sorted(collections.Counter(kind(f) for f in formats).items()):
            print(f'    {k}: {n}')
    ids = {name: {f['format_id'] for f in formats} for name, formats in runs.items()}
    for a in names:
        for b in names:
            if a < b:
                print(f'{a} vs {b}: identical ids {ids[a] == ids[b]}; '
                      f'only {a}: {sorted(ids[a] - ids[b])}; only {b}: {sorted(ids[b] - ids[a])}')


if __name__ == '__main__':
    main(sys.argv[1:])

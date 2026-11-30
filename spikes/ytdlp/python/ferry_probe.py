"""Extracts one video's metadata and formats with yt-dlp and writes them as JSON.

Run as `python -m ferry_probe --mode none|jsc --out result.json URL`; the iOS spike
app runs the same module inside its embedded interpreter. `--mode jsc` registers the
JavaScriptCore challenge provider first; `none` leaves yt-dlp with no JS runtime.
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import subprocess
import sys
import time

# Video MP4 and audio M4A over plain HTTPS, small enough for a quick download.
FORMAT = 'bv*[ext=mp4][vcodec^=avc1][protocol=https][height<=480]+ba[ext=m4a][protocol=https]'


class Log:
    def __init__(self):
        self.lines = []

    def _add(self, level, msg):
        self.lines.append(f'{level}: {msg}')
        print(f'{level}: {msg}', file=sys.stderr, flush=True)

    def debug(self, msg):
        if msg.startswith('[debug] ') or 'javascriptcore' in msg.lower() or 'challenge' in msg.lower():
            self._add('debug', msg)

    def info(self, msg):
        self._add('info', msg)

    def warning(self, msg):
        self._add('warning', msg)

    def error(self, msg):
        self._add('error', msg)


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument('--mode', choices=['none', 'jsc'], required=True)
    parser.add_argument('--out', required=True)
    parser.add_argument('--host-pid', type=int, help="the embedding app's pid, to show no subprocess ran")
    parser.add_argument('url')
    args = parser.parse_args(argv)

    t0 = time.monotonic()
    import yt_dlp
    if args.mode == 'jsc':
        import ferry_jsc  # noqa: F401  (registers the provider)
    t_import = time.monotonic() - t0

    log = Log()
    params = {
        'logger': log,
        'verbose': True,
        'skip_download': True,
        'format': FORMAT,
        # No external runtime in either mode: iOS has none to offer.
        'js_runtimes': {},
        'cachedir': False,
        'noplaylist': True,
    }
    result = {
        'mode': args.mode,
        'url': args.url,
        'python': sys.version,
        'sys_platform': sys.platform,
        'machine': platform.machine(),
        'pid': os.getpid(),
        'host_pid': args.host_pid,
        'same_process': args.host_pid == os.getpid() if args.host_pid else None,
        # CPython's own flag; False on iOS, where subprocess.Popen raises.
        'subprocess_can_fork_exec': getattr(subprocess, '_can_fork_exec', None),
        'yt_dlp': yt_dlp.version.__version__,
        'import_seconds': round(t_import, 3),
    }
    t1 = time.monotonic()
    try:
        with yt_dlp.YoutubeDL(params) as ydl:
            info = ydl.extract_info(args.url, download=False)
            info = ydl.sanitize_info(info)
    except Exception as e:  # recorded, not swallowed: the JSON is the spike's output
        result['error'] = f'{type(e).__name__}: {e}'
        info = None
    result['extract_seconds'] = round(time.monotonic() - t1, 3)
    result['log'] = log.lines

    if info:
        formats = info.get('formats') or []
        result.update({
            'id': info.get('id'),
            'title': info.get('title'),
            'duration': info.get('duration'),
            'license': info.get('license'),
            'uploader': info.get('uploader'),
            'format_count': len(formats),
            'formats': [{
                k: f.get(k) for k in (
                    'format_id', 'ext', 'protocol', 'vcodec', 'acodec', 'height',
                    'tbr', 'filesize', 'format_note')
            } for f in formats],
            'chosen': [{
                'format_id': f.get('format_id'),
                'ext': f.get('ext'),
                'vcodec': f.get('vcodec'),
                'acodec': f.get('acodec'),
                'filesize': f.get('filesize'),
                'url': f.get('url'),
                'http_headers': f.get('http_headers'),
            } for f in info.get('requested_formats') or []],
        })

    tmp = args.out + '.part'
    with open(tmp, 'w', encoding='utf-8') as fh:
        json.dump(result, fh, indent=1)
    os.replace(tmp, args.out)
    print(f'ferry_probe: mode={args.mode} formats={result.get("format_count")} '
          f'error={result.get("error")}', file=sys.stderr, flush=True)
    return 0 if info else 1


if __name__ == '__main__':
    sys.exit(main())

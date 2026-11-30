"""Media links (PLAN.md Phase 4b): yt-dlp, in Ferry's own process, reads a page link and
offers a short list of formats Ferry can download with its HTTP engine and play without
ffmpeg: H.264 MP4 video with M4A audio, joined later by AVFoundation, or one MP4 with both.

Ferry calls `probe(url)` from its embedded CPython and reads the JSON it returns.
"""

from __future__ import annotations

import json

# The most video choices offered; the longest list in the add sheet stays short.
MOST_VIDEO_CHOICES = 3
# H.264 decodes in hardware on every iPhone Ferry runs on; higher than 1080p YouTube serves
# only as VP9 or AV1.
MOST_HEIGHT = 1080
_PLAIN = ('https', 'http')


class _Quiet:
    """yt-dlp's logger: warnings and errors are kept for the result, the rest dropped."""

    def __init__(self):
        self.lines = []

    def debug(self, msg):
        pass

    def info(self, msg):
        pass

    def warning(self, msg):
        self.lines.append(msg)

    def error(self, msg):
        self.lines.append(msg)


def _size(f):
    return f.get('filesize') or f.get('filesize_approx')


def _rate(f):
    return f.get('tbr') or f.get('vbr') or f.get('abr') or 0


def _is_h264(codec):
    return bool(codec) and codec.startswith(('avc1', 'h264'))


def choices(formats):
    """The formats offered, best first: up to three video heights, then audio only.

    Each choice is a yt-dlp format selector of one id, or two joined by `+` for video and audio
    fetched apart. A format with unknown codecs (a plain .mp4 on a page) counts as one with both.
    """
    plain = [f for f in formats if f.get('protocol') in _PLAIN and f.get('url')]
    audio = [f for f in plain if f.get('vcodec') == 'none' and f.get('ext') == 'm4a'
             and (f.get('acodec') or '').startswith('mp4a')]
    # Stereo first: surround costs bytes a phone only mixes down again.
    best_audio = max(audio, key=lambda f: ((f.get('audio_channels') or 2) <= 2, _rate(f)), default=None)

    by_height = {}
    for f in plain:
        vcodec, acodec, height = f.get('vcodec'), f.get('acodec'), f.get('height')
        if f.get('ext') != 'mp4' or vcodec == 'none' or (height or 0) > MOST_HEIGHT:
            continue
        unknown = vcodec is None and acodec is None
        if not unknown and not _is_h264(vcodec):
            continue
        whole = unknown or (acodec not in (None, 'none'))
        if not whole and best_audio is None:
            continue
        pick = {
            'id': f['format_id'] if whole else f"{f['format_id']}+{best_audio['format_id']}",
            'label': f'{height}p' if height else 'Video',
            'height': height,
            'bytes': _size(f) if whole else (
                _size(f) + _size(best_audio) if _size(f) and _size(best_audio) else None),
            'audioOnly': False,
            '_rank': (bool(whole), _rate(f)),
        }
        key = height or 0
        # One choice a height: fetched as one file when it can be, then the higher rate.
        if key not in by_height or pick['_rank'] > by_height[key]['_rank']:
            by_height[key] = pick
    video = [by_height[h] for h in sorted(by_height, reverse=True)][:MOST_VIDEO_CHOICES]
    for pick in video:
        del pick['_rank']
    if best_audio:
        video.append({'id': best_audio['format_id'], 'label': 'Audio only', 'height': None,
                      'bytes': _size(best_audio), 'audioOnly': True})
    return video


def _params(log, selector):
    return {
        'logger': log,
        'quiet': True,
        'skip_download': True,
        'noplaylist': True,
        # iOS can start no JavaScript runtime; ferry_jsc solves YouTube's challenge in-process.
        'js_runtimes': {},
        'cachedir': False,
        'format': selector,
    }


def streams(request: str) -> str:
    """The page's title and stream links for `{"url": page, "format": selector or null}` as
    JSON: `{"title", "streams": [{url, headers, ext, bytes}]}`, video before audio; or
    `{"error": ...}`. Asked before every run, since the links expire. No selector means the
    first choice `probe` offers."""
    import yt_dlp
    import ferry_jsc  # noqa: F401

    asked = json.loads(request)
    log = _Quiet()
    try:
        selector = asked.get('format')
        if not selector:
            with yt_dlp.YoutubeDL(_params(log, 'all')) as ydl:
                offered = choices(ydl.extract_info(asked['url'], download=False).get('formats') or [])
            if not offered:
                return json.dumps({'error': 'noformat'})
            selector = offered[0]['id']
        with yt_dlp.YoutubeDL(_params(log, selector)) as ydl:
            info = ydl.sanitize_info(ydl.extract_info(asked['url'], download=False))
    except yt_dlp.utils.DownloadError as e:
        return json.dumps({'error': str(e), 'log': log.lines})
    picked = info.get('requested_formats') or [info]
    return json.dumps({'title': info.get('title'), 'streams': [{
        'url': f['url'],
        'headers': f.get('http_headers') or {},
        'ext': f.get('ext') or 'mp4',
        'bytes': _size(f),
    } for f in picked]})


def probe(url: str) -> str:
    """The page's title, length and choices as JSON; `error` names what went wrong instead."""
    import yt_dlp
    import ferry_jsc  # noqa: F401  (registers the JavaScriptCore challenge provider)

    log = _Quiet()
    # Every format through yt-dlp's processing, which names each one and its protocol;
    # choices() does the picking.
    params = _params(log, 'all')
    try:
        with yt_dlp.YoutubeDL(params) as ydl:
            info = ydl.sanitize_info(ydl.extract_info(url, download=False))
    except yt_dlp.utils.DownloadError as e:
        reason = str(e)
        unsupported = 'Unsupported URL' in reason
        return json.dumps({'error': 'unsupported' if unsupported else reason, 'log': log.lines})
    if info.get('_type') == 'playlist' or info.get('is_live'):
        return json.dumps({'error': 'live' if info.get('is_live') else 'playlist', 'log': log.lines})
    offered = choices(info.get('formats') or [])
    if not offered:
        return json.dumps({'error': 'noformat', 'log': log.lines})
    return json.dumps({
        'title': info.get('title'),
        'duration': info.get('duration'),
        'uploader': info.get('uploader'),
        'site': info.get('extractor_key'),
        'choices': offered,
        'log': log.lines,
    })

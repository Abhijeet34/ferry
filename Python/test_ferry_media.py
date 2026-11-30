"""ferry_media on this Mac's CPython 3.14, the version Ferry embeds, with the same wheels.

Run: python3.14 -I Python/test_ferry_media.py (scripts/check.sh does, after build-python.sh).
"""

import http.server
import json
import pathlib
import sys
import threading
import unittest

HERE = pathlib.Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent / 'Vendor' / 'python' / 'app_packages')]

import ferry_media  # noqa: E402


def fmt(format_id, ext, vcodec, acodec, height=None, tbr=None, size=None, protocol='https'):
    return {'format_id': format_id, 'ext': ext, 'vcodec': vcodec, 'acodec': acodec, 'height': height,
            'tbr': tbr, 'filesize': size, 'protocol': protocol, 'url': f'https://cdn.example/{format_id}'}


class Choices(unittest.TestCase):
    def test_youtube_shaped_list_offers_three_h264_heights_and_audio(self):
        formats = [
            fmt('140', 'm4a', 'none', 'mp4a.40.2', tbr=129, size=10),
            fmt('139', 'm4a', 'none', 'mp4a.40.5', tbr=49, size=4),
            fmt('251', 'webm', 'none', 'opus', tbr=140, size=11),
            fmt('137', 'mp4', 'avc1.640028', 'none', 1080, 4000, 300),
            fmt('248', 'webm', 'vp9', 'none', 1080, 3000, 200),
            fmt('136', 'mp4', 'avc1.4d401f', 'none', 720, 2000, 150),
            fmt('135', 'mp4', 'avc1.4d401e', 'none', 480, 1000, 80),
            fmt('134', 'mp4', 'avc1.4d401e', 'none', 360, 600, 50),
            fmt('18', 'mp4', 'avc1.42001E', 'mp4a.40.2', 360, 500, 40),
            fmt('401', 'mp4', 'av01.0.12M.08', 'none', 2160, 18000, 900),
            fmt('hls-1080', 'mp4', 'avc1.640028', 'mp4a.40.2', 1080, 5000, None, protocol='m3u8_native'),
        ]
        picked = ferry_media.choices(formats)
        self.assertEqual([c['id'] for c in picked], ['137+140', '136+140', '135+140', '140'])
        self.assertEqual([c['label'] for c in picked], ['1080p', '720p', '480p', 'Audio only'])
        self.assertEqual(picked[0]['bytes'], 310)
        self.assertTrue(picked[-1]['audioOnly'])

    def test_stereo_audio_wins_over_a_richer_surround_track(self):
        surround = fmt('258', 'm4a', 'none', 'mp4a.40.2', tbr=384, size=30)
        surround['audio_channels'] = 6
        stereo = fmt('140', 'm4a', 'none', 'mp4a.40.2', tbr=129, size=10)
        stereo['audio_channels'] = 2
        self.assertEqual(ferry_media.choices([surround, stereo])[-1]['id'], '140')

    def test_one_file_with_both_wins_its_height(self):
        formats = [fmt('140', 'm4a', 'none', 'mp4a.40.2', tbr=129, size=10),
                   fmt('134', 'mp4', 'avc1.4d401e', 'none', 360, 600, 50),
                   fmt('18', 'mp4', 'avc1.42001E', 'mp4a.40.2', 360, 500, 40)]
        self.assertEqual([c['id'] for c in ferry_media.choices(formats)], ['18', '140'])

    def test_nothing_playable_offers_nothing(self):
        formats = [fmt('251', 'webm', 'none', 'opus'), fmt('248', 'webm', 'vp9', 'none', 1080)]
        self.assertEqual(ferry_media.choices(formats), [])


class Probe(unittest.TestCase):
    """The whole path through yt-dlp against a page served on loopback, no outside site."""

    @classmethod
    def setUpClass(cls):
        class Page(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path == '/clip.mp4':
                    body, kind = b'\0' * 1024, 'video/mp4'
                elif self.path == '/talk':
                    body = b'<html><head><title>A Talk</title></head><body><video src="/clip.mp4"></video></body></html>'
                    kind = 'text/html'
                else:
                    body, kind = b'<html><head><title>Nothing</title></head><body>text</body></html>', 'text/html'
                self.send_response(200)
                self.send_header('Content-Type', kind)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        cls.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Page)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.base = f'http://127.0.0.1:{cls.server.server_address[1]}'

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def test_a_page_with_a_video_offers_it(self):
        result = json.loads(ferry_media.probe(f'{self.base}/talk'))
        self.assertNotIn('error', result, result)
        # yt-dlp's generic extractor numbers a page's videos: 'A Talk (1)'.
        self.assertTrue(result['title'].startswith('A Talk'), result['title'])
        self.assertEqual(len(result['choices']), 1)
        self.assertFalse(result['choices'][0]['audioOnly'])

    def test_the_first_choice_streams_when_none_was_picked(self):
        result = json.loads(ferry_media.streams(json.dumps({'url': f'{self.base}/talk', 'format': None})))
        self.assertTrue(result['title'].startswith('A Talk'), result)
        self.assertEqual(len(result['streams']), 1, result)
        self.assertEqual(result['streams'][0]['url'], f'{self.base}/clip.mp4')
        self.assertEqual(result['streams'][0]['ext'], 'mp4')

    def test_a_page_without_media_says_so(self):
        result = json.loads(ferry_media.probe(f'{self.base}/plain'))
        self.assertEqual(result['error'], 'unsupported')


if __name__ == '__main__':
    unittest.main()

# UI-test server for scripts/uitest.sh: /torrent/* serves FERRY_SEED_TORRENT and /pack/* FERRY_SEED_PACK_TORRENT, a torrent of 3 files, as application/x-bittorrent; /trackers.txt lists one dead tracker; /pbcopy?text=T copies T on the simulator named by FERRY_SIM_UDID, as another app would; /page is a web page with one download link, /video-page one with a <video> (yt-dlp's generic extractor reads it), /missing/* is 404, /hang/* takes the connection and never answers, /big/<name>?mb=N streams N MB throttled, /small/<name>?mb=N fast; Range supported.
import http.server, os, re, subprocess, time, sys
from urllib.parse import urlparse, parse_qs
# A copy the test runner makes itself never reaches the app on iOS 27 simulators (2026-11-30).
SIM = os.environ.get("FERRY_SIM_UDID", "")
SEED_TORRENT = os.environ.get("FERRY_SEED_TORRENT", "")
SEED_PACK_TORRENT = os.environ.get("FERRY_SEED_PACK_TORRENT", "")
RATE = 3_000_000
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def head(self, send_body):
        u = urlparse(self.path)
        if u.path == "/page":
            body = b'<!doctype html><meta name="viewport" content="width=device-width"><h1>Field notes</h1><p><a href="/small/Shared-Report.pdf?mb=1">Shared-Report.pdf</a></p><p><a href="/video-page">Harbour Talk</a></p>'
            self.send_response(200); self.send_header("Content-Type", "text/html"); self.send_header("Content-Length", str(len(body))); self.end_headers()
            if send_body: self.wfile.write(body)
            return
        if u.path == "/video-page":
            body = b'<!doctype html><title>Harbour Talk</title><h1>Harbour Talk</h1><video src="/small/harbour-talk.mp4?mb=2"></video>'
            self.send_response(200); self.send_header("Content-Type", "text/html"); self.send_header("Content-Length", str(len(body))); self.end_headers()
            if send_body: self.wfile.write(body)
            return
        if u.path.startswith("/torrent/") or u.path.startswith("/pack/"):
            try:
                body = open(SEED_TORRENT if u.path.startswith("/torrent/") else SEED_PACK_TORRENT, "rb").read()
            except OSError:
                self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers(); return
            self.send_response(200); self.send_header("Content-Type", "application/x-bittorrent")
            self.send_header("Content-Length", str(len(body))); self.end_headers()
            if send_body: self.wfile.write(body)
            return
        if u.path == "/trackers.txt":
            # One tracker nothing listens on, for the Trackers screen's "Not answering".
            body = b"http://127.0.0.1:9/announce\n"
            self.send_response(200); self.send_header("Content-Type", "text/plain"); self.send_header("Content-Length", str(len(body))); self.end_headers()
            if send_body: self.wfile.write(body)
            return
        if u.path == "/pbcopy":
            if not SIM:
                self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers(); return
            text = parse_qs(u.query).get("text", [""])[0]
            ok = subprocess.run(["xcrun", "simctl", "pbcopy", SIM], input=text.encode(), timeout=30).returncode == 0
            self.send_response(200 if ok else 500); self.send_header("Content-Length", "0"); self.end_headers(); return
        if u.path.startswith("/hang"):
            time.sleep(600); return
        if u.path.startswith("/missing"):
            self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers(); return
        size = int(float(parse_qs(u.query).get("mb", ["1"])[0]) * 1_000_000)
        slow = u.path.startswith("/big")
        start, end = 0, size - 1
        m = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        if m:
            start = int(m.group(1)); end = int(m.group(2)) if m.group(2) else size - 1
            self.send_response(206); self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        else:
            self.send_response(200)
        self.send_header("Accept-Ranges", "bytes"); self.send_header("ETag", '"v1"')
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(end - start + 1)); self.end_headers()
        if not send_body: return
        left = end - start + 1; chunk = b"\0" * 65536
        try:
            while left > 0:
                n = min(left, len(chunk)); self.wfile.write(chunk[:n]); left -= n
                if slow: time.sleep(n / RATE)
        except (BrokenPipeError, ConnectionResetError): pass
    def do_HEAD(self): self.head(False)
    def do_GET(self): self.head(True)
# A second argument binds another address, the Mac's LAN one when the tests run on a phone.
http.server.ThreadingHTTPServer((sys.argv[2] if len(sys.argv) > 2 else "127.0.0.1", int(sys.argv[1])), H).serve_forever()

"""Serve YUZU AppScreen with a SendCopy import and local PNG export endpoint."""
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit
import re

ROOT = Path(__file__).resolve().parent.parent
APP = "/app-store-screenshots/yuzu-appscreen/"


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path in (APP + "index.html", APP + "app.js"):
            data = (ROOT / path.lstrip("/")).read_text()
            if path.endswith("index.html"):
                data = data.replace('<script src="app.js">', '<script src="/app-store-screenshots/yuzu-seed.js"></script>\n    <script src="app.js">')
            else:
                data = data.replace("    init();", "    init().then(() => window.seedSendCopy?.());", 1)
            encoded = data.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html" if path.endswith("html") else "text/javascript")
            self.send_header("Content-Length", str(len(encoded)))
            self.end_headers()
            self.wfile.write(encoded)
        else:
            super().do_GET()

    def do_POST(self):
        match = re.fullmatch(r"/yuzu-output/(ios|macos)/(en-US|tr-TR)/(APP_IPHONE_67|APP_IPAD_PRO_3GEN_129|APP_DESKTOP)/(0[1-5]_[A-Za-z]+\.png)", self.path)
        if not match:
            self.send_error(404)
            return
        size = int(self.headers.get("Content-Length", "0"))
        if not 8 < size < 50_000_000:
            self.send_error(400)
            return
        data = self.rfile.read(size)
        if not data.startswith(b"\x89PNG\r\n\x1a\n"):
            self.send_error(400)
            return
        target = ROOT / "app-store-screenshots/yuzu-export" / Path(*match.groups())
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"OK")


ThreadingHTTPServer(("127.0.0.1", 8766), Handler).serve_forever()

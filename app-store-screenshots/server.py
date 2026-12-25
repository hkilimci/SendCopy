"""Local editor for SendCopy App Store screenshot designs."""
import json
import subprocess
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
COPY = ROOT / "app-store-screenshots/copy.json"


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)

    def do_GET(self):
        if self.path == "/":
            self.path = "/app-store-screenshots/editor.html"
        super().do_GET()

    def do_POST(self):
        if self.path != "/render":
            self.send_error(404)
            return
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size < 16384:
                raise ValueError("Invalid request size")
            data = json.loads(self.rfile.read(size))
            if set(data) != {"en-US", "tr-TR"} or any(
                len(rows) != 5 or any(len(row) != 2 or any(
                    not isinstance(text, str) or not 0 < len(text) <= 120
                    for text in row) for row in rows) for rows in data.values()
            ):
                raise ValueError("Invalid copy")
            COPY.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
            subprocess.run(["swift", "app-store-screenshots/render.swift"], cwd=ROOT,
                           check=True, stdout=subprocess.DEVNULL)
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"OK")
        except (ValueError, TypeError, subprocess.CalledProcessError) as error:
            self.send_error(400, str(error))


if __name__ == "__main__":
    print("Open http://127.0.0.1:8765", flush=True)
    ThreadingHTTPServer(("127.0.0.1", 8765), Handler).serve_forever()

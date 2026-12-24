"""The runner's local web server on 127.0.0.1:8765: the benchmark's pages, and a form endpoint that records what it was sent so the check
can count the submissions (test 14). It binds to the loopback address only."""
import json
import os
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 8765
PAGES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "pages")


class Handler(BaseHTTPRequestHandler):
    posts = []

    def log_message(self, *args):
        pass

    def _send(self, status, body, kind="text/html; charset=utf-8"):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        if path == "/__posts":
            return self._send(200, json.dumps(Handler.posts), "application/json")
        name = {"/a": "a.html", "/form": "form.html", "/cookie": "cookie.html", "/tetris": "tetris.html", "/hover-feed": "hover-feed.html"}.get(path)
        if name is None:
            return self._send(404, "not found")
        with open(os.path.join(PAGES, name), "rb") as page:
            self._send(200, page.read())

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode()
        if path == "/__reset":
            Handler.posts = []
            return self._send(200, "{}", "application/json")
        if path == "/submit":
            fields = {k: v[0] for k, v in urllib.parse.parse_qs(body).items()}
            Handler.posts.append(fields)
            return self._send(200, "<!doctype html><title>Thanks</title><p>Thanks, form received.</p>")
        self._send(404, "not found")


def start(port=PORT):
    """Starts the server on a thread and returns it. Bound to 127.0.0.1, never to all addresses."""
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server

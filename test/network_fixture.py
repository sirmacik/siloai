import contextlib
import http.server
import os
from pathlib import Path
import socketserver
import threading


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b'GATEWAY_FIXTURE' if self.path == '/health' else b'DENIED'
        self.send_response(200 if self.path == '/health' else 403)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

    def handle_error(self, *args):
        pass


@contextlib.contextmanager
def gateway(root):
    root = Path(root)
    root.mkdir(mode=0o700)
    path = root/'service.sock'
    with Server(str(path), Handler) as server:
        os.chmod(path,0o600)
        thread=threading.Thread(target=server.serve_forever,daemon=True)
        thread.start()
        try:
            yield path
        finally:
            server.shutdown()

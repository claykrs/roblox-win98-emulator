"""Local-only block server for the RVPC Studio test: serves a disk image to
Roblox Studio on this machine (127.0.0.1 and ::1). Never expose it beyond localhost.
GET /info            -> JSON {"size": N, "block": B}
GET /raw/<i>          -> block i as bytes (B bytes, short at the end)
usage: disk_serve.py image [port]"""
import http.server, json, os, socket, sys, threading

IMAGE = sys.argv[1]
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 34990
BLOCK = 256 * 1024
SIZE = os.path.getsize(IMAGE)
fh = open(IMAGE, "rb")
lock = threading.Lock()


class H(http.server.BaseHTTPRequestHandler):
    def _send(self, body, ctype="text/plain"):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/info":
            return self._send(json.dumps({"size": SIZE, "block": BLOCK}), "application/json")
        if self.path.startswith("/raw/"):
            with lock:  # requests come in on several threads
                fh.seek(int(self.path[5:]) * BLOCK)
                data = fh.read(BLOCK)
            return self._send(data, "application/octet-stream")
        self.send_response(404)
        self.end_headers()

    def log_message(self, *a):
        pass


class V6(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6


# Windows tries ::1 first for "localhost" and waits 0.2 s per request before it
# falls back to 127.0.0.1, so answer on both.
try:
    threading.Thread(target=V6(("::1", PORT), H).serve_forever, daemon=True).start()
except OSError:
    pass  # no IPv6 on this machine
http.server.ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()

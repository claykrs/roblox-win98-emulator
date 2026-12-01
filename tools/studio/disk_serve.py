"""Local-only block server for the RVPC Studio test: serves a disk image to
Roblox Studio on this machine (127.0.0.1). Never expose it beyond localhost.
GET /info            -> JSON {"size": N, "block": B}
GET /blk/<i>          -> base64 of block i (B bytes, short at the end)
usage: diskserve.py image [port]"""
import base64, http.server, json, os, sys

IMAGE = sys.argv[1]
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 34990
BLOCK = 256 * 1024
SIZE = os.path.getsize(IMAGE)
fh = open(IMAGE, "rb")


class H(http.server.BaseHTTPRequestHandler):
    def _send(self, body, ctype="text/plain"):
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/info":
            return self._send(json.dumps({"size": SIZE, "block": BLOCK}), "application/json")
        if self.path.startswith("/blk/"):
            i = int(self.path[5:])
            fh.seek(i * BLOCK)
            return self._send(base64.b64encode(fh.read(BLOCK)).decode())
        self.send_response(404)
        self.end_headers()

    def log_message(self, *a):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()

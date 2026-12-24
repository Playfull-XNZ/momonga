"""Loopback file server for the model downloader tests. It never reaches the network.

Usage: RangeServer.py [FILE]. It prints its port and stops when its input closes. FILE, if given,
is served at /file: half of it at first, then the rest on request.
"""
import http.server
import os
import sys
import threading
import time

BODY = bytes(range(256)) * 4096
HALF = len(BODY) // 2
FILE = sys.argv[1] if len(sys.argv) > 1 else None
seen = {}
lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def send(self, status, body, length=None, start=0):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body) if length is None else length))
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{len(BODY) - 1}/{len(BODY)}")
        self.end_headers()
        self.wfile.write(body)
        self.wfile.flush()

    def drop(self):
        self.close_connection = True

    def do_GET(self):
        scenario = self.path.strip("/")
        ranged = self.headers.get("Range", "")
        start = int(ranged[6:-1]) if ranged.startswith("bytes=") and ranged.endswith("-") else 0
        with lock:
            seen[scenario] = seen.get(scenario, 0) + 1
            first = seen[scenario] == 1
        if scenario.startswith("src-"):
            return self.source(scenario[4:], ranged, start)
        if scenario == "file" and FILE:
            return self.file(ranged, start, first)
        if scenario == "missing":
            return self.send(404, b"")
        if scenario == "dead":
            return self.drop()
        if scenario == "oversize":
            return self.send(200, BODY + b"x")
        if scenario in ("slow", "slow-small"):
            body = BODY if scenario == "slow" else BODY[:4000]
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            for offset in range(0, len(body), 1000):
                self.wfile.write(body[offset:offset + 1000])
                self.wfile.flush()
                time.sleep(0.1)
            return
        if first:
            # Promise the whole file, deliver half, then lose the connection. The client may
            # report a loss before it hands over what just arrived, so let the half through first.
            self.send(200, BODY[:HALF], length=len(BODY))
            time.sleep(0.5)
            return self.drop()
        if not ranged:
            return self.send(500, b"")
        if scenario == "ignore-range":
            return self.send(200, BODY)
        return self.send(206, BODY[start:], start=start)


    def file(self, ranged, start, first):
        """FILE: the first answer promises all of it, delivers half and is gone; later ones continue."""
        size = os.path.getsize(FILE)
        end = max(start, size // 2) if first else size
        self.send_response(206 if ranged else 200)
        self.send_header("Content-Length", str(size - start))
        if ranged:
            self.send_header("Content-Range", f"bytes {start}-{size - 1}/{size}")
        self.end_headers()
        with open(FILE, "rb") as data:
            data.seek(start)
            offset = start
            while offset < end:
                chunk = data.read(min(1 << 20, end - offset))
                if not chunk:
                    break
                self.wfile.write(chunk)
                offset += len(chunk)
        self.wfile.flush()
        if first:
            time.sleep(0.5)
            return self.drop()

    def source(self, kind, ranged, start):
        """One source among several: each answers the same way every time."""
        wrong = bytes(255 - b for b in BODY)
        if kind == "ok":
            return self.send(206, BODY[start:], start=start) if ranged else self.send(200, BODY)
        if kind == "ranged":  # only ever continues a file
            return self.send(206, BODY[start:], start=start) if ranged else self.send(500, b"")
        if kind == "wrong":
            return self.send(206, wrong[start:], start=start) if ranged else self.send(200, wrong)
        if kind == "short":  # a complete answer that is half the file
            return self.send(200, BODY[:HALF])
        if kind == "error":
            return self.send(500, b"")
        if kind == "hang":
            time.sleep(20)
            return self.drop()
        if kind in ("cut", "wrong-cut"):  # half the file, then gone for good
            if ranged:
                return self.send(500, b"")
            self.send(200, (BODY if kind == "cut" else wrong)[:HALF], length=len(BODY))
            time.sleep(0.5)
            return self.drop()
        if kind in ("cutting", "cutting-nolength"):  # every answer stops after 400 KB
            end = min(start + 400_000, len(BODY))
            self.send_response(206 if ranged else 200)
            if kind == "cutting":
                self.send_header("Content-Length", str(len(BODY) - start))
            else:
                self.send_header("Connection", "close")
                self.close_connection = True
            if ranged:
                self.send_header("Content-Range", f"bytes {start}-{len(BODY) - 1}/{len(BODY)}")
            self.end_headers()
            self.wfile.write(BODY[start:end])
            self.wfile.flush()
            return self.drop()
        if kind in ("crawl", "crawl-slower"):  # the first 64 KB of every answer crawl, then the rest
            self.send_response(206 if ranged else 200)
            self.send_header("Content-Length", str(len(BODY) - start))
            if ranged:
                self.send_header("Content-Range", f"bytes {start}-{len(BODY) - 1}/{len(BODY)}")
            self.end_headers()
            pause = 0.1 if kind == "crawl" else 0.2
            offset = start
            while offset < min(start + 65536, len(BODY)):
                self.wfile.write(BODY[offset:offset + 2048])
                self.wfile.flush()
                offset += 2048
                time.sleep(pause)
            self.wfile.write(BODY[offset:])
            return
        if kind == "smaller-slow":  # another, smaller file, sent slowly
            self.send_response(200)
            self.send_header("Content-Length", str(HALF))
            self.end_headers()
            for offset in range(0, HALF, 65536):
                self.wfile.write(BODY[offset:offset + 65536])
                self.wfile.flush()
                time.sleep(0.2)
            return
        if kind == "redirect":  # to a host the downloader doesn't trust
            self.send_response(302)
            self.send_header("Location", f"http://localhost:{self.server.server_address[1]}/src-ok")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if kind == "huge":
            return self.send(200, BODY)
        if kind == "endless":  # no length: the client has to stop by itself
            self.send_response(200)
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            for _ in range(64):
                self.wfile.write(BODY[:65536])
            return
        return self.send(404, b"")


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, *_):
        pass


server = Server(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
threading.Thread(target=lambda: (sys.stdin.read(), server.shutdown()), daemon=True).start()
server.serve_forever()

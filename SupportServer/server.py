"""Local-only prototype for a small private diagnostics inbox."""
import argparse
import base64
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import sys
import time
import uuid

import dashboard
import report

RETENTION = 14 * 86400
QUOTAS = {"usage": 4096, "fault": 1024, "manual": 256}
RECORD_PATH = re.compile(r"/reports/([a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12})(\.json)?")


def bucket(data):
    reason = data["reason"]
    return reason if reason in ("usage", "manual") else "fault"


class Inbox(HTTPServer):
    # One writer, one SQLite connection. Buffer requests at the HTTPS proxy.
    def __init__(self, directory, token, port=8765):
        if not re.fullmatch(r"[A-Za-z0-9_-]{32,256}", token or ""):
            raise ValueError("Set MOMONGA_ADMIN_TOKEN to a random URL-safe secret")
        self.auth = b"Basic " + base64.b64encode(("admin:" + token).encode())
        directory = Path(directory)
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        if directory.is_symlink() or directory.stat().st_uid != os.getuid() or directory.stat().st_mode & 0o077:
            raise ValueError("Use a private data directory owned by this account (0700)")
        super().__init__(("127.0.0.1", port), Handler)
        try:
            self.db = sqlite3.connect(directory / "reports.sqlite3")
            self.db.execute("PRAGMA secure_delete=ON")
            self.prepare_storage()
            self.next_cleanup = 0
            self.service_actions()
        except Exception:
            self.server_close()
            raise

    def prepare_storage(self):
        with self.db:
            self.db.execute("BEGIN IMMEDIATE")
            self.db.execute("CREATE TABLE IF NOT EXISTS reports "
                            "(id TEXT PRIMARY KEY, created INTEGER, body TEXT, bucket TEXT NOT NULL)")
            if "bucket" not in {row[1] for row in self.db.execute("PRAGMA table_info(reports)")}:
                self.db.execute("ALTER TABLE reports ADD COLUMN bucket TEXT")
                rows = self.db.execute("SELECT id, body FROM reports").fetchall()
                self.db.executemany("UPDATE reports SET bucket=? WHERE id=?",
                                    ((bucket(json.loads(body)), key) for key, body in rows))
            self.db.execute("CREATE INDEX IF NOT EXISTS reports_created ON reports(created)")
            self.db.execute("CREATE INDEX IF NOT EXISTS reports_bucket_created ON reports(bucket, created)")
            self.trim_usage()

    def trim_usage(self):
        # rowid breaks ties for submissions received in the same second.
        self.db.execute(
            "DELETE FROM reports WHERE rowid IN (SELECT rowid FROM reports WHERE bucket='usage' "
            "ORDER BY created DESC, rowid DESC LIMIT -1 OFFSET ?)", (QUOTAS["usage"],)
        )

    def server_close(self):
        if hasattr(self, "db"):
            self.db.close()
        super().server_close()

    def service_actions(self):
        if time.monotonic() >= self.next_cleanup:
            with self.db:
                self.db.execute("DELETE FROM reports WHERE created <= ?", (int(time.time()) - RETENTION,))
            self.next_cleanup = time.monotonic() + 60

    def add(self, data):
        now = int(time.time())
        key = str(uuid.uuid4())
        group = bucket(data)
        body = json.dumps(data, sort_keys=True, separators=(",", ":"))
        with self.db:
            self.db.execute("DELETE FROM reports WHERE created <= ?", (now - RETENTION,))
            if group != "usage":
                count = self.db.execute("SELECT COUNT(*) FROM reports WHERE bucket=?", (group,)).fetchone()[0]
                if count >= QUOTAS[group]:
                    return None
            self.db.execute("INSERT INTO reports (id, created, body, bucket) VALUES (?, ?, ?, ?)",
                            (key, now, body, group))
            if group == "usage":
                self.trim_usage()
        return key

    def handle_error(self, request, client_address):
        # The default exception handler includes the peer address.
        pass


class Handler(BaseHTTPRequestHandler):
    timeout = 5
    server_version = "Momonga"
    sys_version = ""

    def log_message(self, *args):
        pass

    def parse_request(self):
        if not super().parse_request():
            return False
        # BaseHTTPRequestHandler normalizes repeated leading slashes.
        if self.requestline.split()[1].startswith("//"):
            self.reply(404)
            return False
        return True

    def send_error(self, code, *args, **kwargs):
        self.reply(code)

    def reply(self, code, body=b"", content_type="application/json", filename=None):
        self.close_connection = True
        self.send_response(code)
        if code == 401:
            self.send_header("WWW-Authenticate", 'Basic realm="Momonga Get Help"')
        if filename:
            self.send_header("Content-Disposition", f'attachment; filename="{filename}"')
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy",
                         "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Connection", "close")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_POST(self):
        if self.path != "/v1/reports":
            return self.reply(404)
        if "Transfer-Encoding" in self.headers or "Content-Encoding" in self.headers:
            return self.reply(415)
        types = self.headers.get_all("Content-Type", [])
        if len(types) != 1 or not re.fullmatch(r"application/json(?:;\s*charset=utf-8)?", types[0], re.I):
            return self.reply(415)
        lengths = self.headers.get_all("Content-Length", [])
        if not lengths:
            return self.reply(411)
        if len(lengths) != 1 or not re.fullmatch("[0-9]{1,9}", lengths[0]):
            return self.reply(400)
        size = int(lengths[0])
        if size > report.LIMIT:
            return self.reply(413)
        raw = self.rfile.read(size)
        if len(raw) != size:
            return self.reply(400)
        try:
            data = report.parse(raw)
        except (ValueError, RecursionError):
            return self.reply(400)
        try:
            key = self.server.add(data)
        except sqlite3.Error:
            return self.reply(503)
        if key is None:
            return self.reply(429)
        self.reply(201, json.dumps({"id": key}).encode())

    def do_GET(self):
        credentials = self.headers.get_all("Authorization", [])
        if len(credentials) != 1 or not secrets.compare_digest(credentials[0].encode("latin1"), self.server.auth):
            return self.reply(401)
        db = self.server.db
        cutoff = int(time.time()) - RETENTION
        index = re.fullmatch(r"/(?:\?page=([1-9][0-9]{0,3}))?", self.path)
        if index:
            page = int(index[1] or 1)
            rows = db.execute(
                "SELECT id, created, body FROM reports WHERE created > ? ORDER BY created DESC, rowid DESC LIMIT ? OFFSET ?",
                (cutoff, dashboard.PAGE_SIZE + 1, (page-1) * dashboard.PAGE_SIZE)
            ).fetchall()
            return self.reply(200, dashboard.inbox(rows, page), "text/html; charset=utf-8")
        record = RECORD_PATH.fullmatch(self.path)
        if not record:
            return self.reply(404)
        row = db.execute("SELECT id, created, body FROM reports WHERE id=? AND created>?",
                         (record[1], cutoff)).fetchone()
        if not row:
            return self.reply(404)
        if record[2]:
            return self.reply(200, row[2].encode(), filename=record[1] + ".json")
        self.reply(200, dashboard.report_detail(row), "text/html; charset=utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data-dir", type=Path, default=Path.home() / ".local/share/momonga-help")
    parser.add_argument("--port", type=int, default=8765)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        with Inbox(args.data_dir, os.environ.pop("MOMONGA_ADMIN_TOKEN", ""), args.port) as inbox:
            print(f"Get Help listening at http://127.0.0.1:{inbox.server_port}/", flush=True)
            inbox.serve_forever()
    except KeyboardInterrupt:
        pass
    except ValueError as error:
        sys.exit(str(error))
    except (OSError, sqlite3.Error):
        sys.exit("Cannot start or continue running Get Help. Check the private data directory and port.")

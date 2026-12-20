"""Loopback-only diagnostics inbox. Proxy only POST /v1/reports over HTTPS."""
import argparse
import base64
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import sys
import time
from urllib.parse import parse_qsl
import uuid

import dashboard
import report

RETENTION = 14 * 86400
QUOTAS = {"usage": 4096, "fault": 1024, "manual": 256}
RECORD_PATH = re.compile(r"/reports/([a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12})(\.json)?")
REQUEST_KEY = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-4[0-9a-fA-F]{3}-[89aAbB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}")
FILTERS = {"bucket": QUOTAS, "issue": report.ISSUES, "frequency": report.FREQUENCIES,
           "reason": report.REASONS, "host": report.HOSTS}


class RetryConflict(Exception):
    pass


def metadata(data):
    reason = data["reason"]
    bucket = reason if reason in ("usage", "manual") else "fault"
    feedback = data.get("feedback", {})
    return bucket, data["version"], reason, data.get("host"), feedback.get("issue"), feedback.get("frequency")


def parse_index(path):
    # Only accept the ASCII form fields. Unknown and repeated parameters are ambiguous.
    if path == "/":
        return {}, 1
    match = re.fullmatch(r"/\?([a-zA-Z0-9_.=&-]{1,320})", path)
    if not match:
        raise ValueError
    pairs = parse_qsl(match[1], keep_blank_values=True, strict_parsing=True, max_num_fields=8)
    fields = dict(pairs)
    if len(fields) != len(pairs) or fields.keys() - FILTERS.keys() - {"q", "version", "page"}:
        raise ValueError
    page = fields.pop("page", "1")
    if not re.fullmatch(r"[1-9][0-9]{0,3}", page):
        raise ValueError
    params = {k: v for k, v in fields.items() if v}
    for key, choices in FILTERS.items():
        if key in params and params[key] not in choices:
            raise ValueError
    if "version" in params and not report.VERSION.fullmatch(params["version"]):
        raise ValueError
    if "q" in params:
        prefix = params["q"].lower()
        digits = prefix.replace("-", "")
        if not re.fullmatch(r"[0-9a-f]{1,32}", digits):
            raise ValueError
        if "-" in prefix and not str(uuid.UUID(hex=digits.ljust(32, "0"))).startswith(prefix):
            raise ValueError
        params["q"] = prefix
    return params, int(page)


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
            self.db.execute("DELETE FROM reports WHERE created <= ?", (int(time.time()) - RETENTION,))
            # Keep list queries off the report bodies, which can each contain 64 events.
            columns = {row[1] for row in self.db.execute("PRAGMA table_info(reports)")}
            for name in ("bucket", "version", "reason", "host", "issue", "frequency", "retry_hash"):
                if name not in columns:
                    self.db.execute(f"ALTER TABLE reports ADD COLUMN {name} TEXT")
            last = 0
            while rows := self.db.execute("SELECT rowid, body FROM reports WHERE version IS NULL AND rowid > ? "
                                          "ORDER BY rowid LIMIT 100", (last,)).fetchall():
                self.db.executemany("UPDATE reports SET bucket=?, version=?, reason=?, host=?, issue=?, frequency=? "
                                    "WHERE rowid=?", ((*metadata(json.loads(body)), key) for key, body in rows))
                last = rows[-1][0]
            self.db.execute("CREATE UNIQUE INDEX IF NOT EXISTS reports_retry ON reports(retry_hash) "
                            "WHERE retry_hash IS NOT NULL")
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

    def add(self, data, retry_hash=None):
        now = int(time.time())
        info = metadata(data)
        group = info[0]
        body = json.dumps(data, sort_keys=True, separators=(",", ":"))
        with self.db:
            self.db.execute("DELETE FROM reports WHERE created <= ?", (now - RETENTION,))
            if retry_hash:
                prior = self.db.execute("SELECT id, body FROM reports WHERE retry_hash=?", (retry_hash,)).fetchone()
                if prior:
                    if prior[1] != body:
                        raise RetryConflict
                    return prior[0]
            if group != "usage":
                count = self.db.execute("SELECT COUNT(*) FROM reports WHERE bucket=?", (group,)).fetchone()[0]
                if count >= QUOTAS[group]:
                    return None
            key = str(uuid.uuid4())
            self.db.execute("INSERT INTO reports (id, created, body, bucket, version, reason, host, issue, "
                            "frequency, retry_hash) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                            (key, now, body, *info, retry_hash))
            if group == "usage":
                self.trim_usage()
        return key

    def listing(self, cutoff, params, page):
        totals = dict(self.db.execute("SELECT bucket, COUNT(*) FROM reports WHERE created > ? GROUP BY bucket",
                                      (cutoff,)))
        where = " WHERE created > ?"
        values = [cutoff]
        for field in (*FILTERS, "version"):
            if field in params:
                where += f" AND {field}=?"
                values.append(params[field])
        if "q" in params:
            where += " AND replace(id, '-', '') LIKE ?"
            values.append(params["q"].replace("-", "") + "%")
        count = self.db.execute("SELECT COUNT(*) FROM reports" + where, values).fetchone()[0]
        rows = self.db.execute("SELECT id, created, body FROM reports" + where +
                               " ORDER BY created DESC, rowid DESC LIMIT ? OFFSET ?",
                               (*values, dashboard.PAGE_SIZE, (page-1) * dashboard.PAGE_SIZE)).fetchall()
        return dashboard.inbox(rows, page, params, count, totals, QUOTAS)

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
                         "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Connection", "close")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_POST(self):
        if self.path != "/v1/reports":
            return self.reply(404)
        keys = self.headers.get_all("Idempotency-Key", [])
        if len(keys) > 1 or (keys and not REQUEST_KEY.fullmatch(keys[0])):
            return self.reply(400)
        retry_hash = sha256(keys[0].lower().encode("ascii")).hexdigest() if keys else None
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
            key = self.server.add(data, retry_hash)
        except RetryConflict:
            return self.reply(409)
        except sqlite3.Error:
            return self.reply(503)
        if key is None:
            return self.reply(429)
        self.reply(201, json.dumps({"id": key}).encode())

    def do_GET(self):
        hosts = self.headers.get_all("Host", [])
        if (len(hosts) != 1 or not re.fullmatch(r"(?:127\.0\.0\.1|localhost)(?::[0-9]{1,5})?", hosts[0], re.I)
                or any(key.lower() == "forwarded" or key.lower().startswith("x-forwarded-") for key in self.headers)):
            return self.reply(403)
        credentials = self.headers.get_all("Authorization", [])
        if len(credentials) != 1 or not secrets.compare_digest(credentials[0].encode("latin1"), self.server.auth):
            return self.reply(401)
        try:
            self.admin()
        except sqlite3.Error:
            self.reply(503)

    def admin(self):
        db = self.server.db
        cutoff = int(time.time()) - RETENTION
        record = RECORD_PATH.fullmatch(self.path)
        if not record:
            try:
                params, page = parse_index(self.path)
            except ValueError:
                return self.reply(404)
            return self.reply(200, self.server.listing(cutoff, params, page), "text/html; charset=utf-8")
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

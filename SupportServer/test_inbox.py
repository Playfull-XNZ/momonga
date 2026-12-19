import base64
from contextlib import redirect_stderr
from http.client import HTTPConnection
from io import StringIO
import json
from pathlib import Path
import secrets
import sqlite3
import tempfile
import time
import unittest
from unittest.mock import patch
import uuid

import report
import server

SAMPLE = {
    "schema": 2, "version": "1.3.3", "macOS": "27.3.0", "arch": "arm64",
    "context": {"build": "123", "scheme": "wanxiang", "voice": "apple", "stream": True,
                "polish": False, "stage": "processing", "ime": True},
    "reason": "insertFailed", "host": "safari",
    "events": [{"ms": -50, "kind": "voiceStart"}, {"ms": 0, "kind": "insertFailed"}]
}


class InboxTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        self.secret = secrets.token_urlsafe(32)
        self.auth = "Basic " + base64.b64encode(("admin:" + self.secret).encode()).decode()
        self.inbox = server.Inbox(self.directory, self.secret, port=0)
        self.inbox.timeout = 2
        self.addCleanup(self.inbox.server_close)

    def request(self, path, status, *, body=None, auth=None, headers=None):
        client = HTTPConnection(*self.inbox.server_address, timeout=2)
        try:
            client.putrequest("GET" if body is None else "POST", path)
            if auth is not None:
                client.putheader("Authorization", auth)
            if headers is None and body is not None:
                headers = [("Content-Type", "application/json"), ("Content-Length", str(len(body)))]
            for key, val in headers or []:
                client.putheader(key, val)
            client.endheaders(body)
            self.inbox.handle_request()
            response = client.getresponse()
            self.assertEqual(response.status, status)
            self.assertEqual(response.getheader("Cache-Control"), "no-store")
            return response.read(), response.headers
        finally:
            client.close()

    def submit(self, data=SAMPLE):
        raw, _ = self.request("/v1/reports", 201, body=json.dumps(data).encode())
        receipt = json.loads(raw)
        self.assertEqual(set(receipt), {"id"})
        self.assertEqual(uuid.UUID(receipt["id"]).version, 4)
        return "/reports/" + receipt["id"]

    def test_private_dashboard_and_download(self):
        self.assertEqual(self.inbox.server_address[0], "127.0.0.1")
        self.assertEqual(self.inbox.db.execute("PRAGMA secure_delete").fetchone(), (1,))
        output = StringIO()
        with redirect_stderr(output):
            path = self.submit()
            self.assertNotEqual(path, self.submit())
            for route in ("/", path, path + ".json"):
                for auth in (None, "Basic wrong", "Bearer " + self.secret):
                    data, headers = self.request(route, 401, auth=auth)
                    self.assertEqual(data, b"")
                    self.assertIn("Basic", headers["WWW-Authenticate"])
            html, headers = self.request("/", 200, auth=self.auth)
            self.assertIn("frame-ancestors 'none'", headers["Content-Security-Policy"])
            self.assertIn(path.encode(), html)
            detail, _ = self.request(path, 200, auth=self.auth)
            self.assertIn("Safari", detail.decode())
            self.assertIn("macOS 27.3.0", detail.decode())
            self.assertLess(detail.index(b"voiceStart"), detail.index(b"insertFailed"))
            data, headers = self.request(path + ".json", 200, auth=self.auth)
            self.assertEqual(json.loads(data), SAMPLE)
            self.assertIn("attachment", headers["Content-Disposition"])
            self.assertNotIn(b"127.0.0.1", data)
            self.assertNotIn(self.secret.encode(), html + detail + data)
            self.request("/../reports.sqlite3", 404, auth=self.auth)
            self.request(path + ".json?raw", 404, auth=self.auth)
        self.assertEqual(output.getvalue(), "")
        self.assertNotIn(self.secret.encode(), (self.directory / "reports.sqlite3").read_bytes())

    def test_valid_boundaries(self):
        for reason in report.REASONS:
            data = {**SAMPLE, "arch": "x86_64", "reason": reason,
                    "events": [{"ms": -120000, "kind": "imeEnter"}] * 63 + [{"ms": 0, "kind": reason}]}
            del data["host"]
            path = self.submit(data)
            raw, _ = self.request(path + ".json", 200, auth=self.auth)
            self.assertNotIn("host", json.loads(raw))
        for kind in report.EVENTS:
            if kind == "reportReady":
                continue
            self.submit({**SAMPLE, "events": [{"kind": kind, "ms": 0}, SAMPLE["events"][-1]]})
        self.request("/?page=2", 200, auth=self.auth)

    def test_fault_then_recovery_before_report(self):
        ready = {"ms": 0, "kind": "reportReady"}
        for reason in report.REASONS.keys() - {"manual", "usage"}:
            events = [{"ms": -2000, "kind": reason}, {"ms": -300, "kind": "inlineRestored"}, ready]
            sample = {**SAMPLE, "reason": reason, "events": events}
            path = self.submit(sample)
            detail, _ = self.request(path, 200, auth=self.auth)
            self.assertIn("生成报告", detail.decode())
            self.assertEqual(detail.count(reason.encode()), 1)
            data, _ = self.request(path + ".json", 200, auth=self.auth)
            self.assertEqual(json.loads(data), sample)
        failure = {"kind": "insertFailed", "ms": -20}
        for reason, events in [
            ("reportReady", [ready]), ("insertFailed", [ready]), ("noClient", [failure, ready]),
            ("manual", [{"kind": "manual", "ms": -20}, ready]),
            ("usage", [{"kind": "usage", "ms": -20}, ready]),
            ("insertFailed", [failure, {**ready, "ms": -1}]),
            ("insertFailed", [failure, ready, ready]),
            ("insertFailed", [ready, SAMPLE["events"][-1]]),
        ]:
            with self.subTest(reason=reason, events=events):
                self.request("/v1/reports", 400, body=json.dumps({**SAMPLE, "reason": reason, "events": events}).encode())

    def test_usage_context_and_per_event_apps(self):
        bundle = "a" * 63 + "." + "b" * 62 + ".c"
        self.assertEqual(len(bundle), 128)
        sample = {**SAMPLE, "reason": "usage", "app": "com.apple.Safari",
                  "events": [{"kind": "imeEnter", "ms": -120000, "host": "xcode", "app": "com.apple.dt.Xcode"},
                             {"kind": "clientChange", "ms": -150, "app": bundle},
                             {"kind": "compositionCommit", "ms": -100, "host": "safari"},
                             {"kind": "usage", "ms": 0}]}
        path = self.submit(sample)
        html, _ = self.request(path, 200, auth=self.auth)
        page = html.decode()
        for text in ("使用汇总", "万象", "Apple", "123", "处理中", "Xcode", "com.apple.Safari",
                     "com.apple.dt.Xcode", bundle, "流式", "整理"):
            self.assertIn(text, page)
        self.assertLess(page.index("com.apple.dt.Xcode"), page.index(bundle))
        body, _ = self.request(path + ".json", 200, auth=self.auth)
        self.assertEqual(json.loads(body), sample)
        for name, values in (("scheme", ("wanxiang", "rimeIce", "other")),
                             ("voice", ("off", "apple", "doubao", "qwen", "dashscope", "openAI", "other")),
                             ("stage", ("idle", "recording", "processing")),
                             ("build", ("0", "1234567890"))):
            for value in values:
                path = self.submit({**sample, "context": {**sample["context"], name: value}})
                self.request(path, 200, auth=self.auth)

    def test_audio_summary_limits_and_privacy(self):
        audio = {"durationMs": 8400, "pauses": 2, "pauseMs": 1500}
        path = self.submit({**SAMPLE, "audio": audio})
        html, _ = self.request(path, 200, auth=self.auth)
        for label in ("听写时长", "停顿次数", "停顿总时长", "8.4 秒", "2 次", "1.5 秒"):
            self.assertIn(label, html.decode())
        body, _ = self.request(path + ".json", 200, auth=self.auth)
        self.assertEqual(json.loads(body)["audio"], audio)
        self.submit({**SAMPLE, "audio": dict.fromkeys(audio, 0)})
        self.submit({**SAMPLE, "audio": {"durationMs": 86400000, "pauses": 172800, "pauseMs": 86400000}})
        bad = [None, [], "raw", {**audio, "raw": "private"}, {**audio, "waveform": []},
               {**audio, "pauseOffsets": [42]}, {**audio, "durationMs": 86400001},
               {**audio, "pauses": 172801}, {**audio, "pauseMs": 8401}]
        for key in audio:
            bad.append({k: v for k, v in audio.items() if k != key})
            bad.extend({**audio, key: x} for x in (False, -1, "1", 1.0, None))
        for invalid in bad:
            with self.subTest(audio=invalid):
                self.request("/v1/reports", 400, body=json.dumps({**SAMPLE, "audio": invalid}).encode())
        event = {**SAMPLE["events"][-1], "audio": audio}
        self.request("/v1/reports", 400, body=json.dumps({**SAMPLE, "events": [event]}).encode())

    def test_full_window_fits_request_limit(self):
        app = "a" * 63 + "." + "b" * 62 + ".c"
        context = {**SAMPLE["context"], "build": "1234567890", "voice": "dashscope"}
        event = {"ms": -120000, "kind": "compositionCancel", "app": app, "host": "textedit"}
        sample = {**SAMPLE, "app": app, "context": context, "reason": "processingFailed",
                  "audio": {"durationMs": 86400000, "pauses": 172800, "pauseMs": 86400000},
                  "events": [event] * 63 + [{**event, "ms": 0, "kind": "processingFailed"}]}
        body = json.dumps(sample, separators=(",", ":")).encode()
        self.assertLessEqual(len(body), report.LIMIT)
        self.request("/v1/reports", 201, body=body.ljust(report.LIMIT))

    def test_reject_invalid_app_and_context(self):
        start, end = SAMPLE["events"]
        context = SAMPLE["context"]
        def reject(changes):
            self.request("/v1/reports", 400, body=json.dumps({**SAMPLE, **changes}).encode())

        for app in ("com", "com.", ".app", "com..app", "com.-app", "-com.app", "com.file_name",
                    "/Applications/app", "com.apple/Safari", "com.example\n", "com.测试",
                    "com.<script>", "com.test?token=x", "a" * 64 + ".b",
                    "a" * 63 + "." + "b" * 63 + ".c", 0, False, None, [], {}):
            with self.subTest(app=app):
                reject({"app": app})
                reject({"events": [{**start, "app": app}, end]})
        for host in ("com.apple.Safari", True, None, []):
            reject({"events": [start, {**end, "host": host}]})
        for name in context:
            reject({"context": {k: v for k, v in context.items() if k != name}})
        for invalid in (None, {}, [], {"scheme": "other"}):
            reject({"context": invalid})
        for name, values in (("build", ("", 123, "１", "2.1", "2\n", "12345678901")),
                             ("voice", ("custom", [], None)), ("stage", ("cancelled",)),
                             ("scheme", ("rime",)), ("text", ("private",)),
                             ("stream", (0, 1)), ("polish", ("true",)), ("ime", (None, 0))):
            for value in values:
                reject({"context": {**context, name: value}})
        encoded = json.dumps(SAMPLE).encode()
        self.request("/v1/reports", 400, body=encoded.replace(b'"ime": true', b'"ime": false, "ime": true'))
        missing = dict(SAMPLE)
        del missing["context"]
        self.request("/v1/reports", 400, body=json.dumps(missing).encode())
        self.assertEqual(self.inbox.db.execute("SELECT COUNT(*) FROM reports").fetchone(), (0,))

    def test_old_reports_remain_readable_but_cannot_be_submitted(self):
        old = {**SAMPLE, "schema": 1}
        del old["context"]
        raw = json.dumps(old)
        path = "/reports/" + self.inbox.add(old)
        self.request("/v1/reports", 400, body=raw.encode())
        for route in ("/", path, path + ".json"):
            self.request(route, 200, auth=self.auth)

    def test_reject_private_fields_bad_types_and_timeline(self):
        start, end = SAMPLE["events"]
        bad_changes = [
            {"schema": True}, {"schema": 2.0}, {"schema": 1}, {"schema": 3}, {"version": "1.2"},
            {"macOS": "27.3.0\n"}, {"version": "1.2.３"}, {"version": "1.123456.6"},
            {"host": "com.example.private"}, {"host": None}, {"host": []},
            {"userId": "abc"}, {"ip": "127.0.0.1"}, {"arch": "unknown"},
            {"reason": "<script>"}, {"reason": "manual"}, {"events": []},
            {"events": [start] * 64 + [end]}, {"events": [{**end, "ms": False}]},
            {"events": [{**end, "ms": 0.0}]}, {"events": [{**end, "ms": -1}]},
            {"events": [{**start, "ms": 1}, end]}, {"events": [{**start, "ms": -120001}, end]},
            {"events": [start, {**start, "ms": -80}, end]}, {"events": [{**start, "text": "private"}, end]},
            {"events": [{"ms": -10, "kind": "/Users/private"}, end]}, {"events": [None]},
        ]
        for change in bad_changes:
            with self.subTest(change=change):
                body = json.dumps({**SAMPLE, **change}).encode()
                self.request("/v1/reports", 400, body=body)
        encoded = json.dumps(SAMPLE).encode()
        for body in (b"\xff", b"{}", b"[]", b"[" * 2000 + b"]" * 2000,
                     b'{"host":"hidden",' + encoded[1:],
                     encoded.replace(b'"ms": 0', b'"ms": 0, "ms": 0')):
            self.request("/v1/reports", 400, body=body)
        self.assertEqual(self.inbox.db.execute("SELECT COUNT(*) FROM reports").fetchone(), (0,))

    def test_path_type_and_length(self):
        data = json.dumps(SAMPLE).encode()
        length = ("Content-Length", str(len(data)))
        mime = ("Content-Type", "application/json")
        self.request("/v1/reports?x=1", 404, body=data)
        self.request("//v1/reports", 404, body=data)
        self.request("/v1/reports", 413, body=b" " * (report.LIMIT + 1))
        for headers, status in [
            ([mime], 411), ([mime, length, length], 400), ([mime, ("Content-Length", "-1")], 400),
            ([length, ("Content-Type", "text/plain")], 415), ([length, mime, ("Transfer-Encoding", "chunked")], 415),
            ([mime, length, ("Content-Encoding", "gzip")], 415)
        ]:
            self.request("/v1/reports", status, body=data, headers=headers)

    def test_expiration_and_capacity(self):
        with patch.dict(server.QUOTAS, fault=1):
            path = self.submit()
            self.request("/v1/reports", 429, body=json.dumps(SAMPLE).encode())
            with patch.object(server.time, "time", return_value=time.time() + 14 * 86400):
                self.request(path + ".json", 404, auth=self.auth)
                self.inbox.next_cleanup = 0
                self.inbox.service_actions()
                self.assertEqual(self.inbox.db.execute("SELECT COUNT(*) FROM reports").fetchone(), (0,))
                self.submit()

    def test_usage_cannot_block_or_evict_faults(self):
        usage = {**SAMPLE, "reason": "usage", "events": [{"ms": 0, "kind": "usage"}]}
        manual = {**SAMPLE, "reason": "manual", "events": [{"ms": 0, "kind": "manual"}]}
        with patch.dict(server.QUOTAS, usage=2, fault=1, manual=1), patch.object(server.time, "time", return_value=time.time()):
            oldest = self.submit(usage)
            second = self.submit(usage)
            feedback = self.submit(manual)
            self.request("/v1/reports", 429, body=json.dumps(manual).encode())
            fault = self.submit()
            latest = self.submit(usage)
            self.request("/v1/reports", 429, body=json.dumps(SAMPLE).encode())
            self.request(oldest + ".json", 404, auth=self.auth)
            for path in (second, feedback, fault, latest):
                self.request(path + ".json", 200, auth=self.auth)
            self.assertEqual(self.inbox.db.execute("SELECT COUNT(*) FROM reports").fetchone(), (4,))

    def test_upgrade_classifies_existing_reports_and_preserves_expiry(self):
        # Pre-quota inbox, already full of usage summaries. Restart must allow new faults.
        self.inbox.server_close()
        now = int(time.time())
        with sqlite3.connect(self.directory / "reports.sqlite3") as db:
            db.execute("DROP TABLE reports")
            db.execute("CREATE TABLE reports (id TEXT PRIMARY KEY, created INTEGER, body TEXT)")
            rows = [(str(uuid.uuid4()), now - age, json.dumps({
                **SAMPLE, "reason": "usage", "events": [{"ms": 0, "kind": "usage"}]
            })) for age in (1, 4, 2, 3)]
            db.executemany("INSERT INTO reports VALUES (?, ?, ?)", rows)
        db.close()
        with patch.dict(server.QUOTAS, usage=2, fault=1):
            self.inbox = server.Inbox(self.directory, self.secret, port=0)
            self.addCleanup(self.inbox.server_close)
            self.inbox.timeout = 2
            self.submit()
            for key, created, _ in rows:
                self.request("/reports/" + key, 200 if created >= now - 2 else 404, auth=self.auth)
            self.assertEqual(self.inbox.db.execute("SELECT MIN(created) FROM reports").fetchone(), (now - 2,))

    def test_no_insecure_defaults(self):
        for secret in (None, "", "password", " " * 64):
            with self.assertRaises(ValueError):
                server.Inbox(self.directory, secret, port=0)
        self.directory.chmod(0o755)
        with self.assertRaises(ValueError):
            server.Inbox(self.directory, self.secret, port=0)


if __name__ == "__main__":
    unittest.main()

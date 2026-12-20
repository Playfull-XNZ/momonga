import base64
from contextlib import redirect_stderr
from http.client import HTTPConnection
from io import StringIO
import json
from pathlib import Path
import re
import secrets
import sqlite3
import tempfile
import time
import unittest
from unittest.mock import patch
from urllib.parse import urlencode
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
MANUAL = {
    **SAMPLE, "reason": "manual", "version": "1.4.0",
    "events": [{"ms": -800, "kind": "receiptUncertain"}, {"ms": 0, "kind": "manual"}],
    "feedback": {"issue": "missingText", "frequency": "sometimes"},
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
            client.putrequest("GET" if body is None else "POST", path,
                              skip_host=any(k.lower() == "host" for k, _ in headers or []))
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

    def post_keyed(self, data, *keys, status=201):
        body = json.dumps(data).encode()
        headers = [("Content-Type", "application/json"), ("Content-Length", str(len(body)))]
        headers.extend(("Idempotency-Key", key) for key in keys)
        return self.request("/v1/reports", status, body=body, headers=headers)[0]

    def post_from(self, data, *addresses, status=201, key=None):
        body = json.dumps(data).encode()
        headers = [("Content-Type", "application/json"), ("Content-Length", str(len(body)))]
        headers.extend(("X-Real-IP", address) for address in addresses)
        if key:
            headers.append(("Idempotency-Key", key))
        return self.request("/v1/reports", status, body=body, headers=headers)[0]

    def test_retries_do_not_duplicate_extend_or_evict_reports(self):
        key = str(uuid.uuid4())
        now = int(time.time())
        with patch.dict(server.QUOTAS, manual=1), patch.object(server.time, "time", return_value=now) as clock:
            raw = self.post_keyed(MANUAL, key)
            path = "/reports/" + json.loads(raw)["id"]
            clock.return_value += server.RETENTION - 1
            self.assertEqual(self.post_keyed(dict(reversed(list(MANUAL.items()))), key.upper()), raw)
            self.post_keyed(SAMPLE, key, status=409)
            self.post_keyed(MANUAL, str(uuid.uuid4()), status=429)
            self.assertEqual(self.inbox.db.execute("SELECT count(*), min(created) FROM reports").fetchone(), (1, now))
            self.inbox.server_close()
            self.inbox = server.Inbox(self.directory, self.secret, port=0)
            self.addCleanup(self.inbox.server_close)
            self.assertEqual(self.post_keyed(MANUAL, key), raw)
            for route in ("/", path, path + ".json"):
                body, _ = self.request(route, 200, auth=self.auth)
                self.assertNotIn(key.encode(), body)
            self.assertNotIn(key.encode(), (self.directory / "reports.sqlite3").read_bytes())
            clock.return_value += 1
            self.request(path, 404, auth=self.auth)
            self.assertNotEqual(self.post_keyed(MANUAL, key), raw)
        usage = {**SAMPLE, "reason": "usage", "events": [{"ms": 0, "kind": "usage"}]}
        with patch.dict(server.QUOTAS, usage=1):
            key = str(uuid.uuid4())
            original = self.post_keyed(usage, key)
            self.assertEqual(self.post_keyed(usage, key), original)
            self.post_keyed(usage, str(uuid.uuid4()))
            self.assertNotEqual(self.post_keyed(usage, key), original)

    def test_reject_invalid_or_duplicate_retry_header(self):
        key = str(uuid.uuid4())
        for keys in [("",), ("not-a-uuid",), (key.replace("-", ""),), (key, key),
                     (key + "," + key,), (key[:14] + "1" + key[15:],), (key[:19] + "0" + key[20:],)]:
            with self.subTest(keys=keys):
                self.post_keyed(MANUAL, *keys, status=400)
        self.assertEqual(self.inbox.db.execute("SELECT count(*) FROM reports").fetchone(), (0,))

    def test_proxy_may_only_submit_and_retries_still_require_valid_data(self):
        key = str(uuid.uuid4())
        body = json.dumps(MANUAL).encode()
        proxy = [("Host", "example.invalid"), ("X-Forwarded-Proto", "https")]
        raw, _ = self.request("/v1/reports", 201, body=body, headers=proxy + [
            ("Content-Type", "application/json"), ("Content-Length", str(len(body))), ("Idempotency-Key", key)])
        self.post_keyed({**MANUAL, "text": "private"}, key, status=400)
        self.post_keyed({**MANUAL, "version": "1.4.1"}, key, status=409)
        self.assertEqual(self.post_keyed(MANUAL, key), raw)
        path = "/reports/" + json.loads(raw)["id"]
        self.request(path, 403, auth=self.auth, headers=proxy)
        self.request(path + ".json", 403, auth=self.auth, headers=proxy)
        self.request("/", 403, auth=self.auth, headers=[("Host", "localhost"), ("Host", "localhost")])
        self.request("/", 403, auth=self.auth, headers=[("Host", "localhost.example.invalid")])

    def test_feedback_enums_and_timeline(self):
        events = ("noSpeech", "voiceReady", "voiceFinal", "voiceFallback", "receiptUncertain", "clipboardCopy",
                  "voiceShortcut", "voiceRetried", "previewStarted", "updateStart", "updateDone",
                  "schemeChanged", "appStarted")
        for issue in ("pinyin", "candidates", "switching", "dictation", "missingText", "wrongTarget",
                      "duplicateText", "voiceShortcut", "audio", "slow", "crash", "update", "other"):
            for frequency in ("once", "sometimes", "always"):
                data = {**MANUAL, "feedback": {"issue": issue, "frequency": frequency},
                        "events": [{"ms": i - len(events), "kind": kind} for i, kind in enumerate(events)]
                                  + [{"ms": 0, "kind": "manual"}]}
                path = self.submit(data)
                body, _ = self.request(path + ".json", 200, auth=self.auth)
                self.assertEqual(json.loads(body), data)
                page = self.request(path, 200, auth=self.auth)[0].decode()
                self.assertIn(report.ISSUES[issue], page)
                self.assertIn(report.FREQUENCIES[frequency], page)
                self.assertEqual(sorted(events, key=page.index), list(events))
        for kind in events:
            bad = {**SAMPLE, "reason": kind, "events": [{"ms": 0, "kind": kind}]}
            self.request("/v1/reports", 400, body=json.dumps(bad).encode())

    def test_feedback_rejects_text_extra_fields_and_nonmanual_reports(self):
        feedback = MANUAL["feedback"]
        bad = [None, [], "private", {}, {"issue": "audio"}, {"frequency": "once"},
               {**feedback, "text": "private"}, {**feedback, "issue": "voiceFinal"}]
        bad += [{**feedback, field: value} for field in feedback
                for value in ("", "private", 10, False, None, {}, [])]
        for item in bad:
            self.request("/v1/reports", 400, body=json.dumps({**MANUAL, "feedback": item}).encode())
        for reason in report.REASONS.keys() - {"manual"}:
            data = {**MANUAL, "reason": reason, "events": [{"ms": 0, "kind": reason}]}
            self.request("/v1/reports", 400, body=json.dumps(data).encode())
        encoded = json.dumps(MANUAL).encode()
        self.request("/v1/reports", 400, body=encoded.replace(b'"issue":', b'"issue": "other", "issue":'))
        self.assertEqual(self.inbox.db.execute("SELECT count(*) FROM reports").fetchone(), (0,))

    def test_maximum_manual_window_fits(self):
        app = "a" * 63 + "." + "b" * 62 + ".c"
        event = {"ms": -120000, "kind": "compositionCancel", "app": app, "host": "textedit"}
        data = {**MANUAL, "app": app, "arch": "x86_64", "host": "textedit",
                "version": "99999.99999.99999", "macOS": "99999.99999.99999",
                "feedback": {"issue": "duplicateText", "frequency": "sometimes"},
                "context": {**SAMPLE["context"], "build": "1234567890", "voice": "dashscope"},
                "audio": {"durationMs": 86400000, "pauses": 172800, "pauseMs": 86400000},
                "events": [event] * 63 + [{**event, "ms": 0, "kind": "manual"}]}
        raw = json.dumps(data, separators=(",", ":")).encode()
        self.assertLessEqual(len(raw), report.LIMIT)
        self.request("/v1/reports", 201, body=raw.ljust(report.LIMIT))

    def test_dashboard_search_filters_pagination_and_expiry(self):
        now = int(time.time())
        with patch.object(server.time, "time", return_value=now) as clock:
            old = self.submit(MANUAL)
            clock.return_value += 1
            fault = self.submit()
            automatic = self.submit({**SAMPLE, "version": MANUAL["version"]})
            first = self.submit(MANUAL)
            second = self.submit(MANUAL)
            latest = self.submit({**MANUAL, "host": "chrome", "feedback": {"issue": "audio", "frequency": "once"}})
            def listing(**query):
                return self.request("/?" + urlencode(query), 200, auth=self.auth)[0].decode()
            receipt = first.split("/")[-1]
            for query in (receipt, receipt.upper(), receipt.replace("-", ""), receipt[:8], receipt[:12]):
                page = listing(q=query)
                self.assertIn(first, page)
                self.assertNotIn(second, page)
            self.assertIn(fault, listing(reason="insertFailed", version="1.3.3"))
            self.assertNotIn(automatic, listing(reason="insertFailed", version="1.3.3"))
            self.assertNotIn(fault, listing(bucket="manual"))
            self.assertIn(latest, listing(issue="audio"))
            self.assertNotIn(first, listing(frequency="once"))
            self.assertNotIn(latest, listing(host="safari"))
            query = dict(bucket="manual", version="1.4.0", issue="missingText", frequency="sometimes")
            with patch.object(server.dashboard, "PAGE_SIZE", 1):
                page = listing(**query)
                self.assertIn(second, page)
                self.assertNotIn(first, page)
                self.assertIn("page=2", page)
                self.assertIn("issue=missingText", page)
                self.assertIn("frequency=sometimes", page)
                self.assertIn(first, listing(page=2, **query))
                self.assertIn(old, listing(page=3, **query))
            clock.return_value = now + server.RETENTION
            page = listing(**query)
            self.assertNotIn(old, page)
            self.assertIn("匹配 2 份", page)
            self.assertNotIn(old, listing(q=old.split("/")[-1]))
            self.request(old + ".json", 404, auth=self.auth)
            clock.return_value += 1
            self.assertIn("暂无报告", self.request("/", 200, auth=self.auth)[0].decode())

    def test_dashboard_filter_guard_and_admin_boundary(self):
        path = self.submit(MANUAL)
        for query in ("q=ZZZZ", "q=---", "q=" + "a"*37, "page=0", "page=2&page=1", "period=all",
                      "issue=private", "frequency=10", "version=../", "host=abc", "bucket=fake",
                      "q=a%00", "q=<script>", "reason=voiceFinal", "q=a&q=", "q=%FF"):
            self.request("/?" + query, 401)
            self.request("/?" + query, 404, auth=self.auth)
        for url in ("/", "/?bucket=manual", path, path + ".json"):
            self.request(url, 401, auth=self.auth, headers=[("Authorization", self.auth)])
            for header in ("Forwarded", "X-Forwarded-For", "X-Forwarded-Host", "Host"):
                self.request(url, 403, auth=self.auth, headers=[(header, "example.invalid")])
        html, headers = self.request("/", 200, auth=self.auth, headers=[("Host", "localhost:18765")])
        self.assertIn("form-action 'self'", headers["Content-Security-Policy"])
        self.assertNotIn(b"<script", html)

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
               {"durationMs": 0, "pauses": 1, "pauseMs": 0}, {**audio, "pauseMs": 999},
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

    def test_existing_quota_inbox_is_searchable_across_migration_batches(self):
        self.inbox.server_close()
        now = int(time.time())
        with sqlite3.connect(self.directory / "reports.sqlite3") as db:
            db.execute("DROP TABLE reports")
            db.execute("CREATE TABLE reports (id TEXT PRIMARY KEY, created INTEGER, body TEXT, bucket TEXT NOT NULL)")
            reports = [(str(uuid.uuid4()), now, json.dumps(SAMPLE), "fault") for _ in range(105)]
            db.executemany("INSERT INTO reports VALUES (?, ?, ?, ?)", reports)
            db.execute("INSERT INTO reports VALUES (?, ?, ?, ?)",
                       (str(uuid.uuid4()), now-server.RETENTION, json.dumps(SAMPLE), "fault"))
        db.close()
        self.inbox = server.Inbox(self.directory, self.secret, port=0)
        self.addCleanup(self.inbox.server_close)
        query = "/?bucket=fault&version=1.3.3&reason=insertFailed&host=safari"
        html, _ = self.request(query, 200, auth=self.auth)
        self.assertIn("匹配 105 份", html.decode())
        self.assertIn(reports[-1][0].encode(), html)
        self.assertNotIn(reports[0][0].encode(), html)
        html, _ = self.request(query + "&page=4", 200, auth=self.auth)
        self.assertIn(reports[0][0].encode(), html)
        self.assertEqual(self.inbox.db.execute("SELECT count(*), min(created) FROM reports").fetchone(), (105, now))
        key = str(uuid.uuid4())
        self.assertEqual(self.post_keyed(SAMPLE, key), self.post_keyed(SAMPLE, key))

    def test_feedback_description(self):
        details = "切换到备忘录后没有出字。\n<script>alert(1)</script> & “引号” \u2028 😀"
        data = {**MANUAL, "feedback": {**MANUAL["feedback"], "details": details}}
        path = self.submit(data)
        body, _ = self.request(path + ".json", 200, auth=self.auth)
        self.assertEqual(json.loads(body), data)
        page = self.request(path, 200, auth=self.auth)[0].decode()
        self.assertIn("用户的描述", page)
        self.assertIn("&lt;script&gt;alert(1)&lt;/script&gt; &amp;", page)
        self.assertNotIn("<script", page)
        self.assertIn("附说明", self.request("/", 200, auth=self.auth)[0].decode())
        self.submit({**data, "feedback": {**data["feedback"], "details": "😀" * report.DETAILS}})
        for bad in ("", "a" * (report.DETAILS + 1), "tab\there", "line\r\n", "nul\x00", "del\x7f",
                    "next\x85line", "rtl\u202eevil", "iso\u2066late", None, 1, [], {}):
            with self.subTest(details=bad):
                changed = {**data, "feedback": {**data["feedback"], "details": bad}}
                self.request("/v1/reports", 400, body=json.dumps(changed).encode())
        raw = json.dumps({**data, "feedback": {**data["feedback"], "details": "x"}})
        self.request("/v1/reports", 400, body=raw.replace('"details": "x"', '"details": "\\ud800"').encode())
        self.request("/v1/reports", 400, body=raw.replace('"details":', '"details": "y", "details":').encode())
        self.request("/v1/reports", 400, body=json.dumps({**MANUAL, "details": details}).encode())
        self.request("/v1/reports", 400, body=json.dumps({**SAMPLE, "feedback": data["feedback"]}).encode())
        self.assertEqual(self.inbox.db.execute("SELECT count(*) FROM reports").fetchone(), (2,))

    def test_rate_limits_per_client_and_inbox(self):
        rates = {"client": {"manual": 2, "automatic": 3}, "inbox": {"manual": 5, "automatic": 100}}
        clock = [1000.0]
        key = str(uuid.uuid4())
        with patch.dict(server.RATES, rates), patch.object(server.time, "monotonic", side_effect=lambda: clock[0]):
            first = self.post_from(MANUAL, "192.0.2.1", key=key)
            self.post_from(MANUAL, "192.0.2.1")
            self.post_from(MANUAL, "192.0.2.1", status=429)
            # A retry of a stored report is answered and not counted.
            self.assertEqual(self.post_from(MANUAL, "192.0.2.1", key=key), first)
            self.post_from(SAMPLE, "192.0.2.1")
            self.post_from(MANUAL, "::ffff:192.0.2.1", status=429)
            # One host usually holds a whole IPv6 /64.
            self.post_from(MANUAL, "2001:db8::1")
            self.post_from(MANUAL, "2001:db8::ffff")
            self.post_from(MANUAL, "2001:db8::2", status=429)
            self.post_from(MANUAL, "2001:db8:0:1::1")
            self.post_from(MANUAL, "198.51.100.7", status=429)
            self.post_from(MANUAL, status=429)
            for _ in range(3):
                self.post_from(SAMPLE, "198.51.100.7")
            self.post_from(SAMPLE, "198.51.100.7", status=429)
            for bad in (("not-an-ip",), ("192.0.2.1:443",), ("",), ("192.0.2.1", "192.0.2.1")):
                self.post_from(SAMPLE, *bad, status=400)
            clock[0] += server.Limits.WINDOW
            self.post_from(MANUAL, "198.51.100.7")
            self.post_from(MANUAL, "192.0.2.1")
            self.inbox.limits.sweep(clock[0])
            # The inbox-wide manual window and the two clients that just reported.
            self.assertEqual(len(self.inbox.limits.recent), 3)
            clock[0] += server.Limits.WINDOW
            self.inbox.next_cleanup = 0
            self.inbox.service_actions()
            self.assertEqual(self.inbox.limits.recent, {})
            # Past the table size, new clients only meet the inbox-wide limit.
            with patch.object(server, "TRACKED_CLIENTS", 1):
                self.post_from(MANUAL, "192.0.2.1")
                for _ in range(3):
                    self.post_from(MANUAL, "203.0.113.5")
        stored = (self.directory / "reports.sqlite3").read_bytes()
        for address in (b"192.0.2.1", b"2001:db8", b"198.51.100.7", b"203.0.113.5"):
            self.assertNotIn(address, stored)
            self.assertNotIn(address, repr(self.inbox.limits.recent).encode())

    def test_admin_can_delete_a_report(self):
        key = str(uuid.uuid4())
        with patch.dict(server.QUOTAS, manual=1):
            raw = self.post_keyed(MANUAL, key)
            path = "/reports/" + json.loads(raw)["id"]
            other = self.submit()
            self.post_keyed(MANUAL, str(uuid.uuid4()), status=429)
            page = self.request(path, 200, auth=self.auth)[0].decode()
            token = re.search(r'name="token" value="([0-9a-f]{64})"', page)[1]
            form = urlencode({"token": token, "confirm": "1"}).encode()

            def delete(target, status, body=form, auth=self.auth, extra=(), kind="application/x-www-form-urlencoded"):
                headers = [("Content-Type", kind), ("Content-Length", str(len(body))), *extra]
                return self.request(target + "/delete", status, body=body, auth=auth, headers=headers)[0]

            delete(path, 401, auth=None)
            delete(path, 401, auth="Basic wrong")
            for header in (("Host", "example.invalid"), ("X-Forwarded-For", "203.0.113.9"),
                           ("X-Real-IP", "203.0.113.9"), ("Forwarded", "for=203.0.113.9")):
                delete(path, 403, extra=[header])
            # Browsers attach cached credentials to cross-site form posts.
            delete(path, 403, extra=[("Origin", "https://attacker.example")])
            delete(path, 403, extra=[("Sec-Fetch-Site", "cross-site")])
            delete(other, 403)
            for body in (urlencode({"token": token}), urlencode({"token": token, "confirm": "0"}),
                         urlencode({"token": token, "confirm": "1", "extra": "1"}),
                         urlencode({"token": "é", "confirm": "1"}), "token=" + token + "&confirm=1&confirm=1"):
                delete(path, 400, body=body.encode())
            delete(path, 413, body=form + b"&" + b"a" * server.FORM_LIMIT)
            delete(path, 415, kind="multipart/form-data")
            self.request(path + ".json", 200, auth=self.auth)
            html = delete(path, 200, extra=[("Origin", "null"), ("Sec-Fetch-Site", "same-origin")]).decode()
            self.assertIn("报告已删除", html)
            for route in (path, path + ".json"):
                self.request(route, 404, auth=self.auth)
            delete(path, 404)
            self.request(other, 200, auth=self.auth)
            self.assertNotIn(path.split("/")[-1], self.request("/", 200, auth=self.auth)[0].decode())
            # The quota slot and the retry key are free again.
            self.assertNotEqual(self.post_keyed(MANUAL, key), raw)
        self.assertNotIn(raw, (self.directory / "reports.sqlite3").read_bytes())

    def test_no_insecure_defaults(self):
        for secret in (None, "", "password", " " * 64):
            with self.assertRaises(ValueError):
                server.Inbox(self.directory, secret, port=0)
        self.directory.chmod(0o755)
        with self.assertRaises(ValueError):
            server.Inbox(self.directory, self.secret, port=0)


if __name__ == "__main__":
    unittest.main()

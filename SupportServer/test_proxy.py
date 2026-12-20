"""Run the deployment template against an ephemeral loopback HTTPS listener."""
from contextlib import closing
from http.client import HTTPConnection, HTTPSConnection
import base64
import json
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import sys
import secrets
import tempfile
import time
import unittest
import uuid

import test_inbox

# Keep the tests independent from a running system nginx or any real certificate.
NGINX = os.environ.get("MOMONGA_TEST_NGINX") or shutil.which("nginx")


@unittest.skipUnless(NGINX and shutil.which("openssl"), "requires nginx and openssl")
class HTTPSProxyTests(unittest.TestCase):
    def test_public_submission_private_readback(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        path = Path(temp.name)
        token = secrets.token_urlsafe(32)
        receiver = subprocess.Popen(
            [sys.executable, "-B", str(Path(__file__).with_name("server.py")), "--port", "0", "--data-dir", str(path)],
            stdout=subprocess.PIPE, text=True, env={**os.environ, "MOMONGA_ADMIN_TOKEN": token})
        self.addCleanup(receiver.stdout.close)
        self.addCleanup(receiver.wait, timeout=5)
        self.addCleanup(receiver.terminate)
        upstream = int(receiver.stdout.readline().rstrip("/\n").rsplit(":", 1)[-1])
        (path / "cert.cnf").write_text(
            "[req]\ndistinguished_name=dn\nx509_extensions=server\nprompt=no\n[dn]\nCN=localhost\n"
            "[server]\nsubjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:TRUE\n")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-keyout", "key.pem", "-out", "cert.pem", "-config", "cert.cnf"],
                       cwd=path, check=True, stderr=subprocess.PIPE)
        cert = ssl.create_default_context(cafile=str(path / "cert.pem"))
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        conf = (Path(__file__).parent / "deploy/nginx.conf").read_text()
        conf = conf.replace("listen 443 ssl", f"listen 127.0.0.1:{port} ssl")
        conf = conf.replace("/etc/letsencrypt/live/reports.example.invalid/fullchain.pem", "cert.pem")
        conf = conf.replace("/etc/letsencrypt/live/reports.example.invalid/privkey.pem", "key.pem")
        conf = conf.replace("reports.example.invalid", "127.0.0.1").replace(":8765/", f":{upstream}/")
        (path / "nginx.conf").write_text(
            "daemon off; master_process off; pid nginx.pid; error_log stderr; events {}\n"
            "http { access_log off; client_body_temp_path body; proxy_temp_path proxy; "
            "fastcgi_temp_path fastcgi; uwsgi_temp_path uwsgi; scgi_temp_path scgi;\n" + conf + "\n}\n")
        proc = subprocess.Popen([NGINX, "-p", str(path), "-c", "nginx.conf", "-e", "stderr"], cwd=path)
        self.addCleanup(proc.wait, timeout=5)
        self.addCleanup(proc.terminate)
        for _ in range(100):
            self.assertIsNone(proc.poll(), "nginx rejected the deployment template")
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.25):
                    break
            except OSError:
                time.sleep(.025)
        key = str(uuid.uuid4())
        def request(route, body=None, *, headers=None):
            with closing(HTTPSConnection("127.0.0.1", port, context=cert, timeout=5)) as client:
                client.request("GET" if body is None else "POST", route, body,
                               {"Idempotency-Key": key, "Content-Type": "application/json", **(headers or {})})
                response = client.getresponse()
                return response.status, response.read()

        endpoint = "/v1/reports"
        raw = json.dumps(test_inbox.MANUAL).encode()
        status, first = request(endpoint, raw)
        self.assertEqual(status, 201)
        self.assertEqual(request(endpoint, raw), (201, first))
        self.assertEqual(request(endpoint, json.dumps({**test_inbox.MANUAL, "version": "1.4.1"}).encode())[0], 409)
        report = "/reports/" + str(uuid.UUID(json.loads(first)["id"]))
        for route in ("/", report, report + ".json"):
            self.assertEqual(request(route)[0], 404)
        self.assertEqual(request(endpoint)[0], 405)
        self.assertEqual(request(endpoint + "?test=1", raw)[0], 404)
        self.assertEqual(request(endpoint, raw, headers={"Content-Encoding": "gzip"})[0], 415)
        self.assertEqual(request(endpoint, raw + b" " * 16384)[0], 413)
        self.assertEqual(request(endpoint, json.dumps({**test_inbox.MANUAL, "text": "test"}).encode())[0], 400)
        self.assertTrue(any(request(endpoint, raw)[0] == 429 for _ in range(48)))
        self.assertFalse(any((path / "body").iterdir()))
        auth = "Basic " + base64.b64encode(("admin:" + token).encode()).decode()
        for headers, status in (({}, 401), ({"Authorization": auth}, 200)):
            with closing(HTTPConnection("127.0.0.1", upstream, timeout=5)) as private:
                private.request("GET", report + ".json", headers=headers)
                response = private.getresponse()
                self.assertEqual(response.status, status)
                if status == 200:
                    self.assertEqual(json.loads(response.read()), test_inbox.MANUAL)

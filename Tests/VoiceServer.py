"""Local ASR test peer. Only the client can initiate a session."""
import base64
import hashlib
import http.server
import json
from pathlib import Path
import struct
import sys
import threading
import time


class VoiceHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def frame(self):
        opcode, length = self.rfile.read(2)
        assert opcode & 0x80 and length & 0x80
        length &= 0x7F
        if length == 126:
            length = struct.unpack("!H", self.rfile.read(2))[0]
        assert length <= 6408
        mask = self.rfile.read(4)
        data = self.rfile.read(length)
        return opcode & 15, bytes(b ^ mask[i % 4] for i, b in enumerate(data))

    def send_json(self, data, doubao_type=None):
        payload = json.dumps(data, separators=(",", ":")).encode()
        if doubao_type is not None:
            payload = bytes((0x11, doubao_type, 0x10, 0)) + struct.pack("!I", len(payload)) + payload
        assert len(payload) < 126
        self.wfile.write(bytes((0x82 if doubao_type is not None else 0x81, len(payload))) + payload)

    def reply(self, status, data):
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        request = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path.endswith("/compatible-mode/v1/chat/completions"):
            # 百炼's qwen3-asr-flash: the recording in one chat request, with the realtime models' key.
            sent = json.loads(request)
            audio = sent["messages"][-1]["content"][0]["input_audio"]["data"]
            if self.headers["Authorization"] != "Bearer w19-key" or sent["model"] != "qwen3-asr-flash" \
                    or not audio.startswith("data:audio/wav;base64,"):
                self.reply(400, {"error": {"message": "wrong key, model or audio"}})
                return
            self.reply(200, {"choices": [{"finish_reason": "stop", "message": {"content": "2D"}}],
                             "usage": {"seconds": 1.2}})
            return
        # Batch uploads: /batch/<fixture>/audio/transcriptions. Attempts are counted in the gate folder.
        _, _, fixture, *_ = self.path.split("/")
        count = Path(sys.argv[1]) / f"{fixture}.count"
        attempt = int(count.read_text()) + 1 if count.exists() else 1
        count.write_text(str(attempt))
        if fixture == "drop-once" and attempt == 1:
            self.close_connection = True
            self.connection.shutdown(2)
            return
        status = 401 if fixture == "denied" else 503 if fixture == "busy-once" and attempt == 1 else 200
        self.reply(status, {"text": "2D"} if status == 200 else {"error": {"message": "fixture"}})

    def do_GET(self):
        self.connection.settimeout(4)
        self.close_connection = True
        _, kind, amount = self.path.split("/")
        if amount in ("-1", "-2"):
            # Hold the opening handshake until the client cancels.
            self.rfile.read(1)
            return
        waiting_for_consent = amount == "revoke"
        if waiting_for_consent:
            gate = Path(sys.argv[1])
            (gate / "opening").touch()
            deadline = time.monotonic() + 3
            while not (gate / "revoked").exists():
                assert time.monotonic() < deadline
                time.sleep(0.01)
            amount = "0"
        challenge = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        reply = base64.b64encode(hashlib.sha1(challenge.encode()).digest()).decode()
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", reply)
        self.end_headers()
        opcode, first = self.frame()
        received = 0
        if kind == "doubao":
            assert opcode == 2 and first[:2] == b"\x11\x10"
            assert json.loads(first[8:])["audio"]["rate"] == 16000
            if waiting_for_consent:
                assert "corpus" not in json.loads(first[8:])["request"], "Revoked words reached the server"
        else:
            assert opcode == 1 and json.loads(first)["header"]["action"] == "run-task"
            self.send_json({"header": {"event": "task-started"}})
        if amount == "live":
            for text in ("二", "二 D"):
                opcode, packet = self.frame()
                assert opcode == 2
                if kind == "doubao":
                    assert packet[1] == 0x20 and len(packet) == 6408
                    self.send_json({"result": {"text": text}}, doubao_type=0x90)
                else:
                    assert len(packet) == 6400
                    self.send_json({"header": {"event": "result-generated"},
                                    "payload": {"output": {"sentence": {"text": text}}}})
            amount = "0"  # No audio left for the final packet.
        if kind == "doubao":
            while True:
                opcode, packet = self.frame()
                assert opcode == 2 and packet[1] in (0x20, 0x22)
                size = struct.unpack("!I", packet[4:8])[0]
                assert size == len(packet) - 8 and size <= 6400
                received += size
                if packet[1] == 0x22:
                    break
            assert received == int(amount)
            self.send_json({"result": {"text": "2D"}, "audio_info": {"duration": 1200}}, doubao_type=0x92)
        else:
            while True:
                opcode, packet = self.frame()
                if opcode == 1:
                    assert json.loads(packet)["header"]["action"] == "finish-task"
                    break
                if opcode == 8:
                    return  # The client stopped (Esc), so there is nothing to finish.
                assert opcode == 2 and len(packet) <= 6400
                received += len(packet)
            assert received == int(amount)
            self.send_json({"header": {"event": "task-finished"},
                            "payload": {"output": {"sentence": {"text": "2D"}}, "usage": {"duration": 1.2}}})
        # Exercise receive-loop draining when the remote closes immediately after the last frame.
        self.wfile.write(b"\x88\x02\x03\xe8")


with http.server.ThreadingHTTPServer(("127.0.0.1", 0), VoiceHandler) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    print(server.server_port, flush=True)
    sys.stdin.read(1)
    server.shutdown()

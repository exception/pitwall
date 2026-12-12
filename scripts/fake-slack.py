#!/usr/bin/env python3
"""A fake Slack Web API + Socket Mode for tests: Pitwall's away relay talks to
it via PITWALL_SLACK_API (honoured only in PITWALL_HOME test instances).

  POST /api/<method>     auth.test, apps.connections.open, conversations.open,
                         chat.postMessage, chat.update
  GET  /ws               the Socket Mode websocket
  POST /_push            send an envelope to the connected socket
                         ({"type": "interactive", "payload": {...}}; envelope_id is filled in)
  GET  /_log             Web API calls so far; GET /_acks: envelope ids acknowledged

Usage: fake-slack.py PORT
"""
import base64, hashlib, json, socket, struct, sys, threading, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

PORT = int(sys.argv[1])
lock = threading.Lock()
log, acks, clients = [], [], []
counter = [0]


def frame(text):
    data = text.encode()
    head = bytes([0x81])
    n = len(data)
    if n < 126:
        head += bytes([n])
    elif n < 65536:
        head += bytes([126]) + struct.pack(">H", n)
    else:
        head += bytes([127]) + struct.pack(">Q", n)
    return head + data


def read_frames(conn):
    buf = b""
    while True:
        chunk = conn.recv(65536)
        if not chunk:
            return
        buf += chunk
        while len(buf) >= 2:
            op, ln = buf[0] & 0x0F, buf[1] & 0x7F
            masked = buf[1] & 0x80
            i = 2
            if ln == 126:
                if len(buf) < 4: break
                ln = struct.unpack(">H", buf[2:4])[0]; i = 4
            elif ln == 127:
                if len(buf) < 10: break
                ln = struct.unpack(">Q", buf[2:10])[0]; i = 10
            mask = b""
            if masked:
                mask = buf[i:i + 4]; i += 4
            if len(buf) < i + ln: break
            payload = bytearray(buf[i:i + ln])
            if masked:
                for k in range(ln): payload[k] ^= mask[k % 4]
            buf = buf[i + ln:]
            if op == 8:
                return
            if op == 1:
                yield payload.decode()


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/_log":
            with lock: return self.reply(log)
        if self.path == "/_acks":
            with lock: return self.reply(acks)
        if self.path.startswith("/ws"):
            key = self.headers.get("Sec-WebSocket-Key", "")
            accept = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
            self.send_response(101)
            self.send_header("Upgrade", "websocket")
            self.send_header("Connection", "Upgrade")
            self.send_header("Sec-WebSocket-Accept", accept)
            self.end_headers()
            conn = self.connection
            with lock: clients.append(conn)
            conn.sendall(frame(json.dumps({"type": "hello"})))
            try:
                for text in read_frames(conn):
                    try:
                        o = json.loads(text)
                        with lock: acks.append(o.get("envelope_id"))
                    except Exception:
                        pass
            finally:
                with lock:
                    if conn in clients: clients.remove(conn)
            self.close_connection = True
            return
        self.reply({"ok": False}, 404)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        try:
            p = json.loads(self.rfile.read(n) or b"{}")
        except Exception:
            p = {}
        if self.path == "/_push":
            with lock:
                counter[0] += 1
                p["envelope_id"] = "env-%d" % counter[0]
                for c in clients:
                    try: c.sendall(frame(json.dumps(p)))
                    except Exception: pass
                return self.reply({"ok": True, "envelope_id": p["envelope_id"], "clients": len(clients)})
        method = self.path.rsplit("/", 1)[-1]
        with lock:
            log.append({"method": method, "params": p, "auth": self.headers.get("Authorization", "")})
        if method == "auth.test":
            return self.reply({"ok": True, "team": "Test Team", "user_id": "UBOT"})
        if method == "apps.connections.open":
            return self.reply({"ok": True, "url": "ws://127.0.0.1:%d/ws" % PORT})
        if method == "conversations.open":
            return self.reply({"ok": True, "channel": {"id": "D123"}})
        if method == "chat.postMessage":
            with lock: counter[0] += 1
            return self.reply({"ok": True, "channel": p.get("channel"), "ts": "1700000000.%06d" % counter[0]})
        return self.reply({"ok": True})


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()

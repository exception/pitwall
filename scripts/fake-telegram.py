#!/usr/bin/env python3
"""A fake Telegram Bot API for tests: Pitwall's away relay talks to it via
PITWALL_TELEGRAM_API (honoured only in PITWALL_HOME test instances).

  POST /bot<token>/<method>   getMe, getUpdates (long poll), sendMessage,
                              editMessageText, answerCallbackQuery, and
                              sendPhoto/sendDocument as multipart uploads
                              (logged with the file's name and size)
  POST /_push                 queue an update (update_id is filled in)
  GET  /_log                  every Bot API call so far, as JSON

Usage: fake-telegram.py PORT
"""
import json, sys, threading, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

lock = threading.Condition()
updates, log = [], []
menus = {}
next_update, next_message = [1], [100]


def multipart(raw, boundary):
    """Fields as strings; a file part as {"file": name, "size": bytes}."""
    out = {}
    for part in raw.split(b"--" + boundary.encode()):
        if b"\r\n\r\n" not in part:
            continue
        head, _, data = part.partition(b"\r\n\r\n")
        data = data[:-2] if data.endswith(b"\r\n") else data
        h = head.decode(errors="replace")
        name = h.split('name="', 1)[1].split('"', 1)[0] if 'name="' in h else None
        if not name:
            continue
        if 'filename="' in h:
            out[name] = {"file": h.split('filename="', 1)[1].split('"', 1)[0], "size": len(data)}
        else:
            out[name] = data.decode(errors="replace")
    return out


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b"{}"
        ctype = self.headers.get("Content-Type") or ""
        if ctype.startswith("multipart/form-data"):
            return multipart(raw, ctype.split("boundary=", 1)[1])
        try:
            return json.loads(raw or b"{}")
        except Exception:
            return {}

    def do_GET(self):
        if self.path == "/_log":
            with lock:
                return self.reply(log)
        self.reply({"ok": False}, 404)

    def do_POST(self):
        p = self.body()
        if self.path == "/_push":
            with lock:
                p["update_id"] = next_update[0]
                next_update[0] += 1
                updates.append(p)
                lock.notify_all()
            return self.reply({"ok": True})
        parts = self.path.strip("/").split("/")
        if len(parts) != 2 or not parts[0].startswith("bot"):
            return self.reply({"ok": False}, 404)
        method = parts[1]
        if method == "getUpdates":
            offset = int(p.get("offset") or 0)
            deadline = time.time() + min(float(p.get("timeout") or 0), 2.0)
            with lock:
                while True:
                    ready = [u for u in updates if u["update_id"] >= offset]
                    if ready or time.time() >= deadline:
                        break
                    lock.wait(max(0.05, deadline - time.time()))
            return self.reply({"ok": True, "result": ready})
        with lock:
            log.append({"method": method, "params": p})
        if method == "setChatMenuButton":
            with lock:
                menus[str(p.get("chat_id"))] = p.get("menu_button")
            return self.reply({"ok": True, "result": True})
        if method == "getChatMenuButton":
            with lock:
                return self.reply({"ok": True, "result": menus.get(str(p.get("chat_id"))) or {"type": "default"}})
        if method == "getMe":
            return self.reply({"ok": True, "result": {"id": 42, "is_bot": True, "username": "pitwall_test_bot"}})
        if method in ("sendMessage", "sendPhoto", "sendDocument"):
            with lock:
                mid = next_message[0]
                next_message[0] += 1
            return self.reply({"ok": True, "result": {"message_id": mid, "chat": {"id": p.get("chat_id")}, "text": p.get("text")}})
        return self.reply({"ok": True, "result": True})


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()

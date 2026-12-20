"""A small Chrome DevTools Protocol client over a local websocket, standard library only. It talks to the bench Chrome on 127.0.0.1 only."""
import base64
import json
import os
import socket
import struct
import urllib.request


def encode_frame(payload, opcode=1, mask_key=None):
    """One masked client frame (clients must mask), for a text message by default."""
    data = payload.encode() if isinstance(payload, str) else payload
    head = bytes([0x80 | opcode])
    length = len(data)
    if length < 126:
        head += bytes([0x80 | length])
    elif length < 65536:
        head += bytes([0x80 | 126]) + struct.pack(">H", length)
    else:
        head += bytes([0x80 | 127]) + struct.pack(">Q", length)
    key = mask_key if mask_key is not None else os.urandom(4)
    return head + key + bytes(b ^ key[i % 4] for i, b in enumerate(data))


def read_frame(read):
    """Reads one server frame with `read(n)` and returns (opcode, payload). Server frames are not masked."""
    first, second = read(2)
    opcode = first & 0x0F
    length = second & 0x7F
    if length == 126:
        length = struct.unpack(">H", read(2))[0]
    elif length == 127:
        length = struct.unpack(">Q", read(8))[0]
    key = read(4) if second & 0x80 else None
    data = read(length)
    if key:
        data = bytes(b ^ key[i % 4] for i, b in enumerate(data))
    return opcode, data


class Page:
    def __init__(self, ws_url, timeout=10):
        host_port, _, path = ws_url[len("ws://"):].partition("/")
        host, _, port = host_port.partition(":")
        self.sock = socket.create_connection((host, int(port)), timeout=timeout)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((f"GET /{path} HTTP/1.1\r\nHost: {host_port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                           f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        reply = b""
        while b"\r\n\r\n" not in reply:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("the browser closed the DevTools connection")
            reply += chunk
        if b" 101 " not in reply.split(b"\r\n")[0] + b" ":
            raise ConnectionError("the browser refused the DevTools connection")
        self.next_id = 0

    def _read(self, count):
        out = b""
        while len(out) < count:
            chunk = self.sock.recv(count - len(out))
            if not chunk:
                raise ConnectionError("the browser closed the DevTools connection")
            out += chunk
        return out

    def call(self, method, params=None):
        self.next_id += 1
        self.sock.sendall(encode_frame(json.dumps({"id": self.next_id, "method": method, "params": params or {}})))
        while True:
            opcode, data = read_frame(self._read)
            if opcode == 8:
                raise ConnectionError("the browser closed the DevTools connection")
            if opcode != 1:
                continue
            message = json.loads(data)
            if message.get("id") == self.next_id:
                if "error" in message:
                    raise RuntimeError(message["error"].get("message", "DevTools error"))
                return message.get("result", {})

    def evaluate(self, expression):
        result = self.call("Runtime.evaluate", {"expression": expression, "returnByValue": True, "awaitPromise": True})
        return result.get("result", {}).get("value")

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def targets(port):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}/json", timeout=5) as reply:
        return json.loads(reply.read())


def pages(port):
    return [t for t in targets(port) if t.get("type") == "page"]


def open_url(port, url):
    request = urllib.request.Request(f"http://127.0.0.1:{port}/json/new?{url}", method="PUT")
    with urllib.request.urlopen(request, timeout=5) as reply:
        return json.loads(reply.read())

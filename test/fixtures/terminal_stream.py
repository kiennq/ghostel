"""Loopback-only WebSocket peer for the native terminal stream ERT test."""

import base64
import hashlib
import socket
import sys


MARKER = b"\x1b_rex1;test;"
CONTROL = b'{"type":"resize","cols":19,"rows":5}'
FIRST = b"\x1b]2;Before resize\x07before\r\n\x1b[6n"
LAST = b"after\r\n"


def send_frame(conn, payload, opcode=2, fin=True):
    assert len(payload) < 126
    conn.sendall(bytes((opcode | (128 if fin else 0), len(payload))) + payload)


def receive_client_frame(stream):
    opcode, size = stream.read(2)
    assert size & 128 and (size & 127) < 126
    mask = stream.read(4)
    return opcode, bytes(b ^ mask[i % 4] for i, b in enumerate(stream.read(size & 127)))


def main():
    reload_requested = "--reload" in sys.argv[1:]
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        listener.settimeout(15)
        print(listener.getsockname()[1], flush=True)
        peer, _ = listener.accept()
        with peer, peer.makefile("rb") as stream:
            peer.settimeout(15)
            request_line = stream.readline(4096)
            assert request_line == b"GET /api/data HTTP/1.1\r\n", request_line
            headers = {}
            for _ in range(32):
                line = stream.readline(8192).strip()
                if not line:
                    break
                k, v = line.split(b":", 1)
                headers[k.lower()] = v.strip()
            assert headers[b"sec-websocket-protocol"] == b"rex.data.terminal.v1"
            accept = base64.b64encode(
                hashlib.sha1(headers[b"sec-websocket-key"] + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest()
            )
            peer.sendall(
                b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                b"Connection: Upgrade\r\nSec-WebSocket-Protocol: rex.data.terminal.v1\r\n"
                b"Sec-WebSocket-Accept: " + accept + b"\r\n\r\n"
            )
            assert receive_client_frame(stream) == (0x82, b"\x01\xff\x00\x02")
            send_frame(peer, b"welcome")
            send_frame(peer, b"boot", fin=False)
            send_frame(peer, b"probe", opcode=9)
            send_frame(peer, b"strap" + FIRST + MARKER[:4], opcode=0)
            assert receive_client_frame(stream) == (0x8A, b"probe")
            if reload_requested:
                assert sys.stdin.readline().strip() == "go"
            send_frame(peer, MARKER[4:] + CONTROL + b"\x1b")
            send_frame(peer, b"\\" + LAST + MARKER[:5])


if __name__ == "__main__":
    main()

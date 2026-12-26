"""TCP WebSocket fixture for the generic Ghostel connection API."""

import base64
import hashlib
import socket
import sys


def receive_frame(stream):
    first = stream.read(2)
    if len(first) != 2:
        raise RuntimeError("short frame header")
    opcode = first[0] & 0x0F
    masked = first[1] & 0x80
    size = first[1] & 0x7F
    if size == 126:
        size = int.from_bytes(stream.read(2), "big")
    elif size == 127:
        size = int.from_bytes(stream.read(8), "big")
    mask = stream.read(4) if masked else b""
    payload = stream.read(size)
    if masked:
        payload = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
    return opcode, payload


def send_frame(peer, opcode, payload):
    peer.sendall(bytes((0x80 | opcode, len(payload))) + payload)


def main():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        listener.settimeout(15)
        print(listener.getsockname()[1], flush=True)
        peer, _ = listener.accept()
        with peer, peer.makefile("rb") as stream:
            peer.settimeout(15)
            request_line = stream.readline(4096)
            assert request_line == b"GET /api/control HTTP/1.1\r\n", request_line
            headers = {}
            for _ in range(32):
                line = stream.readline(8192)
                if line in (b"\r\n", b"\n", b""):
                    break
                key, value = line.split(b":", 1)
                headers[key.lower()] = value.strip()
            assert headers[b"host"] == b"127.0.0.1:" + str(listener.getsockname()[1]).encode()
            assert headers[b"sec-websocket-protocol"] == b"rex.control.v1"
            accept = base64.b64encode(
                hashlib.sha1(
                    headers[b"sec-websocket-key"]
                    + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
                ).digest()
            )
            peer.sendall(
                b"HTTP/1.1 101 Switching Protocols\r\n"
                b"Upgrade: websocket\r\n"
                b"Connection: Upgrade\r\n"
                b"Sec-WebSocket-Protocol: rex.control.v1\r\n"
                b"Sec-WebSocket-Accept: " + accept + b"\r\n\r\n"
            )

            peer.sendall(b"\x81\x05hello\x82\x06binary\x89\x04ping")
            replies = [receive_frame(stream), receive_frame(stream)]
            assert (10, b"ping") in replies
            assert (2, b"outbound") in replies
            send_frame(peer, 8, (1000).to_bytes(2, "big") + b"done")
            opcode, payload = receive_frame(stream)
            assert opcode == 8


if __name__ == "__main__":
    main()

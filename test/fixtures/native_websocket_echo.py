"""Loopback TCP and Windows named-pipe WebSocket echo fixture."""

import base64
import hashlib
import socket
import sys


TCP_PATH = "/api/echo-tcp"
TCP_PROTOCOL = "rex.echo.tcp.v1"
PIPE_PATH = "/api/echo-named"
PIPE_PROTOCOL = "rex.echo.named.v1"


def recv_exact(stream, count):
    data = stream.read(count)
    if len(data) != count:
        raise RuntimeError("short frame body")
    return data


def receive_frame(stream):
    header = recv_exact(stream, 2)
    opcode = header[0] & 0x0F
    masked = header[1] & 0x80
    size = header[1] & 0x7F
    if size == 126:
        size = int.from_bytes(recv_exact(stream, 2), "big")
    elif size == 127:
        size = int.from_bytes(recv_exact(stream, 8), "big")
    mask = recv_exact(stream, 4) if masked else b""
    payload = recv_exact(stream, size)
    if masked:
        payload = bytes(
            byte ^ mask[index % 4] for index, byte in enumerate(payload)
        )
    return opcode, payload


def send_frame(peer, opcode, payload):
    size = len(payload)
    if size < 126:
        header = bytes((0x80 | opcode, size))
    elif size < 65536:
        header = bytes((0x80 | opcode, 126)) + size.to_bytes(2, "big")
    else:
        header = bytes((0x80 | opcode, 127)) + size.to_bytes(8, "big")
    peer.sendall(header + payload)


def websocket_accept(headers):
    return base64.b64encode(
        hashlib.sha1(
            headers[b"sec-websocket-key"]
            + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        ).digest()
    )


def read_tcp_headers(stream):
    request_line = stream.readline(4096)
    headers = {}
    for _ in range(32):
        line = stream.readline(8192)
        if line in (b"\r\n", b"\n", b""):
            break
        key, value = line.split(b":", 1)
        headers[key.lower()] = value.strip()
    return request_line, headers


def main_tcp():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        listener.settimeout(15)
        print(listener.getsockname()[1], flush=True)
        peer, _ = listener.accept()
        with peer, peer.makefile("rb") as stream:
            peer.settimeout(15)
            request_line, headers = read_tcp_headers(stream)
            assert request_line == b"GET " + TCP_PATH.encode() + b" HTTP/1.1\r\n", request_line
            assert headers[b"sec-websocket-protocol"] == TCP_PROTOCOL.encode()
            accept = websocket_accept(headers)
            peer.sendall(
                b"HTTP/1.1 101 Switching Protocols\r\n"
                b"Upgrade: websocket\r\n"
                b"Connection: Upgrade\r\n"
                b"Sec-WebSocket-Protocol: rex.echo.tcp.v1\r\n"
                b"Sec-WebSocket-Accept: " + accept + b"\r\n\r\n"
            )

            send_frame(peer, 1, b"idle-ready")
            while True:
                opcode, payload = receive_frame(stream)
                if opcode == 8:
                    send_frame(peer, 8, payload)
                    return
                send_frame(peer, opcode, payload)


def pipe_read_chunk(handle, count):
    import ctypes

    buf = ctypes.create_string_buffer(count)
    read = ctypes.c_ulong()
    kernel32 = pipe_read_chunk.kernel32
    if not kernel32.ReadFile(handle, buf, count, ctypes.byref(read), None):
        raise RuntimeError("ReadFile failed: %d" % kernel32.GetLastError())
    return buf.raw[:read.value]


def pipe_read_exact(handle, count):
    data = b""
    while len(data) < count:
        chunk = pipe_read_chunk(handle, count - len(data))
        if not chunk:
            raise RuntimeError("short named-pipe read")
        data += chunk
    return data


def pipe_write_all(handle, data):
    import ctypes

    kernel32 = pipe_write_all.kernel32
    view = ctypes.c_char_p(data)
    written = ctypes.c_ulong()
    if not kernel32.WriteFile(
        handle, view, len(data), ctypes.byref(written), None
    ):
        raise RuntimeError("WriteFile failed: %d" % kernel32.GetLastError())
    if written.value != len(data):
        raise RuntimeError("short named-pipe write")


def pipe_receive_frame(handle):
    header = pipe_read_exact(handle, 2)
    opcode = header[0] & 0x0F
    size = header[1] & 0x7F
    if size == 126:
        size = int.from_bytes(pipe_read_exact(handle, 2), "big")
    elif size == 127:
        size = int.from_bytes(pipe_read_exact(handle, 8), "big")
    mask = pipe_read_exact(handle, 4)
    payload = pipe_read_exact(handle, size)
    payload = bytes(
        byte ^ mask[index % 4] for index, byte in enumerate(payload)
    )
    return opcode, payload


def pipe_send_frame(handle, opcode, payload):
    size = len(payload)
    if size < 126:
        header = bytes((0x80 | opcode, size))
    elif size < 65536:
        header = bytes((0x80 | opcode, 126)) + size.to_bytes(2, "big")
    else:
        header = bytes((0x80 | opcode, 127)) + size.to_bytes(8, "big")
    pipe_write_all(handle, header + payload)


def main_named_pipe():
    import ctypes
    import uuid

    kernel32 = ctypes.windll.kernel32
    pipe_read_chunk.kernel32 = kernel32
    pipe_write_all.kernel32 = kernel32

    invalid_handle_value = ctypes.c_void_p(-1).value
    pipe_access_duplex = 0x00000003
    pipe_type_byte = 0x00000000
    pipe_readmode_byte = 0x00000000
    pipe_wait = 0x00000000

    name = r"\\.\pipe\ghostel-echo-" + uuid.uuid4().hex
    create_named_pipe = kernel32.CreateNamedPipeW
    create_named_pipe.argtypes = [
        ctypes.c_wchar_p,
        ctypes.c_ulong,
        ctypes.c_ulong,
        ctypes.c_ulong,
        ctypes.c_ulong,
        ctypes.c_ulong,
        ctypes.c_ulong,
        ctypes.c_void_p,
    ]
    create_named_pipe.restype = ctypes.c_void_p
    handle = create_named_pipe(
        name,
        pipe_access_duplex,
        pipe_type_byte | pipe_readmode_byte | pipe_wait,
        1,
        65536,
        65536,
        0,
        None,
    )
    if handle in (None, invalid_handle_value):
        raise RuntimeError("CreateNamedPipeW failed")

    print(name, flush=True)
    connected = kernel32.ConnectNamedPipe(handle, None)
    if not connected:
        error = kernel32.GetLastError()
        if error != 535:
            raise RuntimeError("ConnectNamedPipe failed: %d" % error)

    request = b""
    while b"\r\n\r\n" not in request:
        chunk = pipe_read_chunk(handle, 4096)
        if not chunk:
            break
        request += chunk
    first_line = request.split(b"\r\n", 1)[0]
    assert first_line == b"GET " + PIPE_PATH.encode() + b" HTTP/1.1", first_line
    headers = {}
    for line in request.split(b"\r\n")[1:]:
        if not line:
            break
        key, value = line.split(b":", 1)
        headers[key.lower()] = value.strip()
    assert headers[b"sec-websocket-protocol"] == PIPE_PROTOCOL.encode()
    accept = websocket_accept(headers)
    pipe_write_all(
        handle,
        b"HTTP/1.1 101 Switching Protocols\r\n"
        b"Upgrade: websocket\r\n"
        b"Connection: Upgrade\r\n"
        b"Sec-WebSocket-Protocol: rex.echo.named.v1\r\n"
        b"Sec-WebSocket-Accept: " + accept + b"\r\n\r\n",
    )

    pipe_send_frame(handle, 1, b"idle-ready")
    while True:
        opcode, payload = pipe_receive_frame(handle)
        if opcode == 8:
            pipe_send_frame(handle, 8, payload)
            kernel32.FlushFileBuffers(handle)
            kernel32.CloseHandle(handle)
            return
        pipe_send_frame(handle, opcode, payload)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: native_websocket_echo.py --tcp|--named-pipe")
    if sys.argv[1] == "--tcp":
        main_tcp()
    elif sys.argv[1] == "--named-pipe":
        main_named_pipe()
    else:
        raise SystemExit("unknown mode")

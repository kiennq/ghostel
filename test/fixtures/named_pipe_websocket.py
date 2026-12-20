"""Windows named-pipe WebSocket fixture for Ghostel generic connections."""

import base64
import ctypes
import hashlib
import sys
import uuid


kernel32 = ctypes.windll.kernel32
INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value
GENERIC_READ = 0x80000000
GENERIC_WRITE = 0x40000000
OPEN_EXISTING = 3
PIPE_ACCESS_DUPLEX = 0x00000003
PIPE_TYPE_BYTE = 0x00000000
PIPE_READMODE_BYTE = 0x00000000
PIPE_WAIT = 0x00000000
FILE_FLAG_OVERLAPPED = 0x40000000
SECURITY_SQOS_PRESENT = 0x00100000
SECURITY_IDENTIFICATION = 0x00010000


def read_exact(handle, count):
    buf = ctypes.create_string_buffer(count)
    read = ctypes.c_ulong()
    if not kernel32.ReadFile(handle, buf, count, ctypes.byref(read), None):
        raise RuntimeError("ReadFile failed")
    return buf.raw[:read.value]


def write_all(handle, data):
    view = ctypes.c_char_p(data)
    written = ctypes.c_ulong()
    if not kernel32.WriteFile(handle, view, len(data), ctypes.byref(written), None):
        raise RuntimeError("WriteFile failed")
    if written.value != len(data):
        raise RuntimeError("short named-pipe write")


def receive_frame(handle):
    header = read_exact(handle, 2)
    size = header[1] & 0x7F
    if size == 126:
        size = int.from_bytes(read_exact(handle, 2), "big")
    elif size == 127:
        size = int.from_bytes(read_exact(handle, 8), "big")
    mask = read_exact(handle, 4)
    payload = read_exact(handle, size)
    payload = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
    return header[0] & 0x0F, payload


def send_frame(handle, opcode, payload):
    header = bytes((0x80 | opcode, len(payload)))
    write_all(handle, header + payload)


def main():
    name = r"\\.\pipe\ghostel-smoke-" + uuid.uuid4().hex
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
        PIPE_ACCESS_DUPLEX,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
        1,
        65536,
        65536,
        0,
        None,
    )
    if handle in (None, INVALID_HANDLE_VALUE):
        raise RuntimeError("CreateNamedPipeW failed")

    print(name, flush=True)
    connected = kernel32.ConnectNamedPipe(handle, None)
    if not connected:
        error = kernel32.GetLastError()
        if error != 535:
            raise RuntimeError("ConnectNamedPipe failed: %d" % error)

    request = b""
    while b"\r\n\r\n" not in request:
        chunk = read_exact(handle, 4096)
        if not chunk:
            break
        request += chunk
    first_line = request.split(b"\r\n", 1)[0]
    assert first_line == b"GET /api/named HTTP/1.1", first_line
    headers = {}
    for line in request.split(b"\r\n")[1:]:
        if not line:
            break
        key, value = line.split(b":", 1)
        headers[key.lower()] = value.strip()
    assert headers[b"sec-websocket-protocol"] == b"rex.named.v1"
    accept = base64.b64encode(
        hashlib.sha1(
            headers[b"sec-websocket-key"]
            + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        ).digest()
    )
    write_all(
        handle,
        b"HTTP/1.1 101 Switching Protocols\r\n"
        b"Upgrade: websocket\r\n"
        b"Connection: Upgrade\r\n"
        b"Sec-WebSocket-Protocol: rex.named.v1\r\n"
        b"Sec-WebSocket-Accept: " + accept + b"\r\n\r\n",
    )

    opcode, payload = receive_frame(handle)
    assert opcode == 1 and payload == b"pipe-hello", (opcode, payload)
    send_frame(handle, 2, b"pipe-ready")
    send_frame(handle, 2, b"pipe-echo")
    opcode, payload = receive_frame(handle)
    if opcode != 8:
        raise RuntimeError("expected Close frame")
    send_frame(handle, 8, payload)
    kernel32.FlushFileBuffers(handle)
    kernel32.CloseHandle(handle)


if __name__ == "__main__":
    main()

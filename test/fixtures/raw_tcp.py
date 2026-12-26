import socket
import sys
import time


mode = sys.argv[1] if len(sys.argv) > 1 else "echo"

server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", 0))
server.listen(1)
print(server.getsockname()[1], flush=True)

connection, _ = server.accept()
connection.settimeout(5)

if mode == "echo":
    connection.sendall(b"raw-ready")
    while True:
        try:
            data = connection.recv(4096)
        except socket.timeout:
            continue
        if not data:
            break
        connection.sendall(data)
elif mode == "lines":
    connection.sendall(b"first\r")
    time.sleep(0.05)
    connection.sendall(b"\nsecond\npartial")
elif mode == "custom-lines":
    connection.sendall(b"alpha||")
    time.sleep(0.05)
    connection.sendall(b"beta||partial")

connection.close()
server.close()

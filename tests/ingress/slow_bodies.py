import select
import socket
import sys
import time

DEADLINE = 3
ROUNDS = 5
API_LIMIT = 16 * 1024


def request(address, host, method, path, body=None):
    lines = [f"{method} {path} HTTP/1.1", f"Host: {host}", "Connection: close"]
    if body is not None:
        lines += ["Content-Type: application/json", f"Content-Length: {len(body)}"]
    data = "\r\n".join(lines).encode() + b"\r\n\r\n" + (body or b"")
    deadline = time.monotonic() + DEADLINE
    reply = b""
    with socket.create_connection(address, timeout=DEADLINE) as sock:
        sock.sendall(data)
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError
            sock.settimeout(left)
            try:
                chunk = sock.recv(65536)
            except ConnectionResetError:
                break
            if not chunk:
                break
            reply += chunk
    head, _, payload = reply.partition(b"\r\n\r\n")
    return int(head.split()[1]) if head else 0, payload


def hold(address, host, count):
    head = f"POST /tasks HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n"
    socks = []
    for _ in range(count):
        sock = socket.create_connection(address, timeout=DEADLINE)
        sock.sendall(head.encode() + b"{")
        socks.append(sock)
    return socks


def main():
    ip, port, host, count = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
    address = (ip, port)

    status, payload = request(address, host, "POST", "/tasks", b" " * (API_LIMIT + 1))
    if status != 413 or not payload.startswith(b'{"error"'):
        sys.exit(f"corpo de {API_LIMIT + 1} bytes: esperava o 413 em JSON da API, veio {status} {payload[:80]!r}")
    print(f"corpo de {API_LIMIT + 1} bytes: 413 da API, {payload.decode().strip()}")

    status, _ = request(address, host, "GET", "/tasks")
    if status != 200:
        sys.exit(f"/tasks respondeu {status} antes de abrir as conexões")

    held = hold(address, host, count)
    time.sleep(1)
    print(f"{count} conexões com o corpo pela metade")
    for _ in range(ROUNDS):
        started = time.monotonic()
        try:
            status, _ = request(address, host, "GET", "/tasks")
        except TimeoutError:
            sys.exit(f"/tasks não respondeu em {DEADLINE} s com {count} corpos incompletos abertos")
        print(f"/tasks: {status} em {time.monotonic() - started:.2f} s")
        if status != 200:
            sys.exit(f"/tasks respondeu {status} com {count} corpos incompletos abertos")
        time.sleep(1)

    ended = select.select(held, [], [], 0)[0]
    if ended:
        sys.exit(f"{len(ended)} das {count} conexões terminaram antes do fim, então o teste não prova nada")
    print(f"as {count} conexões continuavam abertas no fim")


main()

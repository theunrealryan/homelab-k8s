import resource
import selectors
import signal
import socket
import sys
import time

BATCH = 200
BATCH_TIMEOUT = 15


def raise_nofile(needed):
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    if hard != resource.RLIM_INFINITY and hard < needed:
        sys.exit(f"hard limit de arquivos abertos ({hard}) menor que {needed}")
    if soft != resource.RLIM_INFINITY and soft < needed:
        resource.setrlimit(resource.RLIMIT_NOFILE, (needed, hard))


def open_batch(sel, address, size):
    socks = []
    for _ in range(size):
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.setblocking(False)
        sock.connect_ex(address)
        sel.register(sock, selectors.EVENT_WRITE)
        socks.append(sock)
    opened = failed = 0
    pending = size
    deadline = time.monotonic() + BATCH_TIMEOUT
    while pending and time.monotonic() < deadline:
        for key, _ in sel.select(1):
            sock = key.fileobj
            sel.unregister(sock)
            pending -= 1
            if sock.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) == 0:
                opened += 1
            else:
                failed += 1
    for key in list(sel.get_map().values()):
        sel.unregister(key.fileobj)
    return socks, opened, failed, pending


def main():
    host, port, count = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    raise_nofile(count + 64)
    sel = selectors.DefaultSelector()
    held = []
    opened = failed = unfinished = 0
    remaining = count
    while remaining > 0:
        size = min(BATCH, remaining)
        socks, o, f, u = open_batch(sel, (host, port), size)
        held.extend(socks)
        opened += o
        failed += f
        unfinished += u
        remaining -= size
    print(f"opened={opened} failed={failed} unfinished={unfinished}", flush=True)
    signal.pause()


main()

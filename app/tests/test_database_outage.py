import os
import socket
import struct
import threading
import time

import psycopg
import pytest

from tasks_api import create_app
from tasks_api.migrate import migrate
from tasks_api.store import PostgresStore

OUTAGE_SECONDS = 8
PROBE_PERIOD = 1


class TcpProxy:
    def __init__(self, upstream):
        self.upstream = upstream
        self.port = 0
        self.listener = None
        self.sockets = []
        self.lock = threading.Lock()

    def open(self):
        listener = socket.socket()
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", self.port))
        listener.listen()
        self.port = listener.getsockname()[1]
        self.listener = listener
        threading.Thread(target=self.accept, args=(listener,), daemon=True).start()

    def accept(self, listener):
        while True:
            try:
                client, _ = listener.accept()
            except OSError:
                return
            try:
                upstream = socket.create_connection(self.upstream)
            except OSError:
                client.close()
                continue
            with self.lock:
                if listener.fileno() == -1:
                    client.close()
                    upstream.close()
                    return
                self.sockets += [client, upstream]
            threading.Thread(target=self.pump, args=(client, upstream), daemon=True).start()
            threading.Thread(target=self.pump, args=(upstream, client), daemon=True).start()

    @staticmethod
    def pump(source, target):
        try:
            while data := source.recv(65536):
                target.sendall(data)
        except OSError:
            pass
        finally:
            for sock in (source, target):
                try:
                    sock.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

    def close(self):
        try:
            self.listener.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.listener.close()
        with self.lock:
            sockets, self.sockets = self.sockets, []
        for sock in sockets:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            sock.close()


@pytest.fixture
def proxy(empty_db):
    migrate(empty_db)
    tcp = TcpProxy((os.environ["PGHOST"], int(os.environ.get("PGPORT", "5432"))))
    tcp.open()
    yield tcp
    tcp.close()


@pytest.fixture
def store(proxy):
    pg = PostgresStore(f"host=127.0.0.1 port={proxy.port}")
    yield pg
    pg.pool.close(timeout=0)


def test_api_answers_503_in_about_the_pool_timeout_when_the_database_is_down(proxy, store):
    client = create_app(store).test_client()
    assert client.get("/tasks").status_code == 200

    proxy.close()
    started = time.monotonic()
    response = client.get("/tasks")
    waited = time.monotonic() - started

    assert response.status_code == 503
    assert waited < 2, f"GET /tasks took {waited:.2f} s to answer 503 with the database down"


def test_pool_serves_again_soon_after_the_database_returns(proxy, store):
    client = create_app(store).test_client()
    assert client.get("/tasks").status_code == 200
    assert store.check() is True

    proxy.close()
    outage_start = time.monotonic()
    assert client.get("/tasks").status_code == 503
    while time.monotonic() - outage_start < OUTAGE_SECONDS:
        with pytest.raises(psycopg.OperationalError):
            store.check()
        time.sleep(PROBE_PERIOD)

    proxy.open()
    reopened = time.monotonic()
    recovered = None
    while time.monotonic() - reopened < 15:
        try:
            if store.check():
                recovered = time.monotonic() - reopened
                break
        except psycopg.OperationalError:
            time.sleep(PROBE_PERIOD / 2)

    assert recovered is not None, "check() did not return True within 15 s of the database coming back"
    assert recovered < 3, f"check() took {recovered:.2f} s to return True after the database came back"
    assert client.get("/tasks").status_code == 200


def test_connect_timeout_in_the_connection_kwargs_beats_the_pgconnect_timeout_variable(monkeypatch):
    monkeypatch.setenv("PGCONNECT_TIMEOUT", "30")
    silent = socket.socket()
    silent.bind(("127.0.0.1", 0))
    silent.listen()
    store = PostgresStore(f"host=127.0.0.1 port={silent.getsockname()[1]} user=x dbname=x")
    try:
        started = time.monotonic()
        with pytest.raises(psycopg.OperationalError):
            psycopg.connect(store.pool.conninfo, **store.pool.kwargs)
        elapsed = time.monotonic() - started
        assert 1.5 < elapsed < 4, f"connect gave up after {elapsed:.2f} s with PGCONNECT_TIMEOUT=30"
    finally:
        silent.close()
        store.pool.close()

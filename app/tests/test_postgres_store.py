import logging
import os
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import psycopg
import pytest

from tasks_api import create_app, migrate as migrate_module
from tasks_api.migrate import LOCK_ID, available, latest_version, migrate

ALL_MIGRATIONS = [name for _, name, _ in available()]

LEGACY_DDL = """
CREATE TABLE tasks (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    title TEXT NOT NULL,
    done BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
)
"""


def applied_versions(conninfo):
    with psycopg.connect(conninfo) as conn:
        return [row[0] for row in conn.execute("SELECT version FROM schema_migrations ORDER BY version")]


def test_crud_against_postgres(pg_store):
    client = create_app(pg_store).test_client()
    assert client.get("/ready").status_code == 200
    created = client.post("/tasks", json={"title": "persistir"}).get_json()
    assert created == {"id": 1, "title": "persistir", "done": False}
    assert client.put("/tasks/1", json={"done": True}).get_json()["done"] is True
    assert client.get("/tasks").get_json() == [{"id": 1, "title": "persistir", "done": True}]
    client.post("/tasks", json={"title": "segunda"})
    page = client.get("/tasks?limit=1")
    assert [t["id"] for t in page.get_json()] == [1]
    assert page.headers["Link"] == '</tasks?limit=1&after=1>; rel="next"'
    assert [t["id"] for t in client.get("/tasks?limit=1&after=1").get_json()] == [2]
    assert client.delete("/tasks/1").status_code == 200
    assert client.put("/tasks/1", json={"done": False}).status_code == 404


def test_updated_task_keeps_its_place_in_the_list(pg_store):
    client = create_app(pg_store).test_client()
    for title in ("c", "b", "a"):
        client.post("/tasks", json={"title": title})
    client.put("/tasks/1", json={"done": True})
    assert [t["id"] for t in client.get("/tasks").get_json()] == [1, 2, 3]


def test_first_request_after_every_pooled_connection_dies_is_served(pg_store):
    size = pg_store.pool.max_size
    barrier = threading.Barrier(size, timeout=10)

    def hold(_):
        with pg_store.pool.connection(timeout=10) as conn:
            barrier.wait()
            return conn.info.backend_pid

    with ThreadPoolExecutor(size) as threads:
        pids = list(threads.map(hold, range(size)))
    with psycopg.connect(autocommit=True) as conn:
        conn.execute("SELECT pg_terminate_backend(pid, 5000) FROM unnest(%s::int[]) AS pid", (pids,))
    assert create_app(pg_store).test_client().get("/tasks").status_code == 200


def test_pool_connections_cancel_slow_queries_and_probe_idle_sockets(pg_store):
    with pg_store.pool.connection() as conn:
        assert conn.execute("SHOW statement_timeout").fetchone()["statement_timeout"] == "5s"
        params = conn.info.get_parameters()
        assert [params.get(k) for k in ("keepalives_idle", "keepalives_interval", "keepalives_count")] == ["30", "5", "3"]
        assert [params.get(k) for k in ("connect_timeout", "tcp_user_timeout")] == ["2", "5000"]
    assert (pg_store.pool.timeout, pg_store.pool.reconnect_timeout) == (1, 1)


def test_title_with_nul_is_rejected_before_reaching_postgres(pg_store):
    client = create_app(pg_store).test_client()
    response = client.post("/tasks", json={"title": "a\u0000b"})
    assert response.status_code == 400
    assert client.get("/tasks").get_json() == []


def test_title_with_lone_surrogate_is_rejected_before_reaching_postgres(pg_store):
    client = create_app(pg_store).test_client()
    response = client.post("/tasks", json={"title": "a\ud800b"})
    assert response.status_code == 400
    assert client.get("/tasks").get_json() == []


def test_migrate_is_idempotent(empty_db):
    assert migrate(empty_db) == ALL_MIGRATIONS
    assert migrate(empty_db) == []
    assert applied_versions(empty_db) == [version for version, _, _ in available()]


def test_migrate_adopts_legacy_table(empty_db):
    with psycopg.connect(empty_db) as conn:
        conn.execute(LEGACY_DDL)
        conn.execute("INSERT INTO tasks (title) VALUES ('antes das migrations')")
    assert migrate(empty_db) == ALL_MIGRATIONS
    with psycopg.connect(empty_db) as conn:
        titles = [row[0] for row in conn.execute("SELECT title FROM tasks")]
    assert titles == ["antes das migrations"]
    assert applied_versions(empty_db) == [version for version, _, _ in available()]


def test_migrate_waits_for_the_advisory_lock(empty_db):
    with psycopg.connect(empty_db, autocommit=True) as holder:
        holder.execute("SELECT pg_advisory_lock(%s)", (LOCK_ID,))
        with ThreadPoolExecutor(max_workers=1) as pool:
            pending = pool.submit(migrate, empty_db)
            with pytest.raises(TimeoutError):
                pending.result(timeout=1)
            holder.execute("SELECT pg_advisory_unlock(%s)", (LOCK_ID,))
            assert pending.result(timeout=5) == ALL_MIGRATIONS
    assert migrate(empty_db) == []


def test_migrate_gives_up_when_the_lock_is_held(empty_db, monkeypatch):
    monkeypatch.setattr(migrate_module, "LOCK_TIMEOUT", "500ms")
    with psycopg.connect(empty_db, autocommit=True) as holder:
        holder.execute("SELECT pg_advisory_lock(%s)", (LOCK_ID,))
        with pytest.raises(psycopg.errors.LockNotAvailable):
            migrate(empty_db)
    with psycopg.connect(empty_db) as conn:
        assert conn.execute("SELECT to_regclass('schema_migrations') IS NULL").fetchone()[0]


def test_migration_waiting_for_a_table_lock_does_not_fail_reads(pg_store, empty_db, tmp_path):
    (tmp_path / "0003_note.sql").write_text("ALTER TABLE tasks ADD COLUMN note TEXT;", encoding="utf-8")
    app = create_app(pg_store)
    with (
        psycopg.connect(empty_db) as reader,
        psycopg.connect(empty_db, autocommit=True) as observer,
        ThreadPoolExecutor(max_workers=5) as pool,
    ):
        reader.execute("SELECT id FROM tasks")
        pending = pool.submit(migrate, empty_db, tmp_path)
        deadline = time.monotonic() + 5
        while not observer.execute(
            "SELECT 1 FROM pg_locks WHERE relation = 'tasks'::regclass AND NOT granted"
        ).fetchone():
            assert time.monotonic() < deadline
            time.sleep(0.05)
        reads = [pool.submit(app.test_client().get, "/tasks") for _ in range(4)]
        assert [read.result().status_code for read in reads] == [200] * 4
        with pytest.raises(psycopg.errors.LockNotAvailable):
            pending.result()
    assert migrate(empty_db, tmp_path) == ["0003_note.sql"]


def test_migrate_retries_while_postgres_refuses_connections(empty_db, monkeypatch, caplog):
    real_connect = psycopg.connect
    refused = f"host=127.0.0.1 port={free_port()}"
    calls = []

    def connect_refused_twice(conninfo, **kwargs):
        calls.append(conninfo)
        return real_connect(refused if len(calls) <= 2 else conninfo, **kwargs)

    monkeypatch.setattr(psycopg, "connect", connect_refused_twice)
    monkeypatch.setattr(migrate_module, "CONNECT_DELAY", 0)
    with caplog.at_level(logging.WARNING, logger=migrate_module.__name__):
        assert migrate(empty_db) == ALL_MIGRATIONS
    assert len(calls) == 3
    warnings = [record.getMessage() for record in caplog.records if record.name == migrate_module.__name__]
    assert len(warnings) == 2
    assert all("refused" in warning for warning in warnings)


def test_migrate_gives_up_when_postgres_keeps_refusing(monkeypatch, caplog):
    monkeypatch.setattr(migrate_module, "CONNECT_ATTEMPTS", 3)
    monkeypatch.setattr(migrate_module, "CONNECT_DELAY", 0)
    with (
        caplog.at_level(logging.WARNING, logger=migrate_module.__name__),
        pytest.raises(psycopg.OperationalError, match="refused"),
    ):
        migrate(f"host=127.0.0.1 port={free_port()}")
    assert sum(record.name == migrate_module.__name__ for record in caplog.records) == 2


def test_ready_follows_schema_version(empty_db):
    from tasks_api.store import PostgresStore

    store = PostgresStore(empty_db)
    client = create_app(store).test_client()
    try:
        assert client.get("/ready").status_code == 503
        migrate(empty_db)
        assert client.get("/ready").status_code == 200
        store.expected_version = latest_version() + 1
        assert client.get("/ready").status_code == 503
    finally:
        store.close()


def test_available_sorts_by_version(tmp_path):
    (tmp_path / "10_tenth.sql").write_text("SELECT 10;", encoding="utf-8")
    (tmp_path / "0009_ninth.sql").write_text("SELECT 9;", encoding="utf-8")
    (tmp_path / "notes.txt").write_text("ignorado", encoding="utf-8")
    assert [name for _, name, _ in available(tmp_path)] == ["0009_ninth.sql", "10_tenth.sql"]
    assert latest_version(tmp_path) == 10


def test_available_rejects_duplicate_versions(tmp_path):
    (tmp_path / "0001_a.sql").write_text("SELECT 1;", encoding="utf-8")
    (tmp_path / "1_b.sql").write_text("SELECT 1;", encoding="utf-8")
    with pytest.raises(ValueError, match="share version 1"):
        available(tmp_path)


def test_available_rejects_files_without_version(tmp_path):
    (tmp_path / "create_tasks.sql").write_text("SELECT 1;", encoding="utf-8")
    with pytest.raises(ValueError, match="numeric version"):
        available(tmp_path)


def test_migration_with_several_statements(empty_db, tmp_path):
    (tmp_path / "0001_two.sql").write_text(
        "CREATE TABLE tasks (id INT); INSERT INTO tasks VALUES (1), (2);", encoding="utf-8"
    )
    assert migrate(empty_db, tmp_path) == ["0001_two.sql"]
    with psycopg.connect(empty_db) as conn:
        assert conn.execute("SELECT count(*) FROM tasks").fetchone()[0] == 2


def test_migration_failure_rolls_back(empty_db, tmp_path):
    (tmp_path / "0001_ok.sql").write_text("CREATE TABLE tasks (id INT);", encoding="utf-8")
    (tmp_path / "0002_broken.sql").write_text("SELECT * FROM missing_table;", encoding="utf-8")
    with pytest.raises(psycopg.errors.UndefinedTable):
        migrate(empty_db, tmp_path)
    with psycopg.connect(empty_db) as conn:
        exists = conn.execute("SELECT to_regclass('tasks') IS NOT NULL").fetchone()[0]
    assert exists is False


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


@pytest.mark.skipif(os.name != "posix", reason="gunicorn only runs on POSIX")
def test_gunicorn_worker_exits_without_waiting_for_pool_threads(empty_db, tmp_path):
    port = free_port()
    log = tmp_path / "gunicorn.log"
    with log.open("w") as stderr:
        server = subprocess.Popen(
            [
                sys.executable, "-m", "gunicorn", "--bind", f"127.0.0.1:{port}",
                "--workers", "1", "--threads", "4", "--no-control-socket", "wsgi:app",
            ],
            cwd=Path(__file__).resolve().parents[1],
            env={**os.environ, "METRICS_PORT": "0"},
            stderr=stderr,
            start_new_session=True,
        )
        try:
            deadline = time.monotonic() + 30
            while True:
                if server.poll() is not None:
                    pytest.fail(f"gunicorn exited during startup:\n{log.read_text()}")
                try:
                    with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=1):
                        break
                except OSError:
                    if time.monotonic() > deadline:
                        pytest.fail(f"gunicorn did not answer /health in 30 s:\n{log.read_text()}")
                    time.sleep(0.2)
            started = time.monotonic()
            server.send_signal(signal.SIGTERM)
            server.wait(timeout=60)
            elapsed = time.monotonic() - started
        finally:
            if server.poll() is None:
                os.killpg(server.pid, signal.SIGKILL)
                server.wait()
    output = log.read_text()
    assert server.returncode == 0, output
    assert elapsed < 12, output
    assert "couldn't stop thread" not in output

import shutil
import threading
import time
from concurrent.futures import ThreadPoolExecutor

import psycopg
import pytest

from tasks_api import create_app
from tasks_api.errors import PreconditionFailed
from tasks_api.migrate import MIGRATIONS_DIR, migrate

PREVIOUS_RELEASE_SQL = {
    "check": "SELECT max(version) AS version FROM schema_migrations",
    "list": "SELECT id, title, done FROM tasks WHERE id > %s ORDER BY id LIMIT %s",
    "create": "INSERT INTO tasks (title) VALUES (%s) RETURNING id, title, done",
    "update": (
        "UPDATE tasks SET title = COALESCE(%s, title), done = COALESCE(%s, done) "
        "WHERE id = %s RETURNING id, title, done"
    ),
    "delete": "DELETE FROM tasks WHERE id = %s RETURNING id",
}
PREVIOUS_RELEASE_EXPECTED_VERSION = 1


def lock_waiters(conninfo):
    with psycopg.connect(conninfo, autocommit=True) as conn:
        return conn.execute(
            "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"
        ).fetchone()[0]


def wait_for_lock_waiter(conninfo):
    deadline = time.monotonic() + 5
    while lock_waiters(conninfo) < 1:
        assert time.monotonic() < deadline, "no statement waited for the row lock"
        time.sleep(0.02)


def table_file(conn):
    return conn.execute("SELECT relfilenode FROM pg_class WHERE oid = 'tasks'::regclass").fetchone()[0]


def test_upgrade_from_0001_keeps_rows_without_rewriting_the_table(empty_db, tmp_path):
    shutil.copy(MIGRATIONS_DIR / "0001_create_tasks.sql", tmp_path)
    assert migrate(empty_db, tmp_path) == ["0001_create_tasks.sql"]
    with psycopg.connect(empty_db) as conn:
        conn.execute("INSERT INTO tasks (title, done) VALUES ('antes', true), ('da', false), ('migration', false)")
        before = table_file(conn)
    assert migrate(empty_db) == ["0002_add_task_version.sql"]
    with psycopg.connect(empty_db) as conn:
        rows = conn.execute("SELECT id, title, done, version FROM tasks ORDER BY id").fetchall()
        assert table_file(conn) == before
    assert rows == [(1, "antes", True, 1), (2, "da", False, 1), (3, "migration", False, 1)]


def test_previous_release_sql_runs_against_the_new_schema(pg_store):
    sql = PREVIOUS_RELEASE_SQL
    with psycopg.connect(pg_store.pool.conninfo, autocommit=True) as conn:
        assert conn.execute(sql["check"]).fetchone()[0] >= PREVIOUS_RELEASE_EXPECTED_VERSION
        created = conn.execute(sql["create"], ("do código antigo",)).fetchone()
        assert created == (1, "do código antigo", False)
        assert conn.execute(sql["list"], (0, 10)).fetchall() == [created]
        assert conn.execute(sql["update"], ("editada", True, 1)).fetchone() == (1, "editada", True)
        assert conn.execute(sql["delete"], (1,)).fetchone() == (1,)


def test_previous_release_ready_check_accepts_a_schema_ahead_of_it(pg_store):
    pg_store.expected_version = PREVIOUS_RELEASE_EXPECTED_VERSION
    assert create_app(pg_store).test_client().get("/ready").status_code == 200


def test_previous_release_write_does_not_bump_the_version(pg_store):
    task = pg_store.create("a")
    with psycopg.connect(pg_store.pool.conninfo, autocommit=True) as conn:
        conn.execute(PREVIOUS_RELEASE_SQL["update"], ("b", None, task["id"]))
    assert pg_store.get(task["id"])["version"] == 1


def test_rows_created_by_the_previous_release_start_at_version_1(pg_store):
    with psycopg.connect(pg_store.pool.conninfo, autocommit=True) as conn:
        conn.execute(PREVIOUS_RELEASE_SQL["create"], ("x",))
    assert pg_store.get(1)["version"] == 1


def test_etag_flow_over_http_against_postgres(pg_store):
    client = create_app(pg_store).test_client()
    client.post("/tasks", json={"title": "a"})
    etag = client.get("/tasks/1").headers["ETag"]
    assert etag == '"1"'
    assert client.get("/tasks/1", headers={"If-None-Match": etag}).status_code == 304
    first = client.put("/tasks/1", json={"title": "b"}, headers={"If-Match": etag})
    second = client.put("/tasks/1", json={"title": "c"}, headers={"If-Match": etag})
    assert (first.status_code, second.status_code) == (200, 412)
    assert first.headers["ETag"] == '"2"'
    assert client.get("/tasks/1", headers={"If-None-Match": etag}).status_code == 200
    assert client.get("/tasks/1").get_json() == {"id": 1, "title": "b", "done": False}
    assert client.delete("/tasks/1", headers={"If-Match": etag}).status_code == 412
    assert client.delete("/tasks/1", headers={"If-Match": first.headers["ETag"]}).status_code == 200
    assert client.put("/tasks/1", json={"done": True}, headers={"If-Match": "*"}).status_code == 404
    assert client.delete("/tasks/1", headers={"If-Match": etag}).status_code == 404


def test_update_waiting_on_a_row_lock_rechecks_the_version_after_the_winner_commits(pg_store):
    pg_store.create("a")
    winner = psycopg.connect(pg_store.pool.conninfo)
    try:
        winner.execute("UPDATE tasks SET title = 'vencedor', version = version + 1 WHERE id = 1 AND version = 1")
        with ThreadPoolExecutor(max_workers=1) as pool:
            loser = pool.submit(pg_store.update, 1, title="perdedor", versions=[1])
            wait_for_lock_waiter(pg_store.pool.conninfo)
            assert not loser.done()
            winner.commit()
            with pytest.raises(PreconditionFailed):
                loser.result(timeout=5)
    finally:
        winner.close()
    assert pg_store.get(1)["title"] == "vencedor"
    assert pg_store.get(1)["version"] == 2


def test_delete_waiting_on_a_row_lock_rechecks_the_version(pg_store):
    pg_store.create("a")
    winner = psycopg.connect(pg_store.pool.conninfo)
    try:
        winner.execute("UPDATE tasks SET version = version + 1 WHERE id = 1")
        with ThreadPoolExecutor(max_workers=1) as pool:
            loser = pool.submit(pg_store.delete, 1, versions=[1])
            wait_for_lock_waiter(pg_store.pool.conninfo)
            winner.commit()
            with pytest.raises(PreconditionFailed):
                loser.result(timeout=5)
    finally:
        winner.close()
    assert pg_store.get(1) is not None


def test_update_waiting_on_a_row_lock_is_404_when_the_winner_deletes(pg_store):
    pg_store.create("a")
    winner = psycopg.connect(pg_store.pool.conninfo)
    try:
        winner.execute("DELETE FROM tasks WHERE id = 1")
        with ThreadPoolExecutor(max_workers=1) as pool:
            loser = pool.submit(pg_store.update, 1, title="b", versions=[1])
            wait_for_lock_waiter(pg_store.pool.conninfo)
            winner.commit()
            assert loser.result(timeout=5) is None
    finally:
        winner.close()


@pytest.mark.parametrize("round_number", range(10))
def test_concurrent_puts_with_the_same_etag_let_exactly_one_win(pg_store, round_number):
    pg_store.create("a")
    barrier = threading.Barrier(2)

    def put(title):
        barrier.wait()
        try:
            return pg_store.update(1, title=title, versions=[1])["version"]
        except PreconditionFailed:
            return "412"

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = sorted(pool.map(put, ["um", "dois"]), key=str)
    assert results == [2, "412"]
    assert pg_store.get(1)["version"] == 2


def test_concurrent_unconditional_puts_both_apply_and_count_both(pg_store):
    pg_store.create("a")
    barrier = threading.Barrier(2)

    def put(title):
        barrier.wait()
        return pg_store.update(1, title=title)["version"]

    with ThreadPoolExecutor(max_workers=2) as pool:
        assert sorted(pool.map(put, ["um", "dois"])) == [2, 3]

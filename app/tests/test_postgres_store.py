from concurrent.futures import ThreadPoolExecutor

import psycopg
import pytest

from tasks_api import create_app
from tasks_api.migrate import available, latest_version, migrate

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
    assert client.delete("/tasks/1").status_code == 200
    assert client.put("/tasks/1", json={"done": False}).status_code == 404


def test_migrate_is_idempotent(empty_db):
    assert migrate(empty_db) == ["0001_create_tasks.sql"]
    assert migrate(empty_db) == []
    assert applied_versions(empty_db) == [1]


def test_migrate_adopts_legacy_table(empty_db):
    with psycopg.connect(empty_db) as conn:
        conn.execute(LEGACY_DDL)
        conn.execute("INSERT INTO tasks (title) VALUES ('antes das migrations')")
    assert migrate(empty_db) == ["0001_create_tasks.sql"]
    with psycopg.connect(empty_db) as conn:
        titles = [row[0] for row in conn.execute("SELECT title FROM tasks")]
    assert titles == ["antes das migrations"]
    assert applied_versions(empty_db) == [1]


def test_concurrent_migrations_apply_once(empty_db):
    with ThreadPoolExecutor(max_workers=3) as pool:
        results = list(pool.map(lambda _: migrate(empty_db), range(3)))
    assert sorted(len(applied) for applied in results) == [0, 0, 1]
    assert applied_versions(empty_db) == [1]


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
    (tmp_path / "0002_second.sql").write_text("SELECT 2;", encoding="utf-8")
    (tmp_path / "0001_first.sql").write_text("SELECT 1;", encoding="utf-8")
    (tmp_path / "notes.txt").write_text("ignorado", encoding="utf-8")
    assert [name for _, name, _ in available(tmp_path)] == ["0001_first.sql", "0002_second.sql"]
    assert latest_version(tmp_path) == 2


def test_migration_failure_rolls_back(empty_db, tmp_path):
    (tmp_path / "0001_ok.sql").write_text("CREATE TABLE tasks (id INT);", encoding="utf-8")
    (tmp_path / "0002_broken.sql").write_text("SELECT * FROM missing_table;", encoding="utf-8")
    with pytest.raises(psycopg.errors.UndefinedTable):
        migrate(empty_db, tmp_path)
    with psycopg.connect(empty_db) as conn:
        exists = conn.execute("SELECT to_regclass('tasks') IS NOT NULL").fetchone()[0]
    assert exists is False

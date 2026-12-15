import itertools
import os

import psycopg
import pytest

from tasks_api import create_app


class FakeStore:
    def __init__(self):
        self.tasks = {}
        self.ids = itertools.count(1)
        self.healthy = True
        self.schema_ok = True

    def check(self):
        if not self.healthy:
            raise psycopg.OperationalError("connection refused")
        return self.schema_ok

    def list(self, limit, after=0):
        return [self.tasks[k] for k in sorted(self.tasks) if k > after][:limit]

    def create(self, title):
        task = {"id": next(self.ids), "title": title, "done": False}
        self.tasks[task["id"]] = task
        return task

    def update(self, task_id, title=None, done=None):
        task = self.tasks.get(task_id)
        if task is None:
            return None
        if title is not None:
            task["title"] = title
        if done is not None:
            task["done"] = done
        return task

    def delete(self, task_id):
        return self.tasks.pop(task_id, None) is not None


@pytest.fixture
def store():
    return FakeStore()


@pytest.fixture
def client(store):
    return create_app(store).test_client()


TEST_DATABASE = "tasks_test"


@pytest.fixture
def empty_db():
    if not os.environ.get("PGHOST"):
        refusal = "PGHOST not set"
    elif os.environ["PGHOST"] not in ("localhost", "127.0.0.1"):
        refusal = "destructive Postgres tests only run against localhost"
    elif os.environ.get("PGDATABASE") != TEST_DATABASE:
        refusal = f"destructive Postgres tests only run against the {TEST_DATABASE} database"
    else:
        refusal = None
    if refusal:
        if os.environ.get("CI"):
            pytest.fail(refusal, pytrace=False)
        pytest.skip(refusal)
    with psycopg.connect(autocommit=True) as conn:
        conn.execute("DROP TABLE IF EXISTS tasks, schema_migrations")
    return ""


@pytest.fixture
def pg_store(empty_db):
    from tasks_api.migrate import migrate
    from tasks_api.store import PostgresStore

    migrate(empty_db)
    pg = PostgresStore(empty_db)
    yield pg
    pg.close()

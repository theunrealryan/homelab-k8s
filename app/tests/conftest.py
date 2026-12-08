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

    def check(self):
        if not self.healthy:
            raise psycopg.OperationalError("connection refused")

    def list(self):
        return [self.tasks[k] for k in sorted(self.tasks)]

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


@pytest.fixture
def pg_store():
    if not os.environ.get("PGHOST"):
        if os.environ.get("CI"):
            pytest.fail("PGHOST not set in CI", pytrace=False)
        pytest.skip("PGHOST not set")
    from tasks_api.store import PostgresStore

    pg = PostgresStore()
    pg.check()
    with pg.pool.connection() as conn:
        conn.execute("TRUNCATE tasks RESTART IDENTITY")
    yield pg
    pg.close()

from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

from .migrate import latest_version


class PostgresStore:
    def __init__(self, conninfo="", max_size=4):
        self.pool = ConnectionPool(
            conninfo,
            min_size=1,
            max_size=max_size,
            kwargs={
                "row_factory": dict_row,
                "options": "-c statement_timeout=5000",
                "keepalives_idle": 30,
                "keepalives_interval": 5,
                "keepalives_count": 3,
            },
            check=ConnectionPool.check_connection,
            timeout=5,
            open=True,
        )
        self.expected_version = latest_version()

    def check(self):
        with self.pool.connection(timeout=2) as conn:
            row = conn.execute("SELECT max(version) AS version FROM schema_migrations").fetchone()
        return row["version"] is not None and row["version"] >= self.expected_version

    def list(self, limit, after=0):
        with self.pool.connection() as conn:
            return conn.execute(
                "SELECT id, title, done FROM tasks WHERE id > %s ORDER BY id LIMIT %s",
                (after, limit),
            ).fetchall()

    def create(self, title):
        with self.pool.connection() as conn:
            return conn.execute(
                "INSERT INTO tasks (title) VALUES (%s) RETURNING id, title, done",
                (title,),
            ).fetchone()

    def update(self, task_id, title=None, done=None):
        with self.pool.connection() as conn:
            return conn.execute(
                "UPDATE tasks SET title = COALESCE(%s, title), done = COALESCE(%s, done) "
                "WHERE id = %s RETURNING id, title, done",
                (title, done, task_id),
            ).fetchone()

    def delete(self, task_id):
        with self.pool.connection() as conn:
            return conn.execute("DELETE FROM tasks WHERE id = %s RETURNING id", (task_id,)).fetchone() is not None

    def close(self):
        self.pool.close()

from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

SCHEMA_LOCK_ID = 4242

SCHEMA = """
CREATE TABLE IF NOT EXISTS tasks (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    title TEXT NOT NULL,
    done BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
)
"""


class PostgresStore:
    def __init__(self, conninfo="", max_size=4):
        self.pool = ConnectionPool(
            conninfo,
            min_size=1,
            max_size=max_size,
            kwargs={"row_factory": dict_row},
            check=ConnectionPool.check_connection,
            timeout=5,
            open=True,
        )
        self.schema_ready = False

    def check(self):
        with self.pool.connection(timeout=2) as conn:
            if self.schema_ready:
                conn.execute("SELECT 1")
                return
            conn.execute("SELECT pg_advisory_xact_lock(%s)", (SCHEMA_LOCK_ID,))
            conn.execute(SCHEMA)
        self.schema_ready = True

    def list(self):
        with self.pool.connection() as conn:
            return conn.execute("SELECT id, title, done FROM tasks ORDER BY id").fetchall()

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

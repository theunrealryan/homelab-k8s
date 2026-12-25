from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

from .errors import PreconditionFailed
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
                "connect_timeout": 2,
                "tcp_user_timeout": 5000,
            },
            check=self.check_connection,
            timeout=1,
            reconnect_timeout=1,
            open=True,
        )
        self.expected_version = latest_version()

    def check_connection(self, conn):
        try:
            ConnectionPool.check_connection(conn)
        except Exception:
            self.pool.drain()
            raise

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

    def get(self, task_id):
        with self.pool.connection() as conn:
            return conn.execute(
                "SELECT id, title, done, version FROM tasks WHERE id = %s",
                (task_id,),
            ).fetchone()

    def update(self, task_id, title=None, done=None, versions=None):
        sql = (
            "UPDATE tasks SET title = COALESCE(%s, title), done = COALESCE(%s, done), version = version + 1 "
            "WHERE id = %s"
        )
        params = [title, done, task_id]
        if versions is not None:
            sql += " AND version = ANY(%s::bigint[])"
            params.append(list(versions))
        with self.pool.connection() as conn:
            task = conn.execute(sql + " RETURNING id, title, done, version", params).fetchone()
            if task is None and versions is not None and self.exists(conn, task_id):
                raise PreconditionFailed
            return task

    def delete(self, task_id, versions=None):
        sql = "DELETE FROM tasks WHERE id = %s"
        params = [task_id]
        if versions is not None:
            sql += " AND version = ANY(%s::bigint[])"
            params.append(list(versions))
        with self.pool.connection() as conn:
            if conn.execute(sql + " RETURNING id", params).fetchone() is not None:
                return True
            if versions is not None and self.exists(conn, task_id):
                raise PreconditionFailed
            return False

    @staticmethod
    def exists(conn, task_id):
        return conn.execute("SELECT 1 FROM tasks WHERE id = %s", (task_id,)).fetchone() is not None

    def close(self):
        self.pool.close()

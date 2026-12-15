import logging
import time
from pathlib import Path

import psycopg

LOCK_ID = 4242
LOCK_TIMEOUT = "10s"
CONNECT_ATTEMPTS = 10
CONNECT_DELAY = 1
MIGRATIONS_DIR = Path(__file__).parent / "migrations"

log = logging.getLogger(__name__)


def available(directory=MIGRATIONS_DIR):
    migrations = {}
    for path in directory.glob("*.sql"):
        prefix = path.name.split("_", 1)[0]
        if not prefix.isdigit():
            raise ValueError(f"migration {path.name} must start with a numeric version")
        version = int(prefix)
        if version in migrations:
            raise ValueError(f"migrations {migrations[version][1]} and {path.name} share version {version}")
        migrations[version] = (version, path.name, path.read_text(encoding="utf-8"))
    return [migrations[version] for version in sorted(migrations)]


def latest_version(directory=MIGRATIONS_DIR):
    return max(version for version, _, _ in available(directory))


def connect(conninfo):
    for attempt in range(1, CONNECT_ATTEMPTS + 1):
        try:
            return psycopg.connect(conninfo)
        except psycopg.OperationalError as exc:
            if attempt == CONNECT_ATTEMPTS:
                raise
            log.warning("postgres not reachable (attempt %d of %d): %s", attempt, CONNECT_ATTEMPTS, exc)
            time.sleep(CONNECT_DELAY)


def migrate(conninfo="", directory=MIGRATIONS_DIR):
    applied_now = []
    with connect(conninfo) as conn:
        conn.execute("SELECT set_config('lock_timeout', %s, true)", (LOCK_TIMEOUT,))
        conn.execute("SELECT pg_advisory_xact_lock(%s)", (LOCK_ID,))
        conn.execute(
            "CREATE TABLE IF NOT EXISTS schema_migrations ("
            "version INTEGER PRIMARY KEY, name TEXT NOT NULL, "
            "applied_at TIMESTAMPTZ NOT NULL DEFAULT now())"
        )
        applied = {row[0] for row in conn.execute("SELECT version FROM schema_migrations")}
        for version, name, sql in available(directory):
            if version in applied:
                continue
            conn.execute(sql)
            conn.execute("INSERT INTO schema_migrations (version, name) VALUES (%s, %s)", (version, name))
            applied_now.append(name)
    for name in applied_now:
        log.info("applied migration %s", name)
    if not applied_now:
        log.info("schema up to date")
    return applied_now


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    migrate()

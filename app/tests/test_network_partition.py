import os
import subprocess
import threading
import time
import uuid

import psycopg
import pytest

from tasks_api.store import PostgresStore

IMAGE = os.environ.get("PG_PARTITION_IMAGE")


def docker(*args, check=True):
    return subprocess.run(["docker", *args], check=check, capture_output=True, text=True, timeout=60)


@pytest.fixture
def isolated_postgres():
    if not IMAGE:
        refusal = "PG_PARTITION_IMAGE not set"
        if os.environ.get("CI"):
            pytest.fail(refusal, pytrace=False)
        pytest.skip(refusal)
    suffix = uuid.uuid4().hex[:8]
    network = f"tasks-partition-{suffix}"
    name = f"tasks-partition-pg-{suffix}"
    docker("network", "create", network)
    try:
        docker("run", "-d", "--name", name, "--network", network, "-e", "POSTGRES_PASSWORD=ci", IMAGE)
        deadline = time.monotonic() + 60
        while docker("exec", name, "pg_isready", "-h", "127.0.0.1", "-U", "postgres", check=False).returncode != 0:
            assert time.monotonic() < deadline, "the Postgres container did not become ready"
            time.sleep(0.5)
        address = docker(
            "inspect", "-f", f'{{{{(index .NetworkSettings.Networks "{network}").IPAddress}}}}', name
        ).stdout.strip()
        yield network, name, address
    finally:
        docker("rm", "-f", name, check=False)
        docker("network", "rm", network, check=False)


def test_call_on_a_connection_whose_peer_vanished_without_a_reset_fails_within_the_tcp_user_timeout(isolated_postgres):
    network, name, address = isolated_postgres
    store = PostgresStore(f"host={address} user=postgres password=ci dbname=postgres")
    try:
        with store.pool.connection() as conn:
            assert conn.execute("SELECT 1").fetchone() == {"?column?": 1}

        docker("network", "disconnect", network, name)

        outcome = {}

        def call():
            started = time.monotonic()
            try:
                with store.pool.connection() as conn:
                    conn.execute("SELECT 1")
                outcome["error"] = None
            except psycopg.Error as exc:
                outcome["error"] = exc
            outcome["elapsed"] = time.monotonic() - started

        caller = threading.Thread(target=call, daemon=True)
        started = time.monotonic()
        caller.start()
        caller.join(8)
        assert not caller.is_alive(), f"the call was still blocked {time.monotonic() - started:.1f} s after the peer vanished"
        assert outcome["error"] is not None
        assert outcome["elapsed"] < 8
    finally:
        store.pool.close(timeout=0)

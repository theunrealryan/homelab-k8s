from tasks_api import create_app


def test_crud_against_postgres(pg_store):
    client = create_app(pg_store).test_client()
    assert client.get("/ready").status_code == 200
    created = client.post("/tasks", json={"title": "persistir"}).get_json()
    assert created == {"id": 1, "title": "persistir", "done": False}
    assert client.put("/tasks/1", json={"done": True}).get_json()["done"] is True
    assert client.get("/tasks").get_json() == [{"id": 1, "title": "persistir", "done": True}]
    assert client.delete("/tasks/1").status_code == 200
    assert client.put("/tasks/1", json={"done": False}).status_code == 404


def test_schema_check_is_idempotent(pg_store):
    pg_store.schema_ready = False
    pg_store.check()
    pg_store.check()
    assert pg_store.schema_ready

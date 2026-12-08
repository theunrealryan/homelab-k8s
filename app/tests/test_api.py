import pytest

from tasks_api import create_app


def test_health_has_no_dependencies(client, store):
    store.healthy = False
    response = client.get("/health")
    assert response.status_code == 200
    assert response.get_json() == {"status": "healthy"}


def test_ready_reflects_database(client, store):
    assert client.get("/ready").status_code == 200
    store.healthy = False
    response = client.get("/ready")
    assert response.status_code == 503
    assert response.get_json() == {"status": "unavailable"}


def test_ready_fails_while_schema_is_behind(client, store):
    store.schema_ok = False
    response = client.get("/ready")
    assert response.status_code == 503
    assert response.get_json() == {"status": "unavailable"}


def test_list_starts_empty(client):
    response = client.get("/tasks")
    assert response.status_code == 200
    assert response.get_json() == []


def test_create_and_list(client):
    response = client.post("/tasks", json={"title": "  estudar k8s  "})
    assert response.status_code == 201
    assert response.get_json() == {"id": 1, "title": "estudar k8s", "done": False}
    assert client.get("/tasks").get_json() == [{"id": 1, "title": "estudar k8s", "done": False}]


@pytest.mark.parametrize(
    "body",
    [None, [], {}, {"title": ""}, {"title": "   "}, {"title": 42}, {"title": "x" * 201}],
)
def test_create_rejects_invalid_title(client, body):
    response = client.post("/tasks", json=body)
    assert response.status_code == 400
    assert "error" in response.get_json()


def test_create_rejects_non_json(client):
    response = client.post("/tasks", data="title=x", content_type="application/x-www-form-urlencoded")
    assert response.status_code == 400


def test_update(client):
    client.post("/tasks", json={"title": "a"})
    response = client.put("/tasks/1", json={"done": True})
    assert response.status_code == 200
    assert response.get_json() == {"id": 1, "title": "a", "done": True}
    response = client.put("/tasks/1", json={"title": "b"})
    assert response.get_json() == {"id": 1, "title": "b", "done": True}


@pytest.mark.parametrize("body", [{}, {"other": 1}, {"done": "yes"}, {"title": ""}, None])
def test_update_rejects_invalid_body(client, body):
    client.post("/tasks", json={"title": "a"})
    assert client.put("/tasks/1", json=body).status_code == 400


def test_update_missing_task(client):
    response = client.put("/tasks/99", json={"done": True})
    assert response.status_code == 404
    assert response.get_json() == {"error": "Tarefa não encontrada"}


def test_delete(client):
    client.post("/tasks", json={"title": "a"})
    response = client.delete("/tasks/1")
    assert response.status_code == 200
    assert response.get_json() == {"result": True}
    assert client.delete("/tasks/1").status_code == 404


def test_unknown_route_returns_json(client):
    response = client.get("/nope")
    assert response.status_code == 404
    assert response.get_json() == {"error": "Rota não encontrada"}


def test_metrics_group_by_route_and_skip_probes(store):
    from prometheus_client import CollectorRegistry, generate_latest

    registry = CollectorRegistry()
    client = create_app(store, registry=registry).test_client()
    client.post("/tasks", json={"title": "a"})
    client.put("/tasks/1", json={"done": True})
    client.get("/health")
    body = generate_latest(registry).decode()
    assert 'url_rule="/tasks/<int:task_id>"' in body
    assert 'url_rule="/health"' not in body


def test_metrics_are_not_served_on_the_public_port(client):
    assert client.get("/metrics").status_code == 404


def test_oversized_body_is_rejected(client):
    response = client.post("/tasks", data="x" * (17 * 1024), content_type="application/json")
    assert response.status_code == 413
    assert response.get_json() == {"error": "Corpo da requisição grande demais"}


def test_database_error_returns_503(client, store):
    import psycopg

    def broken():
        raise psycopg.OperationalError("down")

    store.list = broken
    response = client.get("/tasks")
    assert response.status_code == 503
    assert response.get_json() == {"error": "Banco de dados indisponível"}

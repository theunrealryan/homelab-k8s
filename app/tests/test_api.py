from io import BytesIO

import psycopg
import pytest
from psycopg_pool import PoolClosed, PoolTimeout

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
    [
        None,
        [],
        {},
        {"title": ""},
        {"title": "   "},
        {"title": 42},
        {"title": "x" * 201},
        {"title": "a\u0000b"},
        {"title": "a\ud800b"},
    ],
)
def test_create_rejects_invalid_title(client, body):
    response = client.post("/tasks", json=body)
    assert response.status_code == 400
    assert "error" in response.get_json()


def test_title_limit_ignores_surrounding_spaces(client):
    response = client.post("/tasks", json={"title": "  " + "x" * 200 + "  "})
    assert response.status_code == 201
    assert response.get_json()["title"] == "x" * 200


def test_create_rejects_non_json(client):
    response = client.post("/tasks", data="title=x", content_type="application/x-www-form-urlencoded")
    assert response.status_code == 400


def test_unexpected_error_returns_json(store, monkeypatch):
    def fail(title):
        raise RuntimeError("falha inesperada")

    monkeypatch.setattr(store, "create", fail)
    response = create_app(store).test_client().post("/tasks", json={"title": "a"})
    assert response.status_code == 500
    assert response.get_json() == {"error": "Erro interno"}


def test_update(client):
    client.post("/tasks", json={"title": "a"})
    response = client.put("/tasks/1", json={"done": True})
    assert response.status_code == 200
    assert response.get_json() == {"id": 1, "title": "a", "done": True}
    response = client.put("/tasks/1", json={"title": "b"})
    assert response.get_json() == {"id": 1, "title": "b", "done": True}


@pytest.mark.parametrize(
    "body",
    [{}, {"other": 1}, {"done": "yes"}, {"title": ""}, {"title": "a\u0000b"}, {"title": "a\ud800b"}, None],
)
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
    client.get("/ready")
    body = generate_latest(registry).decode()
    assert 'url_rule="/tasks/<int:task_id>"' in body
    assert 'url_rule="/health"' not in body
    assert 'url_rule="/ready"' not in body


def test_metrics_labels_stay_bounded_for_unknown_methods_and_paths(store):
    from prometheus_client import CollectorRegistry

    registry = CollectorRegistry()
    client = create_app(store, registry=registry).test_client()
    for n in range(5):
        response = client.open("/tasks", method=f"FOO{n}")
        assert response.status_code == 405
        assert response.headers["Allow"] == "GET, HEAD, OPTIONS, POST"
        assert client.open(f"/nada{n}", method=f"BAR{n}").status_code == 404
    labels = [sample.labels for metric in registry.collect() for sample in metric.samples]
    assert {item["method"] for item in labels if "method" in item} == {"OTHER"}
    assert {item["url_rule"] for item in labels if "url_rule" in item} == {"None"}


@pytest.mark.parametrize("method", ["GET", "HEAD", "POST", "PUT", "DELETE", "OPTIONS", "PATCH"])
def test_metrics_keep_the_standard_methods(store, method):
    from prometheus_client import CollectorRegistry

    registry = CollectorRegistry()
    create_app(store, registry=registry).test_client().open("/tasks", method=method)
    samples = [sample for metric in registry.collect() for sample in metric.samples]
    assert {sample.labels["method"] for sample in samples if "method" in sample.labels} == {method}


def test_metrics_are_not_served_on_the_public_port(client):
    assert client.get("/metrics").status_code == 404


def chunked_body(size):
    return {
        "input_stream": BytesIO(b'{"title": "a"}'.ljust(size)),
        "environ_overrides": {"wsgi.input_terminated": True, "CONTENT_LENGTH": ""},
        "content_type": "application/json",
    }


@pytest.mark.parametrize(
    "body",
    [
        {"data": "x" * (17 * 1024), "content_type": "application/json"},
        {"data": "x" * (17 * 1024), "content_type": "text/plain"},
        chunked_body(16 * 1024 + 1),
        chunked_body(64 * 1024),
    ],
    ids=["json", "other-type", "chunked-one-over", "chunked-far-over"],
)
def test_oversized_body_is_rejected(client, body):
    response = client.post("/tasks", **body)
    assert response.status_code == 413
    assert response.get_json() == {"error": "Corpo da requisição grande demais"}


def test_chunked_body_at_the_limit_is_accepted(client):
    assert client.post("/tasks", **chunked_body(16 * 1024)).status_code == 201


def test_list_paginates_with_link_header(client):
    for n in range(5):
        client.post("/tasks", json={"title": f"t{n}"})
    first = client.get("/tasks?limit=2")
    assert [t["id"] for t in first.get_json()] == [1, 2]
    assert first.headers["Link"] == '</tasks?limit=2&after=2>; rel="next"'
    second = client.get("/tasks?limit=2&after=2")
    assert [t["id"] for t in second.get_json()] == [3, 4]
    last = client.get("/tasks?limit=2&after=4")
    assert [t["id"] for t in last.get_json()] == [5]
    assert "Link" not in last.headers


def test_list_accepts_leading_zeros(client):
    client.post("/tasks", json={"title": "t"})
    assert client.get("/tasks?limit=0000000000000000000001&after=000").status_code == 200


def test_list_has_no_link_when_page_is_exactly_full(client):
    for n in range(2):
        client.post("/tasks", json={"title": f"t{n}"})
    response = client.get("/tasks?limit=2")
    assert len(response.get_json()) == 2
    assert "Link" not in response.headers


def test_list_defaults_to_fifty(client):
    for n in range(51):
        client.post("/tasks", json={"title": f"t{n}"})
    response = client.get("/tasks")
    assert len(response.get_json()) == 50
    assert response.headers["Link"] == '</tasks?limit=50&after=50>; rel="next"'


@pytest.mark.parametrize(
    "query",
    [
        "limit=0",
        "limit=101",
        "limit=-1",
        "limit=abc",
        "limit=1.5",
        "limit=",
        "limit=%C2%B2",
        "limit=%201",
        "limit=%2B1",
        "after=-1",
        "after=x",
        "after=",
        "after=99999999999999999999",
    ],
)
def test_list_rejects_invalid_pagination(client, query):
    response = client.get(f"/tasks?{query}")
    assert response.status_code == 400
    assert "error" in response.get_json()


@pytest.mark.parametrize(
    "exc",
    [
        psycopg.OperationalError("down"),
        psycopg.InterfaceError("connection already closed"),
        PoolTimeout("couldn't get a connection after 5.00 sec"),
        PoolClosed("the pool is closed"),
        psycopg.errors.QueryCanceled("canceling statement due to statement timeout"),
    ],
)
def test_unreachable_database_returns_503_and_logs_the_cause(client, store, exc, caplog):
    def broken(**_):
        raise exc

    store.list = broken
    response = client.get("/tasks")
    assert response.status_code == 503
    assert response.get_json() == {"error": "Banco de dados indisponível"}
    assert str(exc) in caplog.text


@pytest.mark.parametrize(
    "exc",
    [
        psycopg.errors.UndefinedColumn("column \"titel\" does not exist"),
        psycopg.DataError("value out of range"),
    ],
)
def test_query_bug_returns_500(client, store, exc):
    def broken(**_):
        raise exc

    store.list = broken
    response = client.get("/tasks")
    assert response.status_code == 500
    assert response.get_json() == {"error": "Erro interno"}


@pytest.mark.parametrize(
    "method, path, kwargs, status",
    [
        ("get", "/health", {}, 200),
        ("get", "/ready", {}, 200),
        ("get", "/tasks", {}, 200),
        ("post", "/tasks", {"json": {"title": "a"}}, 201),
        ("post", "/tasks", {"json": {}}, 400),
        ("put", "/tasks/99", {"json": {"done": True}}, 404),
        ("get", "/nada", {}, 404),
        ("patch", "/tasks", {}, 405),
    ],
)
def test_every_response_has_hardening_headers(client, method, path, kwargs, status):
    response = getattr(client, method)(path, **kwargs)
    assert response.status_code == status
    assert response.headers["X-Content-Type-Options"] == "nosniff"
    assert response.headers["Cache-Control"] == "no-store"


def test_hardening_headers_on_server_error(client, store):
    def broken(**_):
        raise RuntimeError("boom")

    store.list = broken
    response = client.get("/tasks")
    assert response.status_code == 500
    assert response.headers["X-Content-Type-Options"] == "nosniff"
    assert response.headers["Cache-Control"] == "no-store"


DEEP_ARRAY = "[" * 16000


def test_create_rejects_deeply_nested_body(client):
    response = client.post("/tasks", data=DEEP_ARRAY, content_type="application/json")
    assert response.status_code == 400
    assert response.get_json() == {"error": "O título é obrigatório"}


def test_update_rejects_deeply_nested_body(client, store):
    store.create("a")
    response = client.put("/tasks/1", data=DEEP_ARRAY, content_type="application/json")
    assert response.status_code == 400
    assert response.get_json() == {"error": "Dados inválidos"}


@pytest.mark.parametrize(
    "method, path, allow",
    [
        ("patch", "/tasks", {"GET", "HEAD", "OPTIONS", "POST"}),
        ("post", "/tasks/1", {"DELETE", "GET", "HEAD", "OPTIONS", "PUT"}),
        ("delete", "/health", {"GET", "HEAD", "OPTIONS"}),
    ],
)
def test_method_not_allowed_lists_allowed_methods(client, method, path, allow):
    response = getattr(client, method)(path)
    assert response.status_code == 405
    assert response.get_json() == {"error": "Método não permitido"}
    assert {m.strip() for m in response.headers["Allow"].split(",")} == allow


@pytest.mark.parametrize("method", ["get", "put", "delete"])
def test_task_id_accepts_only_ascii_digits(client, method):
    client.post("/tasks", json={"title": "a"})
    response = getattr(client, method)("/tasks/%D9%A1", json={"done": True})
    assert response.status_code == 404
    assert response.get_json() == {"error": "Rota não encontrada"}
    assert client.get("/tasks").get_json() == [{"id": 1, "title": "a", "done": False}]

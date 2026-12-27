import pytest

from tasks_api.etag import ANY, format_etag, parse


@pytest.fixture
def task(client):
    return client.post("/tasks", json={"title": "a"}).get_json()


def test_get_returns_task_and_strong_etag(client, task):
    response = client.get("/tasks/1")
    assert response.status_code == 200
    assert response.get_json() == {"id": 1, "title": "a", "done": False}
    assert response.headers["ETag"] == '"1"'
    assert response.headers["Cache-Control"] == "no-store"


def test_get_missing_task(client):
    response = client.get("/tasks/99")
    assert response.status_code == 404
    assert response.get_json() == {"error": "Tarefa não encontrada"}


@pytest.mark.parametrize("header", ['"1"', 'W/"1"', '"7", "1"', "*", ' "1" '])
def test_get_with_matching_if_none_match_is_304(client, task, header):
    response = client.get("/tasks/1", headers={"If-None-Match": header})
    assert response.status_code == 304
    assert response.data == b""
    assert response.headers["ETag"] == '"1"'
    assert response.headers["Cache-Control"] == "no-store"
    assert response.headers["X-Content-Type-Options"] == "nosniff"


@pytest.mark.parametrize("header", ['"2"', '"01"', "1", "", '"1', '"abc"'])
def test_get_with_other_if_none_match_is_200(client, task, header):
    response = client.get("/tasks/1", headers={"If-None-Match": header})
    assert response.status_code == 200
    assert response.headers["ETag"] == '"1"'


def test_if_none_match_on_missing_task_is_404(client):
    assert client.get("/tasks/99", headers={"If-None-Match": "*"}).status_code == 404


def test_put_returns_new_etag_and_body_without_version(client, task):
    response = client.put("/tasks/1", json={"done": True})
    assert response.status_code == 200
    assert response.get_json() == {"id": 1, "title": "a", "done": True}
    assert response.headers["ETag"] == '"2"'
    assert client.get("/tasks/1").headers["ETag"] == '"2"'


def test_list_and_create_bodies_have_no_version(client, task):
    assert task == {"id": 1, "title": "a", "done": False}
    assert client.get("/tasks").get_json() == [task]


def test_two_puts_with_the_same_etag_give_200_then_412(client, task):
    etag = client.get("/tasks/1").headers["ETag"]
    first = client.put("/tasks/1", json={"title": "b"}, headers={"If-Match": etag})
    second = client.put("/tasks/1", json={"title": "c"}, headers={"If-Match": etag})
    assert first.status_code == 200
    assert first.headers["ETag"] == '"2"'
    assert second.status_code == 412
    assert second.get_json() == {"error": "A versão da tarefa mudou"}
    assert client.get("/tasks/1").get_json()["title"] == "b"


def test_put_without_if_match_keeps_overwriting(client, task):
    assert client.put("/tasks/1", json={"title": "b"}).status_code == 200
    assert client.put("/tasks/1", json={"title": "c"}).status_code == 200


@pytest.mark.parametrize("header", ["*", '"1"', '"9", "1"'])
def test_put_if_match_that_holds(client, task, header):
    response = client.put("/tasks/1", json={"done": True}, headers={"If-Match": header})
    assert response.status_code == 200


@pytest.mark.parametrize("header", ['"2"', 'W/"1"', "1", "", '"abc"', '"01"', '"1', '"99999999999999999999"'])
def test_put_if_match_that_fails(client, task, header):
    response = client.put("/tasks/1", json={"done": True}, headers={"If-Match": header})
    assert response.status_code == 412
    assert client.get("/tasks/1").get_json()["done"] is False


def test_put_if_match_on_missing_task_is_404(client):
    for header in ("*", '"1"'):
        response = client.put("/tasks/99", json={"done": True}, headers={"If-Match": header})
        assert response.status_code == 404


def test_put_invalid_body_wins_over_precondition(client, task):
    assert client.put("/tasks/1", json={}, headers={"If-Match": '"9"'}).status_code == 400


def test_delete_with_stale_etag_is_412_and_keeps_the_task(client, task):
    assert client.delete("/tasks/1", headers={"If-Match": '"2"'}).status_code == 412
    assert client.get("/tasks/1").status_code == 200


def test_delete_with_current_etag_or_star(client, task):
    assert client.delete("/tasks/1", headers={"If-Match": '"1"'}).status_code == 200
    client.post("/tasks", json={"title": "b"})
    assert client.delete("/tasks/2", headers={"If-Match": "*"}).status_code == 200


def test_delete_if_match_on_missing_task_is_404(client):
    assert client.delete("/tasks/99", headers={"If-Match": '"1"'}).status_code == 404


@pytest.mark.parametrize(
    "method, kwargs, status",
    [
        ("put", {"json": {"done": True}, "headers": {"If-Match": '"9"'}}, 412),
        ("delete", {"headers": {"If-Match": '"9"'}}, 412),
    ],
)
def test_precondition_failures_have_hardening_headers(client, task, method, kwargs, status):
    response = getattr(client, method)("/tasks/1", **kwargs)
    assert response.status_code == status
    assert response.headers["Cache-Control"] == "no-store"
    assert response.headers["X-Content-Type-Options"] == "nosniff"


def test_etag_format_round_trips():
    assert parse(format_etag(12), allow_weak=False) == {12}


def test_parse_star_and_weak_rules():
    assert parse(" * ", allow_weak=False) == ANY
    assert parse('W/"3", "4"', allow_weak=False) == {4}
    assert parse('W/"3", "4"', allow_weak=True) == {3, 4}
    assert parse('"3" "4"', allow_weak=True) == frozenset()


@pytest.mark.parametrize(
    ("header", "versions"),
    [('"3",', {3}), (',"3"', {3}), ('"3" ,, "4"', {3, 4}), (' , "3" , ,', {3})],
)
def test_parse_ignores_empty_list_elements(header, versions):
    assert parse(header, allow_weak=True) == versions


@pytest.mark.parametrize("header", ["W/3", '"3"x', '"3" "4"', '"1", x', "", ","])
def test_parse_rejects_malformed_lists(header):
    assert parse(header, allow_weak=True) == frozenset()

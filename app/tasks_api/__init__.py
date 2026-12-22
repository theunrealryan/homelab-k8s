import atexit
import logging

import psycopg
from flask import Flask, jsonify, request
from prometheus_client import CollectorRegistry
from prometheus_flask_exporter import PrometheusMetrics
from psycopg_pool import PoolTimeout

MAX_TITLE_LENGTH = 200
MAX_BODY_BYTES = 16 * 1024
DEFAULT_PAGE_SIZE = 50
MAX_PAGE_SIZE = 100
MAX_TASK_ID = 2**63 - 1

log = logging.getLogger(__name__)


def error(message, status):
    return jsonify({"error": message}), status


def read_json():
    try:
        return request.get_json(silent=True)
    except RecursionError:
        return None


def parse_title(value):
    if not isinstance(value, str) or not value.strip() or "\x00" in value:
        return None
    try:
        value.encode("utf-8")
    except UnicodeEncodeError:
        return None
    title = value.strip()
    return title if len(title) <= MAX_TITLE_LENGTH else None


def parse_int(value, default, minimum, maximum):
    if value is None:
        return default
    if not value.isascii() or not value.isdigit():
        return None
    value = value.lstrip("0") or "0"
    if len(value) > len(str(maximum)):
        return None
    number = int(value)
    return number if minimum <= number <= maximum else None


def create_app(store=None, registry=None):
    app = Flask(__name__)
    app.config["MAX_CONTENT_LENGTH"] = MAX_BODY_BYTES
    if store is None:
        from .store import PostgresStore

        store = PostgresStore()
        atexit.register(store.close)
    app.extensions["store"] = store

    registry = registry or CollectorRegistry()
    app.extensions["metrics_registry"] = registry
    PrometheusMetrics(
        app,
        path=None,
        group_by="url_rule",
        registry=registry,
        excluded_paths=["/health", "/ready"],
    )

    @app.after_request
    def harden_headers(response):
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["Cache-Control"] = "no-store"
        return response

    @app.get("/health")
    def health():
        return jsonify({"status": "healthy"})

    @app.get("/ready")
    def ready():
        try:
            schema_ok = store.check()
        except (psycopg.Error, PoolTimeout):
            log.warning("database not ready", exc_info=True)
            return jsonify({"status": "unavailable"}), 503
        if not schema_ok:
            log.warning("database schema is behind this version")
            return jsonify({"status": "unavailable"}), 503
        return jsonify({"status": "ready"})

    @app.get("/tasks")
    def list_tasks():
        limit = parse_int(request.args.get("limit"), DEFAULT_PAGE_SIZE, 1, MAX_PAGE_SIZE)
        if limit is None:
            return error(f"limit deve ser um inteiro entre 1 e {MAX_PAGE_SIZE}", 400)
        after = parse_int(request.args.get("after"), 0, 0, MAX_TASK_ID)
        if after is None:
            return error("after deve ser o id de uma tarefa", 400)
        tasks = store.list(limit=limit + 1, after=after)
        response = jsonify(tasks[:limit])
        if len(tasks) > limit:
            response.headers["Link"] = f'</tasks?limit={limit}&after={tasks[limit - 1]["id"]}>; rel="next"'
        return response

    @app.post("/tasks")
    def create_task():
        data = read_json()
        if not isinstance(data, dict) or "title" not in data:
            return error("O título é obrigatório", 400)
        title = parse_title(data["title"])
        if title is None:
            return error(f"O título deve ser texto entre 1 e {MAX_TITLE_LENGTH} caracteres", 400)
        return jsonify(store.create(title)), 201

    @app.put("/tasks/<int:task_id>")
    def update_task(task_id):
        data = read_json()
        if not isinstance(data, dict) or not data.keys() & {"title", "done"}:
            return error("Dados inválidos", 400)
        title = None
        if "title" in data:
            title = parse_title(data["title"])
            if title is None:
                return error(f"O título deve ser texto entre 1 e {MAX_TITLE_LENGTH} caracteres", 400)
        done = data.get("done")
        if "done" in data and not isinstance(done, bool):
            return error("O campo done deve ser booleano", 400)
        task = store.update(task_id, title=title, done=done)
        if task is None:
            return error("Tarefa não encontrada", 404)
        return jsonify(task)

    @app.delete("/tasks/<int:task_id>")
    def delete_task(task_id):
        if not store.delete(task_id):
            return error("Tarefa não encontrada", 404)
        return jsonify({"result": True})

    @app.errorhandler(404)
    def not_found(_):
        return error("Rota não encontrada", 404)

    @app.errorhandler(405)
    def method_not_allowed(exc):
        response, status = error("Método não permitido", 405)
        if exc.valid_methods:
            response.headers["Allow"] = ", ".join(sorted(exc.valid_methods))
        return response, status

    @app.errorhandler(413)
    def payload_too_large(_):
        return error("Corpo da requisição grande demais", 413)

    @app.errorhandler(500)
    def internal_error(_):
        return error("Erro interno", 500)

    @app.errorhandler(psycopg.OperationalError)
    @app.errorhandler(psycopg.InterfaceError)
    def database_unavailable(_):
        log.exception("database error")
        return error("Banco de dados indisponível", 503)

    return app

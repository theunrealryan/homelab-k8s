import re
from pathlib import Path

import pytest
import schemathesis
import yaml
from flask import jsonify
from hypothesis import HealthCheck, settings

from tasks_api import create_app

SPEC_PATH = Path(__file__).resolve().parent.parent / "openapi.yaml"
IMPLICIT_METHODS = {"HEAD", "OPTIONS"}
FLASK_BUILTIN_ENDPOINTS = {"static"}

CONFIG = schemathesis.Config.from_dict(
    {
        "seed": 20240601,
        "generation": {"max-examples": 40, "deterministic": True},
        "suppress-health-check": ["too_slow"],
        "checks": {
            "positive_data_acceptance": {
                "expected-statuses": ["2xx", "3xx", "401", "403", "404", "409", "412", "429", "5xx"],
            },
        },
    }
)


@pytest.fixture(scope="module")
def spec():
    return yaml.safe_load(SPEC_PATH.read_text(encoding="utf-8"))


@pytest.fixture
def api_schema(pg_store, spec):
    app = create_app(pg_store)
    app.add_url_rule("/openapi.json", "openapi", lambda: jsonify(spec))
    return schemathesis.openapi.from_wsgi("/openapi.json", app, config=CONFIG)


schema = schemathesis.pytest.from_fixture("api_schema")


@schema.parametrize()
@settings(suppress_health_check=[HealthCheck.function_scoped_fixture])
def test_api_follows_contract(case):
    case.call_and_validate()


def flask_operations():
    app = create_app(store=object())
    operations = set()
    for rule in app.url_map.iter_rules():
        if rule.endpoint in FLASK_BUILTIN_ENDPOINTS:
            continue
        path = re.sub(r"<(?:[^:>]+:)?([^>]+)>", r"{\1}", rule.rule)
        for method in rule.methods - IMPLICIT_METHODS:
            operations.add((method, path))
    return operations


def spec_operations(spec):
    return {
        (method.upper(), path)
        for path, item in spec["paths"].items()
        for method in item
        if method in {"get", "put", "post", "delete", "patch"}
    }


def test_spec_documents_every_registered_route(spec):
    undocumented = flask_operations() - spec_operations(spec)
    assert not undocumented


def test_spec_has_no_route_the_app_lacks(spec):
    phantom = spec_operations(spec) - flask_operations()
    assert not phantom

import logging
import os

from prometheus_client import start_http_server

from tasks_api import create_app

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")

app = create_app()
start_http_server(int(os.environ.get("METRICS_PORT", "9100")), registry=app.extensions["metrics_registry"])

import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MAX_BODY = 1 << 20


class Handler(BaseHTTPRequestHandler):
    timeout = 10

    def do_POST(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_BODY:
            self.send_response(413 if length > MAX_BODY else 400)
            self.end_headers()
            return
        try:
            payload = json.loads(self.rfile.read(length))
            for alert in payload["alerts"]:
                labels = alert.get("labels", {})
                annotations = alert.get("annotations", {})
                print(
                    json.dumps(
                        {
                            "receiver": payload.get("receiver"),
                            "status": alert.get("status"),
                            "alertname": labels.get("alertname"),
                            "namespace": labels.get("namespace"),
                            "severity": labels.get("severity"),
                            "startsAt": alert.get("startsAt"),
                            "endsAt": alert.get("endsAt"),
                            "summary": annotations.get("summary"),
                            "description": annotations.get("description"),
                            "runbook_url": annotations.get("runbook_url"),
                        }
                    ),
                    flush=True,
                )
        except (ValueError, KeyError, TypeError, AttributeError, RecursionError):
            self.send_response(400)
            self.end_headers()
            return
        self.send_response(200)
        self.end_headers()

    def do_GET(self):
        self.send_response(200 if self.path == "/healthz" else 404)
        self.end_headers()

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("", 8080), Handler).serve_forever()

import json
from http.server import BaseHTTPRequestHandler, HTTPServer

MAX_BODY = 1 << 20


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > MAX_BODY:
            self.send_response(413 if length > MAX_BODY else 400)
            self.end_headers()
            return
        try:
            payload = json.loads(self.rfile.read(length))
            for alert in payload["alerts"]:
                labels = alert.get("labels", {})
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
                            "summary": alert.get("annotations", {}).get("summary"),
                        }
                    ),
                    flush=True,
                )
        except (ValueError, KeyError, TypeError, AttributeError):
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


HTTPServer(("", 8080), Handler).serve_forever()

import collections
import concurrent.futures
import http.client
import itertools
import json
import signal
import socket
import ssl
import subprocess
import sys
import threading
import time

TIMEOUT = 5
RATES = {"GET": 8, "POST": 2}
QUIET = 15
SLOW = 1000
GROUPS = {
    "Traefik": "kube-system/traefik-",
    "CoreDNS": "kube-system/coredns-",
    "API do prod": "tasks-prod/tasks-api-",
    "Postgres do prod": "tasks-prod/postgres-0",
    "Webhook de admissão": "cosign-system/policy-controller-webhook-",
}


def now():
    return time.time()


class Connection(http.client.HTTPSConnection):
    def connect(self):
        sock = socket.create_connection(("127.0.0.1", self.port), self.timeout)
        self.sock = self._context.wrap_socket(sock, server_hostname=self.host)


def request(context, host, method, path, body=None):
    conn = Connection(host, 8443, timeout=TIMEOUT, context=context)
    try:
        conn.request(method, path, body, {"Content-Type": "application/json", "Connection": "close"})
        response = conn.getresponse()
        return response.status, response.read()
    finally:
        conn.close()


def traffic(host, ca, prefix, out):
    context = ssl.create_default_context(cafile=ca)
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    lock = threading.Lock()

    def once(method, number, log):
        title = f"{prefix}-{number}" if method == "POST" else ""
        body = json.dumps({"title": title}) if title else None
        path = "/tasks" if title else "/tasks?limit=1"
        start, task = now(), ""
        try:
            status, payload = request(context, host, method, path, body)
            detail = str(status)
            if status == 201:
                task = json.loads(payload)["id"]
        except TimeoutError:
            detail = "timeout"
        except (OSError, http.client.HTTPException, ValueError) as err:
            detail = type(err).__name__
        row = [f"{start:.3f}", method, detail, f"{(now() - start) * 1000:.0f}", task, title]
        with lock:
            print(*row, sep="\t", file=log, flush=True)

    with open(out, "w", encoding="utf-8") as log, concurrent.futures.ThreadPoolExecutor(200) as pool:
        ticks = [(1 / rate, method) for method, rate in RATES.items()]
        due = {method: time.monotonic() for _, method in ticks}
        numbers = itertools.count(1)
        while not stop.is_set():
            for step, method in ticks:
                while due[method] <= time.monotonic():
                    pool.submit(once, method, next(numbers), log)
                    due[method] += step
            stop.wait(0.02)


def state(context):
    found = subprocess.run(
        ["kubectl", "get", "nodes,pods", "-A", "-o", "json", "--context", context, "--request-timeout=5s"],
        capture_output=True,
        text=True,
    )
    if found.returncode:
        return None
    seen = {}
    for item in json.loads(found.stdout)["items"]:
        meta = item["metadata"]
        ready = next((c["status"] for c in item["status"].get("conditions", []) if c["type"] == "Ready"), "-")
        if item["kind"] == "Node":
            seen[f"node/{meta['name']}"] = ready
        elif item["status"].get("phase") not in ("Succeeded", "Failed"):
            leaving = "Terminating" if "deletionTimestamp" in meta else "-"
            key = f"{meta['namespace']}/{meta['name']}/{meta['uid'][:8]}"
            seen[key] = f"{item['spec'].get('nodeName', '-')} {ready} {leaving}"
    return seen


def watch(context, out):
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    before = {}
    with open(out, "w", encoding="utf-8") as log:
        while not stop.is_set():
            seen = state(context)
            if seen is not None:
                at = now()
                for key in sorted(seen.keys() | before.keys()):
                    if seen.get(key) != before.get(key):
                        print(f"{at:.3f}", key, seen.get(key, "gone"), sep="\t", file=log, flush=True)
                before = seen
            stop.wait(1)


def read_traffic(path):
    with open(path, encoding="utf-8") as log:
        for line in log:
            at, method, detail, took, task, title = line.rstrip("\n").split("\t")
            yield float(at), method, detail, int(took), task, title


def read_timeline(path):
    with open(path, encoding="utf-8") as log:
        return [(float(at), key, value) for at, key, value in (line.rstrip("\n").split("\t") for line in log)]


def good(detail):
    return detail.isdigit() and 200 <= int(detail) < 300


def episodes(rows):
    found = []
    for at, _, detail, *_ in rows:
        if good(detail):
            continue
        if not found or at - found[-1][-1] > QUIET:
            found.append([])
        found[-1].append(at)
    return found


def group_of(key):
    return next((name for name, prefix in GROUPS.items() if key.startswith(prefix)), None)


def report(name, victim, killed, returned, traffic_log, timeline_log):
    killed, returned = float(killed), float(returned)
    rows = sorted(read_traffic(traffic_log))
    timeline = read_timeline(timeline_log)

    def since(at):
        return f"{max(at - killed, 0):.0f} s" if at < returned else f"{at - returned:.0f} s após a volta"

    print(f"\n#### {name}: {victim} fora por {returned - killed:.0f} s\n")
    print("| Fase | Método | Pedidos | Fora de 2xx | Respostas | Acima de 1 s, com 2xx |")
    print("| --- | --- | --- | --- | --- | --- |")
    phases = {
        "antes": (0, killed),
        "nó fora": (killed, returned),
        "nó de volta": (returned, float("inf")),
    }
    for phase, (begin, end) in phases.items():
        for method in RATES:
            part = [row for row in rows if begin <= row[0] < end and row[1] == method]
            counts = collections.Counter(row[2] for row in part)
            bad = sum(count for detail, count in counts.items() if not good(detail))
            slow = sum(1 for row in part if good(row[2]) and row[3] > SLOW)
            answers = ", ".join(f"{detail}: {count}" for detail, count in counts.most_common())
            print(f"| {phase} | {method} | {len(part)} | {bad} | {answers} | {slow} |")

    print("\n| Método | Primeiro erro | Último erro | Primeiro 2xx depois | Fora de 2xx no trecho |")
    print("| --- | --- | --- | --- | --- |")
    for method in RATES:
        mine = [row for row in rows if row[1] == method]
        for bad in episodes(mine):
            after = next((row[0] for row in mine if row[0] > bad[-1] and good(row[2])), None)
            total = sum(1 for row in mine if bad[0] <= row[0] <= bad[-1])
            back = since(after) if after else "não voltou"
            print(f"| {method} | {since(bad[0])} | {since(bad[-1])} | {back} | {len(bad)} de {total} |")

    print("\n| Marco | Quando |")
    print("| --- | --- |")
    node = [(at, value) for at, key, value in timeline if key == f"node/{victim}" and at >= killed]
    for at, value in node:
        print(f"| Nó com Ready={value} | {since(at)} |")
    for group in GROUPS:
        lines = [(at, key.split("/")[1], value) for at, key, value in timeline if group_of(key) == group]
        placed = {pod: value for at, pod, value in lines if at < killed}
        where = [value.split()[0] for value in placed.values() if value != "gone"]
        print(f"| {group}, antes | {', '.join(sorted(where))} |")
        for at, pod, value in lines:
            if at >= killed:
                print(f"| {group}, {pod}: {value} | {since(at)} |")


def verify(host, ca, logs):
    context = ssl.create_default_context(cafile=ca)
    stored, after = {}, 0
    while True:
        status, payload = request(context, host, "GET", f"/tasks?limit=100&after={after}")
        if status != 200:
            sys.exit(f"FALHOU: GET /tasks?after={after} respondeu {status} na conferência das escritas")
        page = json.loads(payload)
        if not page:
            break
        stored.update((str(task["id"]), task["title"]) for task in page)
        after = page[-1]["id"]
    titles = collections.Counter(stored.values())
    confirmed = lost = ghosts = repeated = 0
    for path, killed in zip(logs[::2], logs[1::2], strict=True):
        before = 0
        for at, method, detail, _, task, title in read_traffic(path):
            if method != "POST":
                continue
            if detail == "201":
                confirmed += 1
                before += at < float(killed)
                if titles[title] > 1:
                    repeated += 1
                    print(f"escrita confirmada gravada {titles[title]} vezes: {title}")
                if stored.get(task) != title:
                    lost += 1
                    print(f"escrita confirmada que sumiu: id {task}, {title}, no banco: {stored.get(task)}")
            elif titles[title]:
                ghosts += 1
        if not before:
            sys.exit(f"FALHOU: nenhuma escrita confirmada antes de o nó morrer em {path}")
    print(f"escritas sem 201 que mesmo assim foram gravadas: {ghosts}")
    if lost or repeated:
        sys.exit(f"FALHOU: de {confirmed} escritas confirmadas, {lost} sumiram e {repeated} foram gravadas mais de uma vez")
    print(f"ok: {confirmed} escritas confirmadas com 201, todas no banco uma vez só")


def ceiling(log, killed, seconds, percent):
    begin = float(killed)
    part = [detail for at, _, detail, *_ in read_traffic(log) if begin <= at < begin + float(seconds)]
    bad = sum(1 for detail in part if not good(detail))
    summary = f"{bad} de {len(part)} requisições fora de 2xx nos {seconds} s depois de o nó morrer; o teto é {percent}%"
    if not part or bad * 100 > len(part) * float(percent):
        sys.exit(f"FALHOU: {summary}")
    print(f"ok: {summary}")


def main():
    command, *args = sys.argv[1:]
    if command == "traffic":
        traffic(*args)
    elif command == "watch":
        watch(*args)
    elif command == "report":
        report(*args)
    elif command == "verify":
        verify(args[0], args[1], args[2:])
    elif command == "ceiling":
        ceiling(*args)
    else:
        sys.exit(f"comando desconhecido: {command}")


if __name__ == "__main__":
    main()

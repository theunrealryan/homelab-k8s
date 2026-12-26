import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from itertools import product
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PROMETHEUS = os.environ.get("SIGNALS_PROMETHEUS_URL", "http://127.0.0.1:29090")
LOKI = os.environ.get("SIGNALS_LOKI_URL", "http://127.0.0.1:23100")
WAIT_SECONDS = int(os.environ.get("SIGNALS_WAIT_SECONDS", "100"))
POLL_SECONDS = 5

SLO_WINDOWS = ("5m", "30m", "1h", "2h", "6h", "1d")
BUILTIN_VARIABLES = {
    "__rate_interval": "5m",
    "__interval": "1m",
    "__range": "1h",
    "__interval_ms": "60000",
    "__range_s": "3600",
    "__range_ms": "3600000",
}
VARIABLE = re.compile(r"\$\{(\w+)(?::\w+)?\}|\$(\w+)|\[\[(\w+)\]\]")


@dataclass(frozen=True)
class Exemption:
    metrics: tuple
    reason: str
    contains: str = ""
    label: str = ""
    structural: bool = False

    def covers(self, selector):
        return selector.name in self.metrics and self.contains in selector.text

    def describe(self):
        return f"{', '.join(self.metrics)} {self.contains}".strip()


EXEMPTIONS = (
    Exemption(
        metrics=("flask_http_request_total",),
        contains='status=~"5.."',
        label="status",
        reason="a série com status 5xx só nasce na primeira resposta 5xx; o painel usa `or vector(0)`",
    ),
    Exemption(
        metrics=("traefik_router_requests_total",),
        contains='code=~"5..|499|429"',
        label="code",
        reason="as séries com código 5xx, 499 ou 429 só nascem na primeira resposta desse tipo; sem erro o numerador do SLO é vazio",
    ),
    Exemption(
        metrics=tuple(f"tasks_api:slo_errors:ratio_rate{w}" for w in SLO_WINDOWS),
        reason="a razão de erros divide pela série de erros do Traefik, que só existe depois do primeiro erro",
    ),
    Exemption(
        metrics=("argocd_app_info",),
        contains="sync_status!=",
        label="sync_status",
        reason="o alerta olha o estado fora de Synced, que só existe com uma Application fora de sync",
    ),
    Exemption(
        metrics=("argocd_app_info",),
        contains="health_status!~",
        label="health_status",
        reason="o alerta olha o estado fora de Healthy e Progressing, que só existe com uma Application degradada",
    ),
    Exemption(
        metrics=("kube_pod_container_status_waiting_reason", "kube_pod_init_container_status_waiting_reason"),
        contains='reason="CreateContainerError"',
        reason="o kube-state-metrics só emite a série enquanto algum container está em espera; sem container preso a métrica não existe",
    ),
    Exemption(
        metrics=("kube_job_failed",),
        contains='condition="true"',
        reason="o kube-state-metrics só emite a série de um Job que registrou falha; sem Job falhado a métrica não existe",
    ),
    Exemption(
        metrics=("homelab_offsite_backup_newest_dump_timestamp_seconds",),
        reason="gravada por scripts/offsite-backup.sh no arquivo de texto do node-exporter do notebook; o runner não faz a cópia fora do cluster",
    ),
    Exemption(
        metrics=(
            "kube_horizontalpodautoscaler_status_current_replicas",
            "kube_horizontalpodautoscaler_status_desired_replicas",
        ),
        contains='namespace="tasks-dev"',
        reason="só o overlay do prod tem HPA",
        structural=True,
    ),
)


class QueryError(Exception):
    pass


@dataclass
class Selector:
    kind: str
    text: str
    name: str = ""
    matchers: tuple = ()
    origins: list = field(default_factory=list)
    found: bool = False
    exemption: Exemption = None


def call(base, path, params, get=False):
    query = urllib.parse.urlencode(params, doseq=True)
    request = urllib.request.Request(f"{base}{path}?{query}") if get else urllib.request.Request(f"{base}{path}", data=query.encode())
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)
    except urllib.error.HTTPError as err:
        detail = err.read().decode("utf-8", "replace").strip()
        try:
            detail = json.loads(detail).get("error", detail)
        except ValueError:
            pass
        raise QueryError(f"{path} respondeu {err.code}: {detail}") from None
    except urllib.error.URLError as err:
        raise QueryError(f"{base}{path} inacessível: {err.reason}") from None


def render(name, matchers):
    body = ",".join(
        f"{label}{op}{json.dumps(value, ensure_ascii=False)}"
        for label, op, value in matchers
        if not (label == "__name__" and op == "=" and value == name)
    )
    if body or not name:
        return f"{name}{{{body}}}"
    return name


def interpolate(text, values):
    def replace(match):
        name = next(group for group in match.groups() if group)
        if name in BUILTIN_VARIABLES:
            return BUILTIN_VARIABLES[name]
        return values.get(name, match.group(0))

    return VARIABLE.sub(replace, text)


def expansions(text, variables):
    names = []
    for match in VARIABLE.finditer(text):
        name = next(group for group in match.groups() if group)
        if name in variables and name not in names:
            names.append(name)
    for combo in product(*(variables[name] for name in names)):
        values = dict(zip(names, combo))
        yield interpolate(text, values), values


def read_yaml(path):
    text = path.read_text(encoding="utf-8")
    try:
        import yaml
    except ImportError:
        out = subprocess.run(["yq", "-o=json", ".", str(path)], check=True, capture_output=True, text=True, encoding="utf-8").stdout
        decoder, docs, pos = json.JSONDecoder(), [], 0
        while pos < len(out):
            if out[pos].isspace():
                pos += 1
                continue
            doc, pos = decoder.raw_decode(out, pos)
            docs.append(doc)
        return docs
    return list(yaml.safe_load_all(text))


def tracked_files():
    out = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, check=True, capture_output=True, text=True, encoding="utf-8").stdout
    return [ROOT / name for name in out.split("\0") if name]


def find_rules(node, path, group=""):
    if isinstance(node, dict):
        if "rules" in node and "name" in node and isinstance(node["rules"], list):
            group = node["name"]
        if "expr" in node and ("alert" in node or "record" in node):
            kind, name = ("alerta", node["alert"]) if "alert" in node else ("gravação", node["record"])
            yield f"{path}: grupo {group}, regra de {kind} {name}", str(node["expr"]), node.get("record")
        for value in node.values():
            yield from find_rules(value, path, group)
    elif isinstance(node, list):
        for item in node:
            yield from find_rules(item, path, group)


def dashboard_variables(dashboard, path):
    variables, problems = {}, []
    for var in dashboard.get("templating", {}).get("list", []):
        name, kind = var.get("name"), var.get("type")
        if var.get("multi") or var.get("includeAll"):
            problems.append(f"{path}: variável {name} é multi ou includeAll, que o teste não expande")
            continue
        if kind == "custom":
            values = [o["value"] for o in var.get("options", []) if o.get("value")]
            values = values or [v.strip() for v in str(var.get("query", "")).split(",") if v.strip()]
        elif kind == "constant":
            values = [str(var.get("query", ""))]
        elif kind == "interval":
            values = [str(var.get("query", "")).split(",")[0].strip()]
        else:
            problems.append(f"{path}: variável {name} do tipo {kind} não é suportada pelo teste")
            continue
        if not values or not all(values):
            problems.append(f"{path}: variável {name} sem valores")
            continue
        variables[name] = values
    return variables, problems


def find_panels(panels):
    for panel in panels:
        yield panel
        yield from find_panels(panel.get("panels", []))


def datasource_type(target, panel):
    datasource = target.get("datasource") or panel.get("datasource")
    if isinstance(datasource, dict):
        return datasource.get("type") or datasource.get("uid")
    return datasource


def collect():
    queries, problems = [], []
    for path in tracked_files():
        rel = path.relative_to(ROOT).as_posix()
        if rel.startswith(("tests/", ".github/")) or "/templates/" in rel:
            continue
        if path.suffix in (".yaml", ".yml"):
            if "expr:" not in path.read_text(encoding="utf-8", errors="replace"):
                continue
            for doc in read_yaml(path):
                for origin, expr, record in find_rules(doc, rel):
                    queries.append(("prometheus", origin, expr, {}, record))
        elif path.suffix == ".json":
            try:
                dashboard = json.loads(path.read_text(encoding="utf-8"))
            except ValueError:
                continue
            if not isinstance(dashboard, dict) or "panels" not in dashboard:
                continue
            variables, var_problems = dashboard_variables(dashboard, rel)
            problems += var_problems
            for panel in find_panels(dashboard["panels"]):
                for target in panel.get("targets", []):
                    expr = target.get("expr")
                    if not expr:
                        continue
                    kind = datasource_type(target, panel)
                    origin = f'{rel}: painel "{panel.get("title", "?")}", consulta {target.get("refId", "?")}'
                    if kind not in ("prometheus", "loki"):
                        problems.append(f"{origin}: datasource {kind} não é suportado pelo teste")
                        continue
                    queries.append((kind, origin, expr, variables, None))
    return queries, problems


def selector_nodes(node):
    if isinstance(node, dict):
        if node.get("type") in ("vectorSelector", "matrixSelector"):
            yield node
        for value in node.values():
            yield from selector_nodes(value)
    elif isinstance(node, list):
        for item in node:
            yield from selector_nodes(item)


def stream_selectors(query):
    out, i = [], 0
    while i < len(query):
        char = query[i]
        if char in "\"`":
            i = skip_string(query, i)
        elif char == "{":
            end = i + 1
            while end < len(query) and query[end] != "}":
                end = skip_string(query, end) if query[end] in "\"`" else end + 1
            out.append(query[i : end + 1])
            i = end + 1
        else:
            i += 1
    return out


def skip_string(text, start):
    quote, i = text[start], start + 1
    while i < len(text) and text[i] != quote:
        i += 2 if quote == '"' and text[i] == "\\" else 1
    return i + 1


def build_registry(queries, problems):
    registry = {}

    def add(kind, text, origin, name="", matchers=()):
        selector = registry.setdefault((kind, text), Selector(kind, text, name, tuple(matchers)))
        if origin not in selector.origins:
            selector.origins.append(origin)

    for kind, origin, expr, variables, record in queries:
        for text, values in expansions(expr, variables):
            where = origin + "".join(f" [{k}={v}]" for k, v in values.items())
            if kind == "prometheus":
                try:
                    tree = call(PROMETHEUS, "/api/v1/parse_query", {"query": text})["data"]
                except QueryError as err:
                    problems.append(f"{where}: PromQL inválido ({err})")
                    continue
                for node in selector_nodes(tree):
                    matchers = [(m["name"], m["type"], m["value"]) for m in node["matchers"]]
                    add("prometheus", render(node["name"], matchers), where, node["name"], matchers)
                if record:
                    add("prometheus", record, f"{origin} (série gravada pela regra)", record)
            else:
                try:
                    now = int(time.time())
                    call(LOKI, "/loki/api/v1/query_range", {"query": text, "limit": 1, "step": 60, "start": now - 3600, "end": now})
                except QueryError as err:
                    problems.append(f"{where}: LogQL inválido ({err})")
                    continue
                for stream in stream_selectors(text):
                    add("loki", stream, where)
    return registry


def has_series(selector_text, kind):
    if kind == "prometheus":
        result = call(PROMETHEUS, "/api/v1/query", {"query": f"count({selector_text})"})
        return bool(result["data"]["result"])
    now = int(time.time())
    result = call(LOKI, "/loki/api/v1/series", {"match[]": selector_text, "start": now - 3600, "end": now})
    return bool(result.get("data"))


def label_values(selector, label):
    if selector.kind == "prometheus":
        data = call(PROMETHEUS, f"/api/v1/label/{label}/values", {"match[]": render(selector.name, [])}, get=True)["data"]
    else:
        now = int(time.time())
        data = call(LOKI, f"/loki/api/v1/label/{label}/values", {"start": now - 3600, "end": now}, get=True).get("data") or []
    shown = ", ".join(data[:10]) + (" ..." if len(data) > 10 else "")
    return f"valores existentes de {label}: {shown}" if data else f"nenhuma série tem o label {label}"


def loki_matchers(text):
    return re.findall(r'(\w+)\s*(=~|!~|!=|=)\s*"((?:[^"\\]|\\.)*)"', text)


def diagnose(selector):
    if selector.kind == "prometheus":
        if not selector.name:
            return "nenhuma série bate com os matchers"
        if not has_series(f'{{__name__="{selector.name}"}}', "prometheus"):
            return f"a métrica {selector.name} não existe no Prometheus"
        matchers = [m for m in selector.matchers if m[0] != "__name__"]
        single = lambda m: render(selector.name, [m])
    else:
        matchers = loki_matchers(selector.text)
        single = lambda m: "{" + f"{m[0]}{m[1]}{json.dumps(m[2])}" + "}"
    culprits = []
    for matcher in matchers:
        if not has_series(single(matcher), selector.kind):
            culprits.append(f"o matcher {matcher[0]}{matcher[1]}{json.dumps(matcher[2], ensure_ascii=False)} não acha série ({label_values(selector, matcher[0])})")
    return "; ".join(culprits) or "cada matcher acha série sozinho, mas nenhuma série bate com todos juntos"


def relaxed(selector):
    label = selector.exemption.label
    kept = [m for m in selector.matchers if m[0] != label] + [(label, "=~", ".+")]
    return render(selector.name, kept)


def control_plane_copies():
    names = '__name__=~"(apiserver|etcd|workqueue|scheduler|apiextensions|aggregator)_.+"'
    problems = []
    if not has_series(f'{{job="apiserver",{names}}}', "prometheus"):
        problems.append("o job apiserver não coleta as métricas do control plane")
    if not has_series('kubelet_node_name{job="kubelet",metrics_path="/metrics"}', "prometheus"):
        problems.append("o job kubelet não coleta as métricas do próprio kubelet")
    if has_series(f'{{job="kubelet",{names}}}', "prometheus"):
        problems.append("o job kubelet guarda outra cópia das métricas do control plane; confira kubelet.serviceMonitor.metricRelabelings")
    return problems


def main():
    sys.stdout.reconfigure(encoding="utf-8", line_buffering=True)
    sys.stderr.reconfigure(encoding="utf-8")
    queries, problems = collect()
    registry = build_registry(queries, problems)
    selectors = list(registry.values())
    for selector in selectors:
        if selector.kind == "prometheus":
            selector.exemption = next((e for e in EXEMPTIONS if e.covers(selector)), None)

    started = time.time()
    deadline = started + WAIT_SECONDS
    pending = [s for s in selectors if s.exemption is None]
    while True:
        for selector in pending:
            selector.found = has_series(selector.text, selector.kind)
        pending = [s for s in pending if not s.found]
        copies = control_plane_copies()
        if not (pending or copies) or time.time() >= deadline:
            break
        time.sleep(POLL_SECONDS)
    waited = time.time() - started
    exempt = [s for s in selectors if s.exemption]
    for selector in exempt:
        selector.found = has_series(selector.text, selector.kind)

    failures = problems + copies
    for selector in selectors:
        if selector.exemption is None and not selector.found:
            failures.append(f"seletor sem série: {selector.text}\n" + origins(selector) + f"\n  diagnóstico: {diagnose(selector)}")
        elif selector.exemption and selector.exemption.label and not selector.found and not has_series(relaxed(selector), "prometheus"):
            failures.append(
                f"seletor em exceção, mas sem série mesmo sem o filtro de {selector.exemption.label}: {selector.text}\n"
                + origins(selector)
                + f"\n  diagnóstico: {diagnose(selector)}"
            )
    for exemption in EXEMPTIONS:
        covered = [s for s in exempt if s.exemption is exemption]
        if not covered:
            failures.append(f"exceção sem nenhum seletor no repositório, remova da lista: {exemption.describe()}")
        elif exemption.structural and all(s.found for s in covered):
            failures.append(
                f"exceção obsoleta, todos os seletores dela agora acham série, remova da lista: {exemption.describe()}\n"
                + "\n".join(f"  seletor: {s.text}" for s in covered)
            )

    prometheus_total = sum(1 for s in selectors if s.kind == "prometheus")
    print(f"{len(queries)} consultas, {prometheus_total} seletores distintos no Prometheus, {len(selectors) - prometheus_total} no Loki")
    print(f"{len(selectors) - len(exempt)} sem exceção, espera de {waited:.0f}s de no máximo {WAIT_SECONDS}s")
    for exemption in EXEMPTIONS:
        covered = [s for s in exempt if s.exemption is exemption]
        state = ", ".join(sorted({"com série" if s.found else "sem série" for s in covered})) or "nenhum seletor"
        print(f"exceção: {exemption.describe()} ({len(covered)} seletores, {state}): {exemption.reason}")

    if failures:
        print(f"\n{len(failures)} falhas:", file=sys.stderr)
        for failure in failures:
            print(f"- {failure}", file=sys.stderr)
        return 1
    print("todos os seletores acham série ou estão na lista de exceções")
    return 0


def origins(selector):
    shown = selector.origins[:5]
    lines = [f"  origem: {o}" for o in shown]
    if len(selector.origins) > len(shown):
        lines.append(f"  e mais {len(selector.origins) - len(shown)} origens")
    return "\n".join(lines)


if __name__ == "__main__":
    sys.exit(main())

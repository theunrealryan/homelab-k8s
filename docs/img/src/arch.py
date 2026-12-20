import os
from diagrams import Diagram, Cluster, Edge
from diagrams.onprem.vcs import Github
from diagrams.onprem.ci import GithubActions
from diagrams.onprem.container import Docker
from diagrams.onprem.iac import Terraform
from diagrams.onprem.network import Traefik
from diagrams.onprem.gitops import Argocd
from diagrams.onprem.monitoring import Prometheus, Grafana
from diagrams.onprem.logging import Loki
from diagrams.onprem.database import PostgreSQL
from diagrams.onprem.client import User
from diagrams.k8s.compute import Deployment, STS, Cronjob
from diagrams.k8s.others import CRD
from diagrams.generic.storage import Storage
from diagrams.generic.compute import Rack

OWN = os.environ.get("POSTGRES_OWN_IMAGE", "1") == "1"
OUT = os.environ.get("OUT_NAME", "arquitetura")
OUT_DIR = os.environ.get("OUT_DIR", "..")

G = {"fontsize": "26", "fontname": "Helvetica", "pad": "0.5", "nodesep": "0.55", "ranksep": "1.0", "dpi": "130", "labelloc": "t", "splines": "spline", "bgcolor": "white", "compound": "true"}
N = {"fontsize": "15", "fontname": "Helvetica"}
E = {"fontsize": "13", "fontname": "Helvetica"}

def cl(label, bg="#f7f9fc", color="#9aa7b8", fs="18"):
    return {"label": label, "bgcolor": bg, "pencolor": color, "fontsize": fs, "fontname": "Helvetica-Bold", "style": "rounded", "margin": "16"}

VERIFY = "#c0392b"
OFFSITE = "#6a3d9a"
GREEN = "#2a7a3b"

with Diagram("homelab-k8s: arquitetura", filename=os.path.join(OUT_DIR, OUT), show=False, direction="TB", graph_attr=G, node_attr=N, edge_attr=E, outformat="png"):
    user = User("curl / navegador\n*.localhost")
    tf = Terraform("Terraform")

    with Cluster("GitHub", graph_attr=cl("GitHub", "#f3f0ff", "#8b7bd8")):
        repo = Github("Repositório\nPR e main")
        with Cluster("Actions", graph_attr=cl("Actions", "#ffffff", "#b8aee8", "15")):
            ci = GithubActions("ci: testes, e2e, image,\nsbom, attest, admission-policy")
            boot = GithubActions("bootstrap\nfrom-scratch")
            rescan = GithubActions("rescan\nTrivy semanal")
            codeql = GithubActions("CodeQL\nsetup padrão")

    with Cluster("Registro de imagens", graph_attr=cl("Registro de imagens", "#f5f5f5", "#aaaaaa", "16")):
        if OWN:
            ghcr = Docker("GHCR\ntasks-api e postgres")
        else:
            ghcr = Docker("GHCR\ntasks-api")
            hub = PostgreSQL("Docker Hub\npostgres:18.7 oficial")

    with Cluster("Cluster k3d: 1 server + 2 agents (notebook i5-11320H, 32 GB de RAM)", graph_attr=cl("Cluster k3d: 1 server + 2 agents (notebook i5-11320H, 32 GB de RAM)", "#eef6ff", "#5b8fd1", "20")):
        with Cluster("kube-system", graph_attr=cl("kube-system", "#ffffff", "#9cb8dc")):
            traefik = Traefik("Traefik\nIngress + TLS")
        with Cluster("cert-manager", graph_attr=cl("cert-manager", "#ffffff", "#9cb8dc")):
            ca = CRD("CA local\nClusterIssuer")
        with Cluster("cosign-system", graph_attr=cl("cosign-system", "#ffffff", "#9cb8dc")):
            pc = Deployment("policy-controller\nSigstore: admissão")
        with Cluster("argocd", graph_attr=cl("argocd", "#ffffff", "#9cb8dc")):
            argo = Argocd("Argo CD\nsó prod, sync manual")

        with Cluster("tasks-dev", graph_attr=cl("tasks-dev", "#f1fbf3", "#6bb57f")):
            dapi = Deployment("API Flask/gunicorn\n1 réplica")
            dpg = STS("Postgres\nStatefulSet")
            dbk = Cronjob("Backup diário\nrestore verificado")
        with Cluster("tasks-prod", graph_attr=cl("tasks-prod", "#fff6ec", "#e0a05a")):
            papi = Deployment("API Flask/gunicorn\nHPA 2 a 4")
            ppg = STS("Postgres\nStatefulSet")
            pbk = Cronjob("Backup diário\nrestore verificado")

        with Cluster("monitoring", graph_attr=cl("monitoring", "#fdf2f6", "#d17a9b")):
            prom = Prometheus("Prometheus\nSLOs burn rate")
            am = STS("Alertmanager\nStatefulSet")
            graf = Grafana("Grafana")
            loki = Loki("Loki")
            alloy = Deployment("Alloy\nlogs dos pods")

    with Cluster("Fora do cluster, no host", graph_attr=cl("Fora do cluster, no host", "#fafafa", "#999999")):
        offs = Rack("offsite-backup.sh\ndocker cp + age")
        age = Storage("Pasta sincronizada\ncom a nuvem")

    user >> Edge(label="HTTPS :8443 / HTTP :8080", color="#333") >> traefik
    traefik >> Edge(label="tasks.dev.localhost") >> dapi
    traefik >> Edge(label="tasks.localhost") >> papi
    traefik >> Edge(label="grafana.localhost") >> graf
    ca >> Edge(style="dashed", label="certificado TLS") >> traefik
    dapi >> dpg
    papi >> ppg
    dbk >> Edge(style="dashed") >> dpg
    pbk >> Edge(style="dashed") >> ppg

    if not OWN:
        ghcr >> Edge(style="invis") >> hub
    repo >> Edge(label="push / PR") >> ci
    ci >> Edge(style="invis") >> codeql
    ci >> Edge(style="invis") >> boot
    ci >> Edge(style="invis") >> rescan
    ci >> Edge(label="imagem, SBOM,\natestado SLSA") >> ghcr
    ghcr >> Edge(style="dashed", label="pull tag@digest") >> dapi
    ghcr >> Edge(style="dashed", label="pull tag@digest") >> papi
    if OWN:
        ghcr >> Edge(style="dashed", label="pull tag@digest") >> dpg
        ghcr >> Edge(style="dashed", label="pull tag@digest") >> ppg
    else:
        hub >> Edge(style="dashed", label="pull (digest 64c8b0d…)") >> dpg
        hub >> Edge(style="dashed", label="pull (digest 64c8b0d…)") >> ppg

    repo >> Edge(label="lê a main", color=GREEN) >> argo
    argo >> Edge(label="sync manual\nde overlays/prod", color=GREEN, lhead="cluster_tasks-prod") >> papi
    pc >> Edge(label="verifica atestado SLSA", color=VERIFY, style="bold", lhead="cluster_tasks-prod") >> papi
    if OWN:
        pc >> Edge(label="verifica atestado SLSA", color=VERIFY, style="bold") >> ppg
    else:
        pc >> Edge(label="só digest fixado", color=VERIFY, style="dashed") >> ppg

    tf >> Edge(style="dashed", color="#555", label="instala via Helm: Argo CD, cert-manager,\npolicy-controller, monitoring") >> argo

    prom >> Edge(label="scrape :9100") >> dapi
    prom >> Edge(label="scrape :9100") >> papi
    prom >> Edge(label="scrape (PodMonitor)") >> traefik
    prom >> Edge(label="alertas") >> am
    graf >> Edge(label="consulta") >> prom
    graf >> Edge(label="consulta") >> loki
    alloy >> Edge(label="push de logs") >> loki

    dbk >> Edge(color=OFFSITE, style="dashed") >> offs
    pbk >> Edge(color=OFFSITE, style="dashed") >> offs
    offs >> Edge(label="cifra com age:\ndumps + state do Terraform", color=OFFSITE, style="bold") >> age

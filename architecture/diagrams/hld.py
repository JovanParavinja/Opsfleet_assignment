"""High-Level Diagram (HLD): Innovate Inc. production on AWS. Renders hld.png."""

from diagrams import Diagram
from diagrams.aws.compute import ECR
from diagrams.aws.database import RDS, AuroraInstance
from diagrams.aws.devtools import Codebuild
from diagrams.aws.management import AmazonManagedGrafana, AmazonManagedPrometheus, Cloudwatch
from diagrams.aws.network import ALB, CloudFront, Route53
from diagrams.aws.security import KMS, WAF, Guardduty, SecretsManager, SecurityHub
from diagrams.aws.storage import S3
from diagrams.k8s.compute import Pod
from diagrams.onprem.ci import GithubActions
from diagrams.onprem.client import Users
from diagrams.onprem.gitops import ArgoCD
from diagrams.onprem.vcs import Github

from theme import diagram_attrs, edge, group, invisible_group, node


# Layout helper: an invisible edge. With rankdir=LR every rank is a column.
def right_of(a, b, weight="1"):
    """Put b one column to the right of a."""
    a >> edge(style="invis", weight=weight) >> b


def dashed(label="", **attrs):
    """Everything that is not a user request: delivery, secrets, telemetry, findings."""
    return edge(label, style="dashed", **attrs)


MAIN = {"weight": "10"}  # keeps the user request path on one straight line

with Diagram(
    filename="hld",
    direction="LR",
    outformat="png",
    show=False,
    **diagram_attrs(
        "Innovate Inc. on AWS: High-Level Architecture",
        "Production, Phase 1 · solid arrows: user requests · dashed arrows: failover, delivery, secrets, telemetry, findings",
        ranksep="0.25",
        nodesep="0.35",
    ),
):
    users = node(Users, "Users", "web browser")

    with group("account", "Audit account", "Security Tooling"):
        guardduty = node(Guardduty, "GuardDuty", "threat detection")
        hub = node(SecurityHub, "Security Hub", "org-wide findings")

    with group("group", "AWS global edge"):
        r53 = node(Route53, "Route 53", "public zone", "(Shared Services)")
        cf = node(CloudFront, "CloudFront", "prod distribution")
        waf = node(WAF, "AWS WAF", "+ Shield Standard")

    with group("account", "Prod account", "Workloads OU"):
        with group("region", "us-east-1"):
            # Regional services outside the VPC, kept together as one block above it
            with invisible_group():
                s3 = node(S3, "S3 bucket", "React SPA · OAC")
                with group("group", "Secrets and keys") as keys:
                    secrets = node(SecretsManager, "Secrets Manager", "via External Secrets")
                    kms = node(KMS, "AWS KMS", "customer-managed", "keys")
                with group("group", "Observability") as obs:
                    amp = node(AmazonManagedPrometheus, "Prometheus", "managed · metrics")
                    cw = node(Cloudwatch, "CloudWatch", "logs · alarms")
                    amg = node(AmazonManagedGrafana, "Grafana", "managed · SLOs")

            with group("vpc", "VPC 10.30.0.0/16", "3 AZs"):
                with group("private", "Private-app subnets"):
                    alb = node(ALB, "Internal ALB", "CloudFront only")
                    runner = node(Codebuild, "CodeBuild runner", "GitHub Actions jobs")
                    # DaemonSets (Fluent Bit, ADOT collector) run on every node, so they are named
                    # on the cluster, not inside one node group.
                    with group("eks", "EKS prod cluster", "DaemonSets on every node:\nFluent Bit · ADOT collector") as eks:
                        with group("nodes", "Karpenter nodes", "Graviton + x86\nSpot + on-demand"):
                            api = node(Pod, "Flask API pods", "Deployment · HPA (CPU)")
                        # Same list as the system node pool row in README section 3
                        with group("nodes", "System node group", "managed\nGraviton · on-demand"):
                            argo = node(ArgoCD, "Argo CD", "GitOps sync")
                            addons = node(
                                Pod,
                                "Cluster add-ons",
                                "Karpenter · CoreDNS",
                                "LB Controller · Kyverno",
                                "External Secrets",
                                "metrics-server",
                            )

                with group("private", "Private-data subnets"):
                    proxy = node(RDS, "RDS Proxy", "pooling · IAM auth")
                    with group("group", "Aurora PostgreSQL", "Serverless v2"):
                        writer = node(AuroraInstance, "Writer", "AZ a")
                        reader = node(AuroraInstance, "Reader", "AZ b")

    with group("external", "GitHub"):
        gitops = node(Github, "GitOps repo", "desired state")
        gha = node(GithubActions, "GitHub Actions", "test · scan", "build · sign")

    with group("account", "Shared Services", "account", labelloc="b"):
        ecr = node(ECR, "Amazon ECR", "signed images", "pulled by the nodes")

    # User request path
    # Route 53, CloudFront and WAF share one column (flat edges: tail is placed below head)
    users >> edge("HTTPS", **MAIN) >> cf
    users >> edge("DNS") >> r53
    cf - edge("alias", minlen="0", reverse=True) - r53
    waf - edge(style="dotted", minlen="0") - cf
    cf >> edge("SPA") >> s3
    cf >> edge("/api/*\nVPC origin", **MAIN) >> alb
    alb >> edge("pod IPs", **MAIN) >> api
    api >> edge("SQL/TLS", **MAIN) >> proxy
    proxy >> edge(**MAIN) >> writer
    # Phase 1: the reader is only a failover target (read/write split comes in Phase 2)
    proxy >> dashed("failover\ntarget", tailport="icon:e", headport="icon:w") >> reader

    # Delivery: CI pushes images and Git commits; Argo CD pulls (CI never reaches the cluster)
    gitops - dashed("update tag (PR)", reverse=True, minlen="0") - gha
    gha >> dashed("push image", minlen="2", weight="4", floating=True) >> ecr
    ecr >> dashed(lhead=eks.name, constraint="false") >> addons
    gitops - dashed("pull", reverse=True) - argo
    runner >> dashed("terraform\napply", lhead=eks.name) >> argo

    # Supporting services
    api >> dashed(ltail=eks.name, lhead=keys.name, minlen="0") >> secrets
    api >> dashed("telemetry", ltail=eks.name, lhead=obs.name) >> amp
    amp - dashed("queries", reverse=True) - amg
    guardduty >> dashed("findings") >> hub

    # Layout only
    right_of(s3, secrets, weight="5")
    right_of(s3, kms)
    right_of(secrets, amp, weight="5")
    right_of(kms, cw)
    right_of(users, gha, weight="3")
    right_of(cf, runner)
    # Same column, first node below the second (flat edges: tail is placed below head)
    for low, high in ((addons, argo), (reader, writer)):
        low >> edge(style="invis", minlen="0") >> high

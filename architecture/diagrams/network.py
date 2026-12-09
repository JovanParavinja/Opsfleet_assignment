"""Production network (network.png): prod VPC across 3 AZs and 3 subnet tiers, with
CloudFront in front, a NAT gateway per AZ, the VPC endpoints and the staff Client VPN."""

from diagrams import Diagram, Node
from diagrams.aws.compute import EC2Instances
from diagrams.aws.database import RDS, AuroraInstance
from diagrams.aws.general import InternetAlt1
from diagrams.aws.network import ALB, ClientVpn, CloudFront, Endpoint, InternetGateway, NATGateway
from diagrams.aws.security import WAF
from diagrams.onprem.client import User, Users

from theme import diagram_attrs, group, node
from theme import edge as theme_edge

AZS = ("a", "b", "c")


def edge(label="", **attrs):
    """Top-down diagram: edges attach to whole nodes, not to the icon."""
    return theme_edge(label, ports=False, **attrs)


def flat(left, right):
    """Invisible same-rank edge: keeps `left` to the left of `right`."""
    left >> edge(style="invis", minlen="0") >> right


def below(top, bottom, weight="1"):
    """Invisible edge: puts `bottom` one rank under `top`."""
    top >> edge(style="invis", weight=weight) >> bottom


with Diagram(
    filename="network",
    direction="TB",
    outformat="png",
    show=False,
    **diagram_attrs(
        "Innovate Inc. on AWS: Production Network",
        "Prod VPC in us-east-1 · 3 Availability Zones × 3 subnet tiers · "
        "CloudFront is the only public entry for user traffic",
        ranksep="0.45",
        nodesep="0.45",
        # The final whole-graph crossing pass ignores the in-cluster row order set below.
        remincross="false",
    ),
):
    users = node(Users, "Users", "web browser")
    internet = node(InternetAlt1, "Internet", "third-party APIs")
    staff = node(User, "Staff", "engineers")

    with group("group", "AWS global edge", labeljust="r"):
        cf = node(CloudFront, "CloudFront", "prod distribution")
        waf = node(WAF, "AWS WAF", "+ Shield Standard")

    with group("account", "Prod account"):
        with group("region", "us-east-1"):
            with group("vpc", "VPC 10.30.0.0/16", "3 AZs · Flow Logs to Log Archive account"):
                igw = node(InternetGateway, "Internet gateway")

                with group("public", "Public subnets", "/24 per AZ · NAT gateways only"):
                    # Empty space under the tier title, so the NAT-to-IGW edges never cross it
                    title_space = Node("", shape="plaintext", width="2.3", height="0.2", fixedsize="true")
                    nats = [node(NATGateway, "NAT gateway", f"AZ {az}") for az in AZS]

                with group("private", "Private-app subnets", "/18 per AZ · outbound only, via NAT"):
                    vpn = node(ClientVpn, "Client VPN", "staff access", "to the private EKS API")
                    alb = node(ALB, "Internal ALB", "targets: pod IPs", "SG: CloudFront only")
                    # Titles at the bottom where no edge leaves the box
                    with group(
                        "eks",
                        "EKS prod cluster",
                        "private API (Client VPN)\ncontrol-plane ENIs: own small subnets, no internet route",
                        labelloc="b",
                    ) as eks:
                        workers = [node(EC2Instances, "Nodes + pods", f"AZ {az}") for az in AZS]
                    vpce = node(
                        Endpoint,
                        "VPC endpoints",
                        "interface: ECR api · ECR dkr · STS",
                        "Secrets Manager · KMS",
                        "CloudWatch Logs · SSM · EKS Auth",
                        "gateway: S3",
                    )

                with group("private", "Private-data subnets", "/24 per AZ · no internet route · NACLs", labelloc="b"):
                    proxy = node(RDS, "RDS Proxy", "pooling · IAM auth")
                    with group("group", "Aurora PostgreSQL", "storage: 6 copies across 3 AZs") as aurora:
                        writer = node(AuroraInstance, "Writer", "AZ a")
                        reader = node(AuroraInstance, "Reader", "AZ b")

    # Ingress: the request path
    users >> edge("HTTPS") >> cf
    cf - edge(style="dotted", minlen="0") - waf
    cf >> edge("/api/*\nVPC origin") >> alb
    workers[2] - edge(minlen="0", reverse=True) - alb
    workers[1] >> edge("SQL / TLS\nSG for pods", ltail=eks.name) >> proxy
    proxy >> edge(lhead=aurora.name) >> writer

    # Egress: each AZ leaves through its own NAT gateway (arrows point up, to the internet)
    for nat, worker in zip(nats, workers):
        nat - edge("egress" if worker is workers[0] else "", reverse=True, weight="8") - worker
    for nat in nats:
        igw - edge(reverse=True) - nat
    internet - edge(reverse=True) - igw

    # Private path to AWS APIs
    vpce - edge(minlen="0", reverse=True) - workers[0]

    # Staff: the other internet-facing endpoint (Client VPN, associated with the private-app subnets)
    # Same row, Staff to the right of the endpoint (flat edge: tail left of head, arrow reversed)
    vpn - edge("VPN (TLS)\nSSO sign-in", minlen="0", reverse=True) - staff

    # Layout only: keep each row in AZ order
    below(cf, igw)
    rows = [(users, internet), (title_space, nats[0]), (nats[0], nats[1]), (nats[1], nats[2]), (workers[0], workers[1]),
            (workers[1], workers[2]), (writer, reader), (alb, vpn)]
    for left, right in rows:
        flat(left, right)

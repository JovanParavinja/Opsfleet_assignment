"""Disaster recovery (dr.png): CloudFront is the only public entry for user traffic and picks
the API origin Region; Phase 1 is Multi-AZ in us-east-1, an idle standby VPC origin (internal
ALB) in us-west-2 and locked backup copies in us-west-2; Phase 2+ adds an Aurora Global
Database secondary and a pilot-light EKS cluster in us-west-2."""

from diagrams import Diagram, Node
from diagrams.aws.compute import EKS
from diagrams.aws.database import Aurora
from diagrams.aws.network import ALB, CloudFront, Route53
from diagrams.aws.storage import Backup
from diagrams.onprem.client import Users

from theme import EDGE, FONT, GROUPS, INK, PHASE2_FILL, diagram_attrs, group, node, note
from theme import edge as theme_edge


def edge(label="", **attrs):
    """Top-down diagram: edges attach to whole nodes, not to the icon."""
    return theme_edge(label, ports=False, **attrs)


def later(label="", **attrs):
    """Phase 2+ or failover-only flow."""
    return edge(label, style="dashed", **attrs)


STRAIGHT = {"weight": "8"}  # keeps each Region's chain on one vertical line


def flat(left, right):
    """Invisible same-rank edge: keeps `left` to the left of `right`."""
    left >> edge(style="invis", minlen="0") >> right


def legend():
    """Key for the phase styling (drawn as an HTML table: swatches + text)."""
    vpc_pen = GROUPS["vpc_phase2"][0]
    rows = [
        '<tr><td colspan="2" align="left"><b>Legend</b></td></tr>',
        f'<tr><td width="46" height="22" border="1" style="rounded" color="{EDGE}"> </td>'
        '<td align="left">Phase 1, live at launch</td></tr>',
        f'<tr><td width="46" height="22" border="1" style="dashed" color="{vpc_pen}" bgcolor="{PHASE2_FILL}"> </td>'
        '<td align="left">Phase 2+ (tinted)</td></tr>',
        f'<tr><td><font color="{EDGE}">———</font></td><td align="left">live traffic and data flows</td></tr>',
        f'<tr><td><font color="{EDGE}">– – –</font></td><td align="left">Phase 2+ or only on failover</td></tr>',
    ]
    label = '<<table border="0" cellborder="0" cellspacing="4" cellpadding="2">' + "".join(rows) + "</table>>"
    return Node(
        label,
        shape="box",
        style="rounded",
        color="#AAB7B8",
        fontname=FONT,
        fontsize="15",
        fontcolor=INK,
        margin="0.12,0.08",
        width="0",
        height="0",
        fixedsize="false",
    )


with Diagram(
    filename="dr",
    direction="TB",
    outformat="png",
    show=False,
    **diagram_attrs(
        "Innovate Inc. on AWS: Disaster Recovery",
        "CloudFront is the only public entry for user traffic and picks the API Region\n"
        "Phase 1: Multi-AZ in us-east-1 · standby origin + locked backups in us-west-2",
        ranksep="0.5",
        nodesep="0.6",
        remincross="false",
        newrank="true",
    ),
):
    key = legend()
    users = node(Users, "Users", "web browser")
    r53 = node(Route53, "Route 53", "alias to CloudFront", "unchanged on failover")
    arc = note("ARC Region switch / runbook", ["failover orchestration"], bullets=False)

    # Title bottom-right: the alias edge enters top-left and the ARC edge top-right
    with group("group", "AWS global edge", labelloc="b", labeljust="r"):
        cf = node(CloudFront, "CloudFront", "prod distribution", "+ AWS WAF")
        flag = note("CloudFront Function", ["+ KeyValueStore flag", "selects the API origin"], bullets=False)

    with group("account", "Prod account"):
        with group("region", "us-east-1 · primary", "Phase 1: AZ-level HA"):
            with group("vpc", "VPC 10.30.0.0/16", "3 AZs"):
                alb_primary = node(ALB, "Internal ALB", "VPC origin (active)")
                eks_primary = node(EKS, "EKS prod cluster", "active · nodes in 3 AZs")
                db_primary = node(
                    Aurora, "Aurora PostgreSQL", "writer + reader in 2 AZs", "PITR 35 days", "(Global DB primary from Phase 2)"
                )
            vault_primary = node(Backup, "AWS Backup daily copies", "prod vault")

        # Titles at the bottom: the failover edge enters from the top. The VPC and its idle
        # ALB (the standby VPC origin) exist from Phase 1; only the tinted group is Phase 2+.
        with group("region", "us-west-2 · DR", "Phase 1: standby origin", labelloc="b"):
            # CloudFront VPC origins need an internet gateway on the VPC; NAT and endpoints wait
            # for Phase 2 (or are added first by the recovery Terraform).
            with group("vpc", "VPC 10.40.0.0/16", "same Terraform\ninternet gateway · no NAT yet", labelloc="b"):
                alb_dr = node(ALB, "Internal ALB", "VPC origin (standby)", "idle until failover")
                with group("vpc_phase2", "Phase 2+", labelloc="b"):
                    eks_dr = node(EKS, "EKS pilot light", "minimal nodes", "scales up on failover")
                    db_dr = node(Aurora, "Aurora Global DB", "secondary · read-only", "promoted on failover")

    with group("account", "Backup account", "Security OU", labelloc="b"):
        with group("region", "us-west-2", labelloc="t", labeljust="r"):
            vault_locked = node(Backup, "Locked backup vault", "Vault Lock, compliance mode", "Phase 1 restore source")

    # Traffic: DNS never changes; CloudFront picks the origin Region from the flag
    users >> edge("DNS") >> r53
    r53 >> edge("alias") >> cf
    cf - edge(style="dotted", minlen="0") - flag
    arc >> later("flips flag") >> flag
    cf >> edge("VPC origin\nactive") >> alb_primary
    cf >> later("VPC origin\non failover") >> alb_dr
    alb_primary >> edge(**STRAIGHT) >> eks_primary
    alb_dr >> later(**STRAIGHT) >> eks_dr
    eks_primary >> edge("SQL via\nRDS Proxy", **STRAIGHT) >> db_primary
    eks_dr >> later("after\npromotion", **STRAIGHT) >> db_dr

    # Data protection
    db_primary >> later("Global Database replication\nRPO typically ~1 s", minlen="0") >> db_dr
    db_primary >> edge("daily backup", **STRAIGHT) >> vault_primary
    vault_primary >> edge("daily copy\ncross-Region + cross-account") >> vault_locked

    # Layout only: legend left of Users, ARC right of Route 53, primary Region on the left
    flat(key, users)
    flat(r53, arc)
    flat(alb_primary, alb_dr)
    flat(eks_primary, eks_dr)

"""AWS account structure: Organizations, OUs, accounts, SCPs and SSO. Renders accounts.png."""

from diagrams import Diagram
from diagrams.aws.management import ControlTower, Organizations, OrganizationsAccount
from diagrams.aws.security import SingleSignOn

from theme import diagram_attrs, edge, group, node, note

SCPS = [
    "deny leaving the organization",
    "deny disabling CloudTrail, Config, GuardDuty, Security Hub",
    "region allow-list: us-east-1, us-west-2 (+ global)",
    "deny root user actions",
    "require IMDSv2 on EC2",
    "deny turning off EBS encryption by default",
    "deny unencrypted RDS / Aurora storage",
    "require SSE-KMS where customer-managed keys are needed",
]


with Diagram(
    filename="accounts",
    direction="TB",
    outformat="png",
    show=False,
    **diagram_attrs(
        "Innovate Inc. on AWS: Account Structure",
        "AWS Organizations + Control Tower landing zone · 8 accounts · "
        "SSO for people · two break-glass IAM users (management account, hardware MFA)",
        ranksep="0.6",
        nodesep="0.3",
    ),
):
    with group("cloud", "AWS Organization", "consolidated billing · one bill, per-account cost visibility") as org:
        with group("account", "Management account", "no workloads"):
            ct = node(ControlTower, "Control Tower", "landing zone · guardrails")
            orgs = node(Organizations, "Organizations", "OUs · SCPs · billing")
            sso = node(SingleSignOn, "IAM Identity Center", "SSO + MFA into every account", "permission sets")
            root_mgmt = note("Also here", ["centralized root access management", "AWS Budgets · Cost Anomaly Detection"])

        scps = note("SCP guardrails (attached to OUs)", SCPS)

        with group("ou", "Security OU") as sec_ou:
            log_archive = node(OrganizationsAccount, "Log Archive", "org CloudTrail · Config", "VPC Flow Logs", "S3 Object Lock")
            audit = node(OrganizationsAccount, "Audit", "(Security Tooling)", "GuardDuty · Security Hub", "Inspector · Access Analyzer")
            backup = node(OrganizationsAccount, "Backup", "AWS Backup vault", "Vault Lock", "cross-account copies")

        with group("ou", "Infrastructure OU") as infra_ou:
            shared = node(OrganizationsAccount, "Shared Services", "ECR registry", "Route 53 public zones", "GitHub OIDC roles")

        with group("ou", "Workloads OU") as work_ou:
            dev = node(OrganizationsAccount, "Dev", "VPC 10.10.0.0/16", "EKS + Aurora", "Spot only")
            staging = node(OrganizationsAccount, "Staging", "VPC 10.20.0.0/16", "EKS + Aurora", "Spot only")
            prod = node(OrganizationsAccount, "Prod", "VPC 10.30.0.0/16", "EKS + Aurora", "DR: us-west-2")

    # Organization tree: the management account owns the OUs
    orgs >> edge(lhead=sec_ou.name) >> audit
    orgs >> edge(lhead=infra_ou.name) >> shared
    orgs >> edge(lhead=work_ou.name) >> staging

    # Left-to-right order inside each row (same-rank edges: tail is placed left of head)
    row_order = [(ct, orgs), (orgs, sso), (sso, root_mgmt)]
    row_order += [(log_archive, audit), (audit, backup), (backup, shared), (shared, dev), (dev, staging), (staging, prod)]
    for a, b in row_order:
        a >> edge(style="invis", minlen="0") >> b

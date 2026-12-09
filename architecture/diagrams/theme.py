"""Shared look and feel for the architecture diagrams.

Group colours follow the AWS Architecture Icons guidelines (account, region, VPC,
subnet, AZ ...). Every diagram imports from here so the set looks consistent.
"""

import os
from html import escape

import diagrams
from diagrams import Cluster, Edge, Node

FONT = "Liberation Sans"
INK = "#232F3E"
MUTED = "#545B64"
EDGE = "#545B64"

# Text sizes in points. The PNGs are often shown scaled down (GitHub fits them to the page
# width), so the smaller grey text is kept large enough to stay readable at about 0.5x.
SUB = "15"  # muted lines under a node title
GROUP_SUB = "14"  # muted lines under a group title
EDGE_TEXT = "14"  # edge labels

# Later phases (DR standby etc.) are drawn dashed on a light tint.
PHASE2_FILL = "#EEF0F5"

# kind -> (border colour, fill colour, border style)
GROUPS = {
    "cloud": ("#232F3E", "#FFFFFF", "rounded"),
    "account": ("#E7157B", "#FFFFFF", "rounded"),
    "region": ("#00A4A6", "#FFFFFF", "dashed,rounded"),
    "vpc": ("#8C4FFF", "#FFFFFF", "rounded"),
    "public": ("#7AA116", "#F2F6E8", "rounded"),
    "private": ("#00A4A6", "#E6F6F7", "rounded"),
    "az": ("#147EBA", "#FFFFFF", "dashed,rounded"),
    "eks": ("#ED7100", "#FFFFFF", "rounded"),
    "nodes": ("#ED7100", "#FDF3EA", "dashed,rounded"),
    "group": ("#7D8998", "#FFFFFF", "dashed,rounded"),
    "external": ("#7D8998", "#F4F5F6", "rounded"),
    "ou": ("#7D8998", "#F4F5F6", "rounded"),
    # Phase 2+ variants: dashed border on the shared tint
    "region_phase2": ("#00A4A6", PHASE2_FILL, "dashed,rounded"),
    "vpc_phase2": ("#8C4FFF", PHASE2_FILL, "dashed,rounded"),
}


ICON = 72  # icon edge length in points (72 pt = 1 inch)
PORT = "icon"  # edges attach to the icon cell, not to the whole icon + text block


def icon_path(cls):
    """Absolute path of the PNG icon that a diagrams node class ships with."""
    package_root = os.path.dirname(os.path.dirname(os.path.abspath(diagrams.__file__)))
    return os.path.join(package_root, cls._icon_dir, cls._icon)


def node(cls, title, *lines, icon=ICON, **attrs):
    """An icon node: the icon with a bold title and smaller muted lines below it.

    The node is drawn as an HTML table (icon cell + text rows) instead of the
    diagrams default (a fixed-size image node whose label overflows it). Graphviz
    then reserves room for the text, so labels never overlap neighbours or cluster
    borders, and nodes stay compact.
    """
    rows = [
        f'<tr><td port="{PORT}" fixedsize="true" width="{icon}" height="{icon}">'
        f'<img src="{icon_path(cls)}" scale="true"/></td></tr>',
        f'<tr><td cellpadding="2"><b>{escape(title)}</b></td></tr>',
    ]
    rows += [f'<tr><td><font point-size="{SUB}" color="{MUTED}">{escape(line)}</font></td></tr>' for line in lines]
    label = '<<table border="0" cellborder="0" cellspacing="0" cellpadding="0">' + "".join(rows) + "</table>>"
    attrs.update(shape="plaintext", image="", width="0", height="0", margin="0.04", fixedsize="false")
    return cls(label, **attrs)


_cluster_ids = iter(range(10_000))


def group(kind, title, subtitle="", **attrs):
    """A styled cluster with a bold title and optional muted subtitle ("\\n" = new line).

    Graphviz names clusters after their label, so a unique internal name is used and
    the visible label is set separately. In LR layouts a wide cluster label widens
    the gap between columns, so keep subtitles short and split them over lines.
    """
    pen, fill, style = GROUPS[kind]
    label = f'<<b>{escape(title)}</b><br align="left"/>'
    for line in subtitle.split("\n") if subtitle else []:
        label += f'<font point-size="{GROUP_SUB}" color="{MUTED}">{escape(line)}</font><br align="left"/>'
    label += ">"
    graph_attr = {
        "label": label,
        "pencolor": pen,
        "bgcolor": fill,
        "style": style,
        "penwidth": "2" if kind in ("account", "vpc", "vpc_phase2", "eks") else "1.5",
        "fontname": FONT,
        "fontsize": "13" if kind in ("nodes", "group") else "15",
        "fontcolor": INK,
        "labeljust": "l",
        "margin": "10",
    }
    graph_attr.update(attrs)
    return Cluster(f"g{next(_cluster_ids)}", graph_attr=graph_attr)


def invisible_group():
    """An undrawn cluster: only keeps its members together as one block in the layout."""
    return Cluster(f"g{next(_cluster_ids)}", graph_attr={"label": "", "style": "invis", "margin": "0"})


def edge(label="", ports=True, floating=False, **attrs):
    """An edge with readable label text. Use `style="dashed"` for control/async flows.

    Labels get a white backing box ("\\n" = new line) so that cluster borders or
    other edges running underneath never strike through the text.

    By default edges attach to the icon (best for left-to-right diagrams). With
    ports=False they attach to the whole node, which suits top-down diagrams: the
    edge then runs from under one node's text to the top of the next icon.

    floating=True places the label after layout (an xlabel) instead of reserving a
    slot for it. Use it when dot would park the label on a cluster border.
    """
    # No ports on compound edges (they crash dot 2.42) or on same-column (minlen=0) edges.
    if ports and not ({"lhead", "ltail"} & attrs.keys()) and attrs.get("minlen") != "0":
        attrs.setdefault("tailport", PORT)
        attrs.setdefault("headport", PORT)
    attrs.setdefault("color", EDGE)
    attrs.setdefault("fontcolor", INK)
    attrs.setdefault("fontname", FONT)
    attrs.setdefault("fontsize", EDGE_TEXT)
    attrs.setdefault("penwidth", "1.4")
    if label:
        text = "<br/>".join(escape(line) for line in label.split("\n"))
        attrs["xlabel" if floating else "label"] = (
            '<<table border="0" cellborder="0" cellspacing="0" cellpadding="1" bgcolor="white">'
            f"<tr><td>{text}</td></tr></table>>"
        )
    return Edge(**attrs)


def diagram_attrs(title, subtitle="", **graph_overrides):
    """graph/node/edge attributes shared by every diagram (pass as **kwargs to Diagram).

    The subtitle may span several lines ("\\n" = new line).
    """
    label = f"<<b>{escape(title)}</b>"
    for line in subtitle.split("\n") if subtitle else []:
        label += f'<br/><font point-size="16" color="{MUTED}">{escape(line)}</font>'
    label += "<br/> >"
    graph_attr = {
        "label": label,
        "labelloc": "t",
        "fontname": FONT,
        "fontsize": "24",
        "fontcolor": INK,
        "pad": "0.4",
        "nodesep": "0.5",
        "ranksep": "0.9",
        "bgcolor": "white",
        "dpi": "96",
        "compound": "true",
        "splines": "spline",
    }
    graph_attr.update(graph_overrides)
    node_attr = {"fontname": FONT, "fontsize": "16", "fontcolor": INK}
    edge_attr = {"fontname": FONT, "fontsize": EDGE_TEXT, "color": EDGE}
    return {"graph_attr": graph_attr, "node_attr": node_attr, "edge_attr": edge_attr}


def note(title, lines=(), bullets=True, **attrs):
    """A plain text box (no icon) for policies, remarks and mechanisms without an icon."""
    rows = f'<tr><td align="left"><b>{escape(title)}</b></td></tr>' if title else ""
    mark = "• " if bullets else ""
    rows += "".join(
        f'<tr><td align="left"><font color="{MUTED}">{mark}{escape(line)}</font></td></tr>' for line in lines
    )
    label = f'<<table border="0" cellborder="0" cellspacing="0" cellpadding="2">{rows}</table>>'
    style = dict(
        shape="note",
        style="filled",
        fillcolor="#FFF8E5",
        color="#D9A400",
        fontname=FONT,
        fontsize="15",
        fontcolor=INK,
        margin="0.15,0.1",
        width="0",
        height="0",
        fixedsize="false",
    )
    style.update(attrs)
    return Node(label, **style)

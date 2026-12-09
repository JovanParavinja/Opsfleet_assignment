# Architecture diagrams

Diagrams as code with [diagrams](https://diagrams.mingrammer.com/) (official AWS icons): edit `hld.py`, `accounts.py`, `network.py` or `dr.py` (shared style in `theme.py`).
Run `./render.sh` to re-render every PNG next to its source, or `./render.sh hld dr` for some of them.
Rendering runs in Docker (Graphviz plus the pinned `requirements.txt`), so Docker is the only local requirement. It works on Linux, macOS and Git Bash on Windows.

#!/usr/bin/env python3
"""Print a tenant guide's site.yml and flows as one JSON document, for tools/record.cjs (CHW-113).

python docs-sites/tools/flows_json.py docs-sites/<tenant> > flows.json
"""

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from build import load_flows, load_yaml  # noqa: E402

site_dir = Path(sys.argv[1]).resolve()
site = load_yaml(site_dir / "site.yml")
flows = load_flows(site_dir, site["roles"])
# ASCII escapes: the Windows console encoding cannot hold every character of the guide.
json.dump({"site_dir": str(site_dir), "site": site, "flows": flows}, sys.stdout)

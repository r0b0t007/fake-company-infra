#!/usr/bin/env python3
"""Build a tenant's user guide as a static site (CHW-113).

    python docs-sites/build.py docs-sites/<tenant> <out_dir> [--allow-missing-media]

The theme (docs-sites/theme) is generic; each tenant folder holds its brand and its pages:

    <tenant>/site.yml          brand (name, product name, colours, logos, contacts), home page, roles
    <tenant>/flows/NN-*.yml    one page per flow: who, org chart (mermaid), video, steps, checks
    <tenant>/assets/           logos and other static files, copied as they are
    <tenant>/media/            screenshots and videos written by scripts/docs-record.sh (not in git)

Needs Python 3.10+ with jinja2 and PyYAML. Every screenshot and video a page names must exist in
media/, unless --allow-missing-media (drafts): then a placeholder is shown.
"""

import argparse
import json
import re
import shutil
import sys
from pathlib import Path

import yaml
from jinja2 import Environment, FileSystemLoader, StrictUndefined, select_autoescape

HERE = Path(__file__).resolve().parent
THEME = HERE / "theme"
SLUG = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")


def load_yaml(path: Path):
	with path.open(encoding="utf-8") as f:
		return yaml.safe_load(f)


def fail(msg: str):
	sys.exit(f"build: {msg}")


def load_flows(site_dir: Path, roles: dict) -> list[dict]:
	flows = []
	for path in sorted((site_dir / "flows").glob("*.yml")):
		flow = load_yaml(path)
		for key in ("slug", "title", "summary", "roles", "chart", "steps"):
			if key not in flow:
				fail(f"{path.name}: '{key}' is missing")
		if not SLUG.match(flow["slug"]):
			fail(f"{path.name}: bad slug {flow['slug']!r}")
		for role in flow["roles"]:
			if role not in roles:
				fail(f"{path.name}: unknown role {role!r}")
		ids = set()
		for i, step in enumerate(flow["steps"], 1):
			step.setdefault("id", f"{i:02d}")
			if step["id"] in ids:
				fail(f"{path.name}: step id {step['id']} twice")
			ids.add(step["id"])
			if step.get("role") and step["role"] not in roles:
				fail(f"{path.name}: step {step['id']}: unknown role {step['role']!r}")
		flow["source"] = path.name
		flows.append(flow)
	slugs = [f["slug"] for f in flows]
	if len(slugs) != len(set(slugs)):
		fail("two flows share a slug")
	return flows


def check_media(site_dir: Path, flows: list[dict], allow_missing: bool) -> list[str]:
	missing = []
	for flow in flows:
		names = [f"{flow['slug']}/{s['id']}.png" for s in flow["steps"] if s.get("shot", True)]
		if flow.get("video", True):
			names += [f"{flow['slug']}.mp4", f"{flow['slug']}.jpg"]
		for name in names:
			if not (site_dir / "media" / name).exists():
				missing.append(name)
	if missing and not allow_missing:
		fail(
			"missing media (run scripts/docs-record.sh, or --allow-missing-media):\n  " + "\n  ".join(missing)
		)
	return missing


def search_index(site: dict, flows: list[dict]) -> list[dict]:
	index = [{"url": "./", "title": site["home"]["title"], "text": site["home"].get("intro", "")}]
	index.append(
		{"url": "roles/", "title": site["roles_page"]["title"], "text": site["roles_page"].get("intro", "")}
	)
	for flow in flows:
		text = " ".join(
			[flow["summary"]] + [f"{s['title']} {strip_tags(s.get('text', ''))}" for s in flow["steps"]]
		)
		index.append({"url": f"flux/{flow['slug']}/", "title": flow["title"], "text": text})
		for s in flow["steps"]:
			index.append(
				{
					"url": f"flux/{flow['slug']}/#etape-{s['id']}",
					"title": f"{flow['title']} · {s['title']}",
					"text": strip_tags(s.get("text", "")),
				}
			)
	return index


# French typography (brand book): non-breaking space before : ; ! ? » and after «, straight
# apostrophe to typographic. Charts, colours, URLs and file names are left as written.
NO_TYPO_KEYS = {"chart", "org_chart", "chain_chart", "colors", "color", "url", "app_url", "slug", "id"}
NBSP = " "


def french(value: str) -> str:
	value = re.sub(r"(?<=\w)'(?=\w)", "’", value)
	value = re.sub(r" ([:;!?»])", NBSP + r"\1", value)
	return value.replace("« ", "«" + NBSP)


def typography(obj, key=None):
	if key in NO_TYPO_KEYS:
		return obj
	if isinstance(obj, str):
		return obj if obj.startswith(("http", "/")) else french(obj)
	if isinstance(obj, list):
		return [typography(x, key) for x in obj]
	if isinstance(obj, dict):
		return {k: typography(v, k) for k, v in obj.items()}
	return obj


def strip_tags(value: str) -> str:
	return re.sub(r"<[^>]+>", "", value or "")


def main():
	parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
	parser.add_argument("site_dir", type=Path)
	parser.add_argument("out_dir", type=Path)
	parser.add_argument("--allow-missing-media", action="store_true")
	args = parser.parse_args()

	site_dir = args.site_dir.resolve()
	out = args.out_dir.resolve()
	site = typography(load_yaml(site_dir / "site.yml"))
	roles = site["roles"]
	flows = [typography(f) for f in load_flows(site_dir, roles)]
	missing = set(check_media(site_dir, flows, args.allow_missing_media))

	env = Environment(
		loader=FileSystemLoader(THEME / "templates"),
		autoescape=select_autoescape(["html"]),
		undefined=StrictUndefined,
		trim_blocks=True,
		lstrip_blocks=True,
	)
	common = {"site": site, "roles": roles, "flows": flows, "missing": missing}

	# Empty the folder rather than remove it: a server may be serving it.
	out.mkdir(parents=True, exist_ok=True)
	for child in out.iterdir():
		shutil.rmtree(child) if child.is_dir() else child.unlink()

	def render(template: str, path: str, depth: int, **ctx):
		target = out / path
		target.parent.mkdir(parents=True, exist_ok=True)
		html = env.get_template(template).render(root="../" * depth, **common, **ctx)
		target.write_text(html, encoding="utf-8")

	render("home.html", "index.html", 0, page="home")
	render("roles.html", "roles/index.html", 1, page="roles")
	for i, flow in enumerate(flows):
		prev_flow = flows[i - 1] if i else None
		next_flow = flows[i + 1] if i + 1 < len(flows) else None
		render(
			"flow.html",
			f"flux/{flow['slug']}/index.html",
			2,
			page=flow["slug"],
			flow=flow,
			prev_flow=prev_flow,
			next_flow=next_flow,
		)
	render("404.html", "404.html", 0, page="404")

	shutil.copytree(THEME / "static", out / "static")
	if (site_dir / "assets").exists():
		shutil.copytree(site_dir / "assets", out / "assets")
	if (site_dir / "media").exists():
		shutil.copytree(site_dir / "media", out / "media")
	(out / "static" / "search.json").write_text(
		json.dumps(search_index(site, flows), ensure_ascii=False), encoding="utf-8"
	)
	(out / "robots.txt").write_text("User-agent: *\nDisallow: /\n", encoding="utf-8")
	print(f"built {len(flows)} flows into {out}" + (f" ({len(missing)} media missing)" if missing else ""))


if __name__ == "__main__":
	main()

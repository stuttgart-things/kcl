#!/usr/bin/env python3
"""A ClaimTemplate's spec.xr is what its module renders.

claim-machinery-api serves spec.xr ({apiVersion, kind}) so clients know a
template's kind before they render: an order service offers the template only
on the management clusters that take that kind and names the order file after
it. claim-machinery-api refuses a render that is anything else -- so a wrong
spec.xr would turn every order of the template into a 500. This check catches
it before a release: it renders every template under <module>/templates that
declares spec.xr with its parameter defaults, as claim-machinery-api passes
them (`kcl run . -D name=value`), and compares the render's XR -- the first
document with the stuttgart-things.com/source-path annotation, else the first
object (claim-machinery-api's rule) -- with spec.xr.

A template that names one hidden parameter value per lab (e.g. templateName
with a one-value enum) is rendered with that value, the default.

Usage:
  template-xr.py <module-dir>...
"""
import json
import subprocess
import sys
from pathlib import Path

import yaml

SOURCE_PATH = "stuttgart-things.com/source-path"


def literal(v):
    """A -D value the way claim-machinery-api writes it."""
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return str(v)
    if isinstance(v, list):
        return "[" + ",".join(json.dumps(str(i)) for i in v) + "]"
    return json.dumps(str(v))


def rendered_xr(stream):
    first = None
    for d in yaml.safe_load_all(stream):
        if not isinstance(d, dict) or not d.get("apiVersion") or not d.get("kind"):
            continue
        xr = (d["apiVersion"], d["kind"])
        ann = ((d.get("metadata") or {}).get("annotations")) or {}
        if ann.get(SOURCE_PATH):
            return xr
        first = first or xr
    return first


def check(module):
    module = Path(module)
    fails, checked = [], 0
    for f in sorted((module / "templates").glob("*.y*ml")):
        tmpl = yaml.safe_load(f.read_text())
        if not isinstance(tmpl, dict) or tmpl.get("kind") != "ClaimTemplate":
            continue
        want = (tmpl.get("spec") or {}).get("xr")
        if not want:
            print(f"  - {f.name}: no spec.xr, skipped")
            continue
        args = ["kcl", "run", "--quiet", "."]
        for p in tmpl["spec"].get("parameters") or []:
            if "default" in p and p["default"] is not None:
                args += ["-D", f"{p['name']}={literal(p['default'])}"]
        r = subprocess.run(args, cwd=module, capture_output=True, text=True)
        if r.returncode:
            fails.append(f"{f}: kcl run failed:\n{r.stderr.strip()}")
            continue
        got = rendered_xr(r.stdout)
        exp = (want.get("apiVersion"), want.get("kind"))
        checked += 1
        if got != exp:
            shown = f"{got[0]}, Kind={got[1]}" if got else "no object"
            fails.append(f"{f}: spec.xr is {exp[0]}, Kind={exp[1]}, the module renders {shown}")
        else:
            print(f"  ✓ {f.name}: {exp[0]}, Kind={exp[1]}")
    return fails, checked


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    fails = []
    for m in sys.argv[1:]:
        print(f"{m}:")
        f, _ = check(m)
        fails += f
    for f in fails:
        print(f"❌ {f}", file=sys.stderr)
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())

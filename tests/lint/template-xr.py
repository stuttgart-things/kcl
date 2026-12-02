#!/usr/bin/env python3
"""A ClaimTemplate's spec.xr is what its module renders, and the templates an
order service lists name who may order them.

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

Not covered (none of the checked templates needs it): parameters without a
default are left out (claim-machinery-api would send an empty value), values
are quoted by their YAML type rather than the declared type, and default
references ({{.x}}) or valueFrom are not resolved.

REQUIRED lists the templates an order service lists by kind. They must
declare spec.xr (dropping it there fails instead of being skipped) and a
non-empty spec.orderRoles: claim-machinery-api lets every authenticated
caller order a template without orderRoles, a caller with only an unlock
role (order-*) included. A template meant for everyone says so with its
roles; none is never the default.

The orderRoles rule is covered by tests/lint/test_template_xr.py.

Usage:
  template-xr.py <module-dir>...
"""
import json
import subprocess
import sys
from pathlib import Path

import yaml

SOURCE_PATH = "stuttgart-things.com/source-path"
TEMPLATE_GLOB = "*.yaml"  # the CI step's hashFiles uses the same pattern

# ClaimTemplates an order service lists by kind: spec.xr and orderRoles are
# mandatory.
REQUIRED = {
    "native-vm-labda-vsphere",
    "native-vm-labul-proxmox",
    "minio-bucket",
    "volumeclaim",
}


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


def order_roles_problem(tmpl):
    """Why a REQUIRED template's spec.orderRoles is not acceptable, or None."""
    roles = (tmpl.get("spec") or {}).get("orderRoles")
    if not roles:
        return "spec.orderRoles is required for this template (without it every authenticated caller may order it)"
    if not isinstance(roles, list) or not all(isinstance(r, str) and r.strip() for r in roles):
        return f"spec.orderRoles must be a list of role names, got {roles!r}"
    return None


def check(module):
    module = Path(module)
    fails, checked = [], 0
    for f in sorted((module / "templates").glob(TEMPLATE_GLOB)):
        tmpl = yaml.safe_load(f.read_text())
        if not isinstance(tmpl, dict) or tmpl.get("kind") != "ClaimTemplate":
            continue
        required = (tmpl.get("metadata") or {}).get("name") in REQUIRED
        if required:
            why = order_roles_problem(tmpl)
            if why:
                fails.append(f"{f}: {why}")
            else:
                print(f"  ✓ {f.name}: orderRoles {tmpl['spec']['orderRoles']}")
        want = (tmpl.get("spec") or {}).get("xr")
        if not want:
            if required:
                fails.append(f"{f}: spec.xr is required for this template")
                continue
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

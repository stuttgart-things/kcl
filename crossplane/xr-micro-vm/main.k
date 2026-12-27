"""
MicroVM orders (resources.stuttgart-things.com/v1alpha1) for the
crossplane-configurations machinery/micro-vm Composition, through
claim-machinery-api and machinery-order-service (crossplane-configurations#616).

Every parameter comes as its own option (-D key=value, which is how
claim-machinery-api passes them) or inside option("params"). The logic is in
render/render.k.

Output: a YAML stream with one MicroVM XR -> the order file (source-path).
"""

import manifests
import render

_params = option("params") or {}

_KEYS = [
    "name"
    "size"
    "allowed_hosts"
    "cluster"
    "runtime_class"
    "environment_config"
    "management_cluster"
    "source_path"
    "requested_by"
    "owner"
    "order_id"
]

# -D first, then params.
_p = {k = option(k) if option(k) not in [None, Undefined, ""] else _params?[k] for k in _KEYS}

manifests.yaml_stream(render.render(_p))

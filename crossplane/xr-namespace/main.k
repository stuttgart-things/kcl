"""
Example usage of the ManagedNamespace XR from resources.stuttgart-things.com in KCL.
With conditional template loading based on template name.

Templates
---------
minimal   : Simplest option - just a namespace name and a target cluster.
annotated : namespace name + target cluster + a generic, user-defined set of
            annotations applied to the Namespace. Reproduces the Harvester `vms`
            case by passing `field.cattle.io/projectId=<clusterId>:<projectId>`.
"""

import k8s.apimachinery.pkg.apis.meta.v1 as v1
import v1alpha1.resources_stuttgart_things_com_v1alpha1_managed_namespace as ns
import guard

# Read parameters from CLI or fallback to defaults
_params = option("params") or {}
_spec = _params?.ns?.spec or {}

# Template selector
# Options: "minimal", "annotated"
_templateName = option("templateName") or _params?.templateName or "minimal"

# Common parameters
_name = _spec?.name or option("name") or _params?.name or "demo-ns"
_claimNamespace = _spec?.claimNamespace or option("claimNamespace") or _params?.claimNamespace or "default"
_providerConfig = _spec?.providerConfigRef or option("providerConfig") or _params?.providerConfig or "in-cluster"

# The Composition owns the Namespace and a teardown deletes it with all its
# contents, and developers may order (orderRoles): names that belong to the
# cluster itself are refused for everyone (guard/guard.k).
assert not guard.reserved(_name), "namespace ${_name} is reserved (system, Rancher, Harvester or Longhorn); an order would take it over and its teardown delete it"

# Generic annotations applied to the Namespace.
# Accepts either a native map (from `params` / `-D annotations='{...}'`) or a
# comma-separated `key=value` string (handy for `-D annotations=...` on the CLI),
# e.g. "field.cattle.io/projectId=c-cxgxd:p-sfgv4,owner=team-x".
_parseKeyValuePairs = lambda s: str -> {str:str} {
    {kv.split("=")[0].strip(): kv.split("=")[1].strip() for kv in s.split(",") if kv and "=" in kv}
}
_annotationsRaw = _spec?.annotations or option("annotations") or _params?.annotations or {}
_annotations: {str:str} = _parseKeyValuePairs(_annotationsRaw) if typeof(_annotationsRaw) == "str" else _annotationsRaw

# Order metadata (machinery-order-service, harvester#927). The order service
# sends order_id, management_cluster and source_path with every order, and
# claim-machinery-api binds requested_by/owner where the template declares
# them. The XR carries them as xr-minio-bucket's do: source-path is the file
# the order lives in (deleting removes the file first; the service refuses an
# XR without it), the order-id label lets the service find its XR through
# machinery. A direct `kcl run` without them renders the XR as before.
_orderId = option("order_id") or _params?.order_id or ""
_managementCluster = option("management_cluster") or _params?.management_cluster or ""
_sourcePath = option("source_path") or _params?.source_path or ""
_requestedBy = option("requested_by") or _params?.requested_by or ""
_owner = option("owner") or _params?.owner or _requestedBy
_orderLabels: {str:str} = {"stuttgart-things.com/order-id" = _orderId} if _orderId else {}
_orderAnnotations: {str:str} = {
    if _managementCluster:
        "stuttgart-things.com/management-cluster" = _managementCluster
    if _sourcePath:
        "stuttgart-things.com/source-path" = _sourcePath
        # The orders do not prune: deleting is file first, then the XR.
        "kustomize.toolkit.fluxcd.io/prune" = "disabled"
    if _requestedBy:
        "stuttgart-things.com/requested-by" = _requestedBy
    if _owner:
        "stuttgart-things.com/owner" = _owner
    if _orderId:
        "stuttgart-things.com/order-id" = _orderId
}

# Minimal Template - just a namespace name and a target cluster.
if _templateName == "minimal":
    ns.ManagedNamespace {
        metadata = v1.ObjectMeta {
            name = _name
            namespace = _claimNamespace
            if _orderLabels:
                labels = _orderLabels
            if _orderAnnotations:
                annotations = _orderAnnotations
        }
        spec = ns.ResourcesStuttgartThingsComV1alpha1ManagedNamespaceSpec {
            providerConfigRef = _providerConfig
            name = _name
        }
    }

# Annotated Template - namespace name + target cluster + generic annotations.
if _templateName == "annotated":
    ns.ManagedNamespace {
        metadata = v1.ObjectMeta {
            name = _name
            namespace = _claimNamespace
            if _orderLabels:
                labels = _orderLabels
            if _orderAnnotations:
                annotations = _orderAnnotations
        }
        spec = ns.ResourcesStuttgartThingsComV1alpha1ManagedNamespaceSpec {
            providerConfigRef = _providerConfig
            name = _name
            if _annotations:
                annotations = _annotations
        }
    }


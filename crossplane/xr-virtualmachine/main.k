"""
Example usage of the XVirtualMachine XR from resources.stuttgart-things.com in KCL.
With conditional template loading based on template name.

The XVirtualMachine is intentionally thin: placement, credentials and topology
come from the EnvironmentConfig selected by `environment` + `provider`. The
claim only picks a t-shirt `size`, a `provider`, an `environment` and (optionally)
an `os`, VM `count`, `ansible` toggle and a `providerRef` override.

Templates
---------
minimal   : Just the XRD-required fields - size, provider, environment.
detailed  : All fields - adds os, count, ansible and a providerRef override.
harvester : Harvester-only preset (provider+environment=harvester). Exposes
            name, size, os and ansible; matches the proven vm-harvester-1 XR and
            the platform `virtualmachine-harvester` EnvironmentConfig.
"""

import k8s.apimachinery.pkg.apis.meta.v1 as v1
import v1alpha1.resources_stuttgart_things_com_v1alpha1_x_virtual_machine as vm

# Read parameters from CLI or fallback to defaults
_params = option("params") or {}
_spec = _params?.vm?.spec or {}

# Coerce a -D string / params value into a bool. Returns `fallback` when unset.
_asBool = lambda v, fallback: bool -> bool {
    fallback if (v == None or v == "") else (str(v).lower() in ["true", "1", "yes"])
}

# Template selector
# Options: "minimal", "detailed"
_templateName = option("templateName") or _params?.templateName or "minimal"

# Identity
_name = _spec?.name or option("name") or _params?.name or "demo-vm"
_claimNamespace = _spec?.claimNamespace or option("claimNamespace") or _params?.claimNamespace or "default"

# Required fields
_size = _spec?.size or option("size") or _params?.size or "small"
_provider = _spec?.provider or option("provider") or _params?.provider or "vsphere"
_environment = _spec?.environment or option("environment") or _params?.environment or "labul"

# Optional fields (defaults mirror the XRD)
_os = _spec?.os or option("os") or _params?.os or "ubuntu24"
# str() so `-D count=3` stays a string
_count = str(_spec?.count or option("count") or _params?.count or "1")
# Resolve `ansible` without `or` so an explicit `false` (a falsy bool) is not swallowed.
_ansibleOpt = option("ansible")
_ansibleRaw = _ansibleOpt if _ansibleOpt != Undefined else (_params?.ansible if _params?.ansible != Undefined else _spec?.ansible)
_ansible = _asBool(_ansibleRaw, True)

# providerRef override - only emitted when a name is explicitly provided.
_providerRefName = _spec?.providerRef?.name or option("providerRefName") or _params?.providerRefName or ""
_providerRefKind = _spec?.providerRef?.kind or option("providerRefKind") or _params?.providerRefKind or "ClusterProviderConfig"

# Order metadata (machinery-order-service, harvester#982), as in xr-namespace:
# the service sends order_id, management_cluster and source_path with every
# order, claim-machinery-api binds requested_by/owner. source-path is the file
# the order lives in (the service refuses an XR without it), the order-id label
# lets the service find its XR through machinery. A direct `kcl run` without
# them renders the XR as before.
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
_metadata = v1.ObjectMeta {
    name = _name
    namespace = _claimNamespace
    if _orderLabels:
        labels = _orderLabels
    if _orderAnnotations:
        annotations = _orderAnnotations
}

# Minimal Template - only the XRD-required fields.
if _templateName == "minimal":
    vm.XVirtualMachine {
        metadata = _metadata
        spec = vm.ResourcesStuttgartThingsComV1alpha1XVirtualMachineSpec {
            size = _size
            provider = _provider
            environment = _environment
        }
    }

# Harvester Template - provider+environment fixed to harvester (KubeVirt VM on
# the remote Harvester via the `virtualmachine-harvester` EnvironmentConfig).
# Exposes only size, os and ansible; mirrors the proven vm-harvester-1 XR.
# Ansible logs in with the password only the golden sthings-* images carry; on
# a vanilla image the run fails with "Permission denied (publickey)".
assert _templateName != "harvester" or not _ansible or _os.startswith("sthings-"), "ansible needs a golden image (sthings-*), not ${_os}"

if _templateName == "harvester":
    vm.XVirtualMachine {
        metadata = _metadata
        spec = vm.ResourcesStuttgartThingsComV1alpha1XVirtualMachineSpec {
            size = _size
            provider = "harvester"
            environment = _spec?.environment or option("environment") or _params?.environment or "harvester"
            os = _os
            ansible = _ansible
        }
    }

# Detailed Template - every spec field, with an optional providerRef override.
if _templateName == "detailed":
    vm.XVirtualMachine {
        metadata = _metadata
        spec = vm.ResourcesStuttgartThingsComV1alpha1XVirtualMachineSpec {
            size = _size
            provider = _provider
            environment = _environment
            os = _os
            count = _count
            ansible = _ansible
            if _providerRefName:
                providerRef = vm.ResourcesStuttgartThingsComV1alpha1XVirtualMachineSpecProviderRef {
                    name = _providerRefName
                    kind = _providerRefKind
                }
        }
    }


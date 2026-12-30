"""
LLMKey orders as a lambda, so main.k renders one order and the tests render
many. render(p) takes the parameters as claim-machinery-api passes them (-D
turns digits into ints, so everything goes through str()).
"""
import regex

_str = lambda p: {str:}, k: str, fallback: str -> str {
    _v = p?[k]
    str(_v) if _v != None and _v != Undefined and _v != "" else fallback
}

# What an order gets. The orderer picks a type; budget and models are the
# platform's and stand in the pull request. The gateway's own user for these
# keys has a budget too, over all of them.
TYPES: {str:{str:}} = {
    # One app.
    app = {
        models = ["chat-quality", "embed-default"]
        maxBudget = 5
        budgetDuration = "30d"
        rpmLimit = 60
    }
    # One Docker Sandbox (sbx): one order each, not one per person.
    sandbox = {
        models = ["chat-quality", "chat-default"]
        maxBudget = 2
        budgetDuration = "30d"
        rpmLimit = 60
    }
}

_LABUL_GATEWAY = "https://llm.platform.sthings-vsphere.labul.sva.de"

# The LiteLLM each management cluster orders keys from, and where its orders are.
CLUSTERS: {str:{str:str}} = {
    "machinery-labul" = {
        gateway = _LABUL_GATEWAY
        ordersDir = "clusters/labul/proxmox/machinery-labul-orders-xrs"
    }
    "machinery-dev" = {
        gateway = _LABUL_GATEWAY
        ordersDir = "clusters/labul/proxmox/machinery-dev-orders-xrs"
    }
}

render = lambda p: {str:} -> [{str:}] {
    _name = _str(p, "name", "demo-app")
    assert regex.match(_name, r"^[a-z][a-z0-9-]{1,38}[a-z0-9]$"), "name must be 3-40 characters of a-z, 0-9 and -, starting with a letter and not ending with -, got ${_name}"

    _type = _str(p, "type", "app")
    assert _type in TYPES, "type must be one of ${[t for t in TYPES]}, got ${_type}"

    _rotation = _str(p, "rotation", "0")
    assert regex.match(_rotation, r"^(0|[1-9][0-9]{0,5})$"), "rotation must be a whole number from 0 to 999999, got ${_rotation}"

    # The order service always sets it; the fallback is for a direct `kcl run`.
    _mgmt = _str(p, "management_cluster", "machinery-labul")
    assert _mgmt in CLUSTERS, "management cluster ${_mgmt} has no LLM gateway"

    _sourcePath = _str(p, "source_path", "${CLUSTERS[_mgmt].ordersDir}/${_name}-llmkey.yaml")
    _requestedBy = _str(p, "requested_by", "")
    _orderId = _str(p, "order_id", "")
    # The owner is who may read the key in Vault, so an order always has one.
    # Only a direct `kcl run` may go without, and then belongs to nobody.
    _owner = _str(p, "owner", _requestedBy)
    assert _owner or not _orderId, "an order needs an owner"
    assert not _owner or regex.match(_owner, r"^(user|group):default/[a-zA-Z0-9][a-zA-Z0-9._-]*$"), "owner must be user:default/<name> or group:default/<team>, got ${_owner}"

    [{
        apiVersion = "llm.stuttgart-things.com/v1alpha1"
        kind = "LLMKey"
        metadata = {
            name = _name
            namespace = "default"
            if _orderId:
                labels = {"stuttgart-things.com/order-id" = _orderId}
            annotations = {
                "stuttgart-things.com/management-cluster" = _mgmt
                # The file this XR lives in: deleting removes the file first.
                "stuttgart-things.com/source-path" = _sourcePath
                if _requestedBy:
                    "stuttgart-things.com/requested-by" = _requestedBy
                if _owner:
                    "stuttgart-things.com/owner" = _owner
                "kustomize.toolkit.fluxcd.io/prune" = "disabled"
                if _orderId:
                    "stuttgart-things.com/order-id" = _orderId
            }
        }
        spec = {
            owner = _owner or "user:default/nobody"
            type = _type
            gateway = {url = CLUSTERS[_mgmt].gateway}
            **TYPES[_type]
            # Always written, so a change of the order has one line to change.
            rotation = int(_rotation)
        }
    }]
}

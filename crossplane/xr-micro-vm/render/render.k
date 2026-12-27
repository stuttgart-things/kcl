"""
MicroVM orders as a lambda, so main.k renders one order and the tests render
many. render(p) takes the parameters as claim-machinery-api passes them
(-D turns digits into ints, so everything goes through str()).
"""
import regex

_str = lambda p: {str:}, k: str, fallback: str -> str {
    _v = p?[k]
    str(_v) if _v != None and _v != Undefined and _v != "" else fallback
}

ORDERS_DIRS: {str:str} = {
    "machinery-labul" = "clusters/labul/proxmox/machinery-labul-orders-xrs"
}

SIZES = ["S", "M"]

# As the XRD has it: exact host names, so no wildcard, no port, no IP.
HOST = r"^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]$"
MAX_HOSTS = 20

_NAME = r"^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$"

render = lambda p: {str:} -> [{str:}] {
    _name = _str(p, "name", "demo")
    # 40: the Composition puts `microvm-` in front and needs one DNS label.
    assert regex.match(_name, r"^[a-z][a-z0-9-]{1,38}[a-z0-9]$"), "name must be 3-40 characters of a-z, 0-9 and -, starting with a letter and not ending with -, got ${_name}"

    _size = _str(p, "size", "S")
    assert _size in SIZES, "size must be S or M, got ${_size}"

    _hosts = [h.strip() for h in _str(p, "allowed_hosts", "").split(",") if h.strip()]
    assert all h in _hosts {
        regex.match(h, HOST) and len(h) <= 253
    }, "allowed_hosts must be host names separated by commas, without https://, port or wildcard, got ${_hosts}"
    assert len(_hosts) == len({h = True for h in _hosts}), "allowed_hosts must not repeat a name, got ${_hosts}"
    assert len(_hosts) <= MAX_HOSTS, "allowed_hosts takes at most ${MAX_HOSTS} names, got ${len(_hosts)}"

    _mgmt = _str(p, "management_cluster", "machinery-labul")
    assert _mgmt in ORDERS_DIRS, "management cluster ${_mgmt} offers no micro-VMs"
    _cluster = _str(p, "cluster", "apps-dev")
    assert regex.match(_cluster, _NAME), "cluster must be a cluster name, got ${_cluster}"
    _runtimeClass = _str(p, "runtime_class", "kata-qemu")
    assert regex.match(_runtimeClass, _NAME), "runtime_class must be the name of a RuntimeClass, got ${_runtimeClass}"
    _environmentConfig = _str(p, "environment_config", "labul")
    assert regex.match(_environmentConfig, _NAME), "environment_config must be a label value, got ${_environmentConfig}"

    _sourcePath = _str(p, "source_path", "${ORDERS_DIRS[_mgmt]}/${_name}-microvm.yaml")
    _requestedBy = _str(p, "requested_by", "")
    _orderId = _str(p, "order_id", "")
    _ordered = _str(p, "owner", _requestedBy)
    # The owner is who may log in, so an order always has one. The fallback is
    # for a direct `kcl run`.
    assert _ordered or not _orderId, "an order needs an owner"
    _owner = _ordered or "user:default/demo"
    assert not _owner.startswith("group:"), "a micro-VM belongs to one user, a team cannot log in: order it for user:default/<name>"
    assert regex.match(_owner, r"^user:default/[a-zA-Z0-9][a-zA-Z0-9._-]*$"), "owner must be user:default/<name>, got ${_owner}"

    [{
        apiVersion = "resources.stuttgart-things.com/v1alpha1"
        kind = "MicroVM"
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
                "stuttgart-things.com/owner" = _owner
                "kustomize.toolkit.fluxcd.io/prune" = "disabled"
                if _orderId:
                    "stuttgart-things.com/order-id" = _orderId
            }
        }
        spec = {
            size = _size
            # Always written: the PR shows that nothing extra is open.
            allowedHosts = _hosts
            owner = _owner
            clusterName = _cluster
            runtimeClassName = _runtimeClass
            environmentConfig = _environmentConfig
        }
    }]
}

"""
KataNode orders as a lambda, so main.k renders one order and the tests render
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

# What a node of each cluster looks like. Not parameters: the capacity pool of
# the order service adds a fixed amount per node (spec.capacity, `adds`), so
# every node of a cluster has the same size. Change both together.
CLUSTERS: {str:{str:}} = {
    "kata-labul" = {
        server = "kata-labul.labul.sva.de"
        environmentConfig = "labul"
        vm = {
            # As kata-labul itself: 26Gi memory and 140Gi disk for micro-VMs.
            cpu = "8"
            memory = "32768"
            disk = "200"
            # The ubuntu26 template. An order keeps the one it was placed with.
            templateVmId = "280"
            # plb_ignore: out of PegaProx's balancing, a live migration can break
            # running micro-VMs. shutdown-step1: LabUL's staged shutdown.
            tags = ["plb_ignore", "shutdown-step1"]
        }
        # First release whose rke2_join_worker completes (ansible#1563). The fleet's ansible-run default is
        # older.
        joinCollections = ["https://github.com/stuttgart-things/ansible/releases/download/sthings-rke-27.101.1636/sthings-rke-27.101.1636.tar.gz"]
    }
}

render = lambda p: {str:} -> [{str:}] {
    _cluster = _str(p, "cluster", "kata-labul")
    assert _cluster in CLUSTERS, "cluster ${_cluster} takes no Kata nodes"
    _facts = CLUSTERS[_cluster]

    _name = _str(p, "name", "${_cluster}-2")
    # The name is the host name, and the first node is called like the cluster.
    assert regex.match(_name, r"^[a-z][a-z0-9-]{1,38}[a-z0-9]$"), "name must be 3-40 characters of a-z, 0-9 and -, starting with a letter and not ending with -, got ${_name}"
    assert _name.startswith(_cluster + "-"), "name must start with ${_cluster}-, got ${_name}"

    _mgmt = _str(p, "management_cluster", "machinery-labul")
    assert _mgmt in ORDERS_DIRS, "management cluster ${_mgmt} offers no Kata nodes"

    _sourcePath = _str(p, "source_path", "${ORDERS_DIRS[_mgmt]}/${_name}-katanode.yaml")
    _requestedBy = _str(p, "requested_by", "")
    _orderId = _str(p, "order_id", "")
    _owner = _str(p, "owner", "group:default/platform-team")

    [{
        apiVersion = "resources.stuttgart-things.com/v1alpha1"
        kind = "KataNode"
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
            clusterName = _cluster
            server = _facts.server
            environmentConfig = _facts.environmentConfig
            vm = _facts.vm
            ansible.joinCollections = _facts.joinCollections
        }
    }]
}

"""
PostgresDB orders as a lambda, so main.k renders one order and the tests
render many. render(p) takes the parameters as claim-machinery-api passes them
(-D turns digits into ints, so everything goes through str()).
"""
import regex

_str = lambda p: {str:}, k: str, fallback: str -> str {
    _v = p?[k]
    str(_v) if _v != None and _v != Undefined and _v != "" else fallback
}

# The shared Postgres clusters an order may name, per management cluster: where
# each one runs and the prefix of its XR names. The prefix keeps the names of
# the pilot (apps-dev-pilot), so the fleet repo's one-XR-one-file check refuses
# a second XR for a database that already has one.
POSTGRES_CLUSTERS = {
    "machinery-labul" = {
        "shared" = {
            clusterName = "apps-dev"
            namespace = "postgres-shared"
            prefix = "apps-dev"
        }
    }
}

ORDERS_DIRS: {str:str} = {
    "machinery-labul" = "clusters/labul/proxmox/machinery-labul-orders-xrs"
}

DELETION_POLICIES = ["Orphan", "Delete"]

# The XRD refuses these database names, but only once Flux applies the XR.
# Refused here, the orderer hears it before there is a pull request.
RESERVED_NAMES = [
    "app"
    "postgres"
    "template0"
    "template1"
    "streaming-replica"
    "all"
    "sameuser"
    "samerole"
    "samegroup"
    "replication"
    "public"
    "none"
]

# The Composition creates the app namespace or adopts it, and puts the
# credentials there: not into a namespace of the cluster itself. Another
# team's namespace is not known here; that is for the reviewer of the order.
_reservedNamespace = lambda n: str -> bool {
    n in ["default", "local", "argocd", "kargo", "vault", "monitoring", "cert-manager", "tekton-pipelines"] or n.endswith("-system") or any p in ["kube-", "cattle-", "fleet-", "cluster-fleet-", "rancher-", "longhorn-"] {
        n.startswith(p)
    }
}

render = lambda p: {str:} -> [{str:}] {
    _name = _str(p, "name", "demo-db")
    # 40: the XRD's limit. `-` becomes `_` in the database name and `_` is not
    # allowed here, so two names never mean the same database.
    assert regex.match(_name, r"^[a-z][a-z0-9-]{1,38}[a-z0-9]$"), "name must be 3-40 characters of a-z, 0-9 and -, starting with a letter and not ending with -, got ${_name}"
    assert _name not in RESERVED_NAMES and not _name.startswith("pg-") and not _name.startswith("cnpg-"), "name ${_name} is reserved by Postgres"

    # The order service always sets it; the fallback is for a direct `kcl run`.
    _mgmt = _str(p, "management_cluster", "machinery-labul")
    assert _mgmt in POSTGRES_CLUSTERS, "management cluster ${_mgmt} has no shared Postgres cluster"
    _cluster = _str(p, "cluster", "shared")
    assert _cluster in POSTGRES_CLUSTERS[_mgmt], "cluster must be one of ${[c for c in POSTGRES_CLUSTERS[_mgmt]]}, got ${_cluster}"
    _pg = POSTGRES_CLUSTERS[_mgmt][_cluster]

    _appNamespace = _str(p, "app_namespace", "postgres-${_name}")
    assert regex.match(_appNamespace, r"^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$"), "app_namespace must be a namespace name, got ${_appNamespace}"
    assert not _reservedNamespace(_appNamespace) and _appNamespace != _pg.namespace, "app_namespace ${_appNamespace} belongs to the cluster; choose the namespace of your app"

    _limit = _str(p, "connection_limit", "20")
    assert _limit in ["5", "10", "20", "50"], "connection_limit must be 5, 10, 20 or 50, got ${_limit}"

    _deletionPolicy = _str(p, "deletion_policy", "Orphan")
    assert _deletionPolicy in DELETION_POLICIES, "deletion_policy must be Orphan or Delete, got ${_deletionPolicy}"

    _sourcePath = _str(p, "source_path", "${ORDERS_DIRS[_mgmt]}/${_name}-postgresdb.yaml")
    _requestedBy = _str(p, "requested_by", "")
    _owner = _str(p, "owner", _requestedBy)
    _orderId = _str(p, "order_id", "")
    # The owner decides who gets a left-behind database back and who may read
    # the password, so an order always has one. A direct `kcl run` may not.
    assert _owner or not _orderId, "an order needs an owner"
    assert not _owner or regex.match(_owner, r"^(user|group):default/[a-zA-Z0-9][a-zA-Z0-9._-]*$"), "owner must be user:default/<name> or group:default/<team>, got ${_owner}"

    [{
        apiVersion = "database.stuttgart-things.com/v1alpha1"
        kind = "PostgresDB"
        metadata = {
            name = "${_pg.prefix}-${_name}"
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
            clusterName = _pg.clusterName
            postgresCluster = {name = _cluster, namespace = _pg.namespace}
            database = _name.replace("-", "_")
            connectionLimit = int(_limit)
            if _owner:
                owner = _owner
            app = {namespace = _appNamespace}
            # Always written: the PR shows what a teardown does to the data.
            deletionPolicy = _deletionPolicy
        }
    }]
}

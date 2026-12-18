"""
MinioBucket orders (storage.stuttgart-things.com/v1alpha1, crossplane-configurations
storage/minio) as a lambda, so main.k renders one order and the tests render many.

render(p) takes the parameters as claim-machinery-api passes them (one value per
key; -D turns "true" into a bool and digits into ints, so everything goes
through str()) and returns the documents to write: today one XR.
"""
import regex

# A value counts as set unless it is missing, None or "".
_isSet = lambda v -> bool {
    v != None and v != Undefined and v != ""
}

_str = lambda p: {str:}, k: str, fallback: str -> str {
    _v = p?[k]
    str(_v) if _isSet(_v) else fallback
}

_bool = lambda p: {str:}, k: str, fallback: bool -> bool {
    _v = p?[k]
    (str(_v).lower() in ["true", "1", "yes"]) if _isSet(_v) else fallback
}

# provider-minio ProviderConfigs: which exist on a management cluster, and
# which MinIO each name means, is deployment-specific. The module only checks
# the name; the deploying claim-machinery-api's profile file narrows it per
# role. `minio` is the fallback for a direct `kcl run` without one.
DEFAULT_PROVIDER_CONFIG = "minio"

# Where each management cluster's orders live (one file per order, no
# kustomization.yaml; the same directories as xr-native-vm).
ORDERS_DIRS: {str:str} = {
    "machinery" = "clusters/labda/vsphere/machinery-orders-xrs"
    "machinery-labul" = "clusters/labul/proxmox/machinery-labul-orders-xrs"
    "machinery-dev" = "clusters/labul/proxmox/machinery-dev-orders-xrs"
}

# What deleting the XR does to the BUCKET (the XRD's spec.deletionPolicy):
#   Orphan        (default) the bucket and its objects stay on the MinIO
#   DeleteIfEmpty the bucket goes only if it is empty; a full one is refused
#                 by MinIO (BucketNotEmpty), the composed Bucket keeps its
#                 finalizer and nothing is lost
# DeleteAll (bucket AND every object) is never offered by an order: whoever
# needs it writes the XR by hand.
DELETION_POLICIES = ["Orphan", "DeleteIfEmpty"]

# Where the keys of a bucket also land (crossplane-configurations
# storage/minio v0.3.0, access[].vault): a KV v2 mount on the lab's own
# Vault (LabUL infra Vault, LabDA OpenBao; 0.8.0), entry users/<owner name>/<bucket> for a user owner (read by them
# after an OIDC login, policy minio-buckets-owner) or groups/<team>/<bucket>
# for a team owner (0.7.0; read by the team's members through the external
# group team-<team>, policy minio-buckets-team-<team>; stuttgart-things
# vault-minio-buckets, openbao-minio-buckets). Written by the VaultSecretSet
# the Composition composes, through the cluster's ClusterProviderConfig in
# VAULT_CLUSTERS.
DEFAULT_VAULT_MOUNT = "minio-buckets"

# Management cluster -> the ClusterProviderConfig its VaultSecretSets write
# with. Each lab writes to its own Vault, where the owner's name means the
# same person as in that Vault's OIDC login (the lab's ZITADEL): LabUL's
# clusters to the LabUL infra Vault (vault-cluster-secrets, the XRD's
# default, so not rendered), LabDA's machinery to the LabDA OpenBao
# (openbao-cluster-secrets, 0.8.0). Elsewhere the keys stay in the Secret only.
DEFAULT_VAULT_PROVIDER_CONFIG = "vault-cluster-secrets"
VAULT_CLUSTERS = {
    "machinery-labul" = DEFAULT_VAULT_PROVIDER_CONFIG
    "machinery-dev" = DEFAULT_VAULT_PROVIDER_CONFIG
    "machinery" = "openbao-cluster-secrets"
}

# [kind:][namespace/]name -> (kind lower-case, name); the same split
# machinery-order-service gives usage templates as .order.ownerKind/-Name.
_refKind = lambda ref: str -> str {
    ref.split(":")[0].lower() if ":" in ref else ""
}
_refName = lambda ref: str -> str {
    _r = ref.split(":", 1)[1] if ":" in ref else ref
    _r.split("/")[-1]
}

# Clusters that read the bucket (stuttgart-things#5615, 0.9.0): one MinIO
# user + policy per cluster, its keys only in Vault at
# clusters/<cluster>/<bucket> on vault_mount, read by that cluster's External
# Secrets through its own ClusterSecretStore (scoped to clusters/<own name>/).
# One user per cluster: revoke one without touching the others, and the MinIO
# audit names the cluster. `read` (default) = Get/List only, what a restore or
# migration target needs; `write` = every operation on the bucket.
CLUSTER_ACCESS = ["read", "write"]
_CLUSTER_NAME = r"^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$"

# "a, b,,c" -> ["a", "b", "c"]; a list (option("params")) passes through.
_list = lambda v: any -> [str] {
    _items = v if typeof(v) == "list" else (str(v).split(",") if v != None and v != Undefined else [])
    [str(i).strip() for i in _items if str(i).strip()]
}

# Read-only for a consuming cluster: objects and listing, no write or delete.
_readPolicy = lambda bucket: str -> str {
    '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket","s3:GetBucketLocation"],"Resource":["arn:aws:s3:::${bucket}","arn:aws:s3:::${bucket}/*"]}]}'
}

render = lambda p: {str:} -> [{str:}] {
    _name = _str(p, "name", "demo-bucket")
    # 3-50, not S3's 63: machinery-order-service names the order file after it
    # and refuses names over 50 (internal/intake dnsLabel), so claims and the
    # service accept the same names.
    assert regex.match(_name, r"^[a-z0-9][a-z0-9-]{1,48}[a-z0-9]$"), "name must be 3-50 characters of a-z, 0-9 and -, starting and ending alphanumeric, got ${_name}"
    # MinIO reserves these prefixes; S3 refuses an IP-like name, which the
    # pattern above (no dots) already rules out.
    assert not _name.startswith("xn--") and not _name.startswith("sthree-"), "name must not start with xn-- or sthree-, got ${_name}"

    # The order service always sets it; the fallback is for a direct `kcl run`.
    _cluster = _str(p, "management_cluster", "machinery")
    _providerConfig = _str(p, "provider_config", DEFAULT_PROVIDER_CONFIG)
    assert regex.match(_providerConfig, r"^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$") and len(_providerConfig) <= 253, "provider_config must be a Kubernetes object name (DNS-1123 subdomain), got ${_providerConfig}"

    _deletionPolicy = _str(p, "deletion_policy", "Orphan")
    assert _deletionPolicy != "DeleteAll", "deletion_policy DeleteAll is not offered by an order: it deletes every object in the bucket"
    assert _deletionPolicy in DELETION_POLICIES, "deletion_policy must be Orphan or DeleteIfEmpty, got ${_deletionPolicy}"

    _region = _str(p, "region", "us-east-1")
    _user = _bool(p, "user", True)
    _accessName = _str(p, "access_name", "writer")
    assert regex.match(_accessName, r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?$"), "access_name must be a-z, 0-9 and -, got ${_accessName}"
    _secretNamespace = _str(p, "secret_namespace", "default")

    _ordersDir = ORDERS_DIRS[_cluster] if _cluster in ORDERS_DIRS else ""
    _sourcePath = _str(p, "source_path", "${_ordersDir}/minio-${_name}.yaml" if _ordersDir else "")
    assert _sourcePath, "source_path is required for management cluster ${_cluster} (no orders directory known)"

    # Who ordered, for whom, and the order (#4276, #4296).
    _requestedBy = _str(p, "requested_by", "")
    _owner = _str(p, "owner", _requestedBy)
    _orderId = _str(p, "order_id", "")

    # The keys into Vault as well: on by default for a bucket with a user
    # whose owner is a user (users/<name>/<bucket>) or a group
    # (groups/<team>/<bucket>, 0.7.0).
    _vaultMount = _str(p, "vault_mount", DEFAULT_VAULT_MOUNT)
    assert regex.match(_vaultMount, r"^[a-zA-Z0-9][a-zA-Z0-9_-]*$"), "vault_mount must be a-z, A-Z, 0-9, _ and -, got ${_vaultMount}"
    _ownerName = _refName(_owner)
    _ownerKind = _refKind(_owner)
    _vault = _user and _bool(p, "vault", True) and _cluster in VAULT_CLUSTERS and _ownerKind in ["user", "group"] and _ownerName != ""
    if _vault:
        assert regex.match(_ownerName, r"^[a-zA-Z0-9][a-zA-Z0-9_.-]*$") and ".." not in _ownerName, "owner name must be a-z, A-Z, 0-9, _, . and - for its Vault path, got ${_ownerName}"

    _clusters = _list(p?.clusters)
    _clusterAccess = _str(p, "cluster_access", "read")
    assert _clusterAccess in CLUSTER_ACCESS, "cluster_access must be read or write, got ${_clusterAccess}"
    assert all c in _clusters {regex.match(c, _CLUSTER_NAME)}, "clusters must be cluster names (a-z, 0-9 and -, at most 63 characters), got ${_clusters}"
    assert len(_clusters) == len({c = True for c in _clusters}), "clusters must not repeat a name, got ${_clusters}"
    assert not _clusters or _cluster in VAULT_CLUSTERS, "keys for clusters go through Vault, which management cluster ${_cluster} does not write to"
    assert _accessName not in _clusters or not _user, "access_name ${_accessName} is also a cluster name: the access entries must differ"
    _vaultRef = {
        if VAULT_CLUSTERS?[_cluster] and VAULT_CLUSTERS[_cluster] != DEFAULT_VAULT_PROVIDER_CONFIG:
            providerConfigRef = {name = VAULT_CLUSTERS[_cluster], kind = "ClusterProviderConfig"}
    }
    _clusterEntries = [{
        name = c
        if _clusterAccess == "read":
            scope = "custom"
            user = True
            rawPolicy = _readPolicy(_name)
        else:
            scope = "bucket"
        # The Composition copies the keys from this Secret into Vault; it
        # stays on the management cluster like the writer's.
        connectionSecret = {
            name = "${_name}-${c}"
            namespace = _secretNamespace
        }
        vault = {
            mount = _vaultMount
            path = "clusters/${c}/${_name}"
        } | _vaultRef
    } for c in _clusters]

    _xr = {
        apiVersion = "storage.stuttgart-things.com/v1alpha1"
        kind = "MinioBucket"
        # Cluster-scoped XR (provider-minio is a pre-v2 provider): no namespace.
        metadata = {
            name = _name
            if _orderId:
                labels = {"stuttgart-things.com/order-id" = _orderId}
            annotations = {
                "stuttgart-things.com/management-cluster" = _cluster
                # The file this XR lives in: deleting removes the file first.
                "stuttgart-things.com/source-path" = _sourcePath
                if _requestedBy:
                    "stuttgart-things.com/requested-by" = _requestedBy
                if _owner:
                    "stuttgart-things.com/owner" = _owner
                # The orders do not prune: deleting is file first, then the XR.
                "kustomize.toolkit.fluxcd.io/prune" = "disabled"
                if _orderId:
                    "stuttgart-things.com/order-id" = _orderId
            }
        }
        spec = {
            providerConfigRef = {name = _providerConfig}
            bucketName = _name
            region = _region
            # Always written, also the default: the PR shows what a teardown
            # does to the data.
            deletionPolicy = _deletionPolicy
            if _user or _clusters:
                # One user with every operation on this bucket and nothing
                # else; its keys in Secret <secret_namespace>/<name> on the
                # management cluster (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY).
                # Then one entry per consuming cluster (_clusterEntries).
                access = ([{
                    name = _accessName
                    scope = "bucket"
                    connectionSecret = {
                        name = _name
                        namespace = _secretNamespace
                    }
                    if _vault:
                        # The same keys (plus bucket, region, endpoint) in
                        # Vault for the owner; follows the Secret, goes with
                        # the XR.
                        vault = {
                            mount = _vaultMount
                            path = "${_ownerKind}s/${_ownerName}/${_name}"
                            if VAULT_CLUSTERS[_cluster] != DEFAULT_VAULT_PROVIDER_CONFIG:
                                providerConfigRef = {name = VAULT_CLUSTERS[_cluster], kind = "ClusterProviderConfig"}
                        }
                }] if _user else []) + _clusterEntries
        }
    }
    [_xr]
}

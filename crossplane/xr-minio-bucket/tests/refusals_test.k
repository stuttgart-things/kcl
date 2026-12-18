# Refusals: each of these must fail the render. Run with `kcl test ./...`.
import runtime
import render

# runtime.catch returns the failure's message, or Undefined if there is none.
_refused = lambda p: {str:} -> bool {
    _err = runtime.catch(lambda {
        render.render(p)
    })
    typeof(_err) == "str" and _err != ""
}

test_refuses_delete_all = lambda {
    assert _refused({name = "bk1", deletion_policy = "DeleteAll"})
}

test_refuses_unknown_deletion_policy = lambda {
    assert _refused({name = "bk1", deletion_policy = "Delete"})
}

# provider_config is any Kubernetes object name: which ProviderConfigs exist
# on a management cluster is the deployment's (profile file), not checked here.
test_refuses_bad_provider_config = lambda {
    assert _refused({name = "bk1", provider_config = "MinIO"})
    assert _refused({name = "bk1", provider_config = "-minio"})
    assert _refused({name = "bk1", provider_config = "minio_1"})
    assert _refused({name = "bk1", provider_config = "a" * 254})
    assert not _refused({name = "bk1", provider_config = "minio-other"})
    assert not _refused({name = "bk1", provider_config = "minio.example"})
}

test_refuses_bad_names = lambda {
    assert _refused({name = "ab"})
    assert _refused({name = "Bucket"})
    assert _refused({name = "my.bucket"})
    assert _refused({name = "-bucket"})
    assert _refused({name = "xn--bucket"})
    # 51 characters: over machinery-order-service's limit; 50 pass.
    assert _refused({name = "a" * 51})
    assert not _refused({name = "a" * 50})
}

test_refuses_unknown_cluster_without_source_path = lambda {
    assert _refused({name = "bk1", management_cluster = "elsewhere"})
    assert not _refused({name = "bk1", management_cluster = "elsewhere", source_path = "x/bk1.yaml"})
}

test_accepts_the_allowed = lambda {
    assert not _refused({name = "bk1"})
    assert not _refused({name = "bk1", deletion_policy = "DeleteIfEmpty", provider_config = "minio"})
    assert not _refused({name = "bk1", management_cluster = "machinery-labul", provider_config = "minio"})
    assert not _refused({name = "bk1", management_cluster = "machinery-dev", provider_config = "minio", deletion_policy = "DeleteIfEmpty"})
}

# The staging cluster has its own orders directory.
test_machinery_dev = lambda {
    _got = render.render({name = "bk1", management_cluster = "machinery-dev", provider_config = "minio"})
    assert _got[0].metadata.annotations["stuttgart-things.com/source-path"] == "clusters/labul/proxmox/machinery-dev-orders-xrs/minio-bk1.yaml", "${_got[0].metadata.annotations}"
}

# A Vault path segment from the owner name, and the mount, stay plain.
test_refuses_bad_vault_names = lambda {
    assert _refused({name = "dev-b", owner = "user:default/a..b", management_cluster = "machinery-dev"})
    assert _refused({name = "dev-b", owner = "user:default/-x", management_cluster = "machinery-labul"})
    assert _refused({name = "dev-b", requested_by = "user:default/mcfly", vault_mount = "kv/x"})
    # vault off: the owner name is not a path, so it is not checked
    assert not _refused({name = "dev-b", owner = "user:default/a..b", management_cluster = "machinery-dev", vault = False})
}

# Cluster entries (0.9.0): names, duplicates, access, Vault on the cluster.
test_refuses_bad_clusters = lambda {
    _base = {name = "k10-m", management_cluster = "machinery-dev"}
    assert _refused(_base | {clusters = "Apps_Dev"}), "bad cluster name accepted"
    assert _refused(_base | {clusters = "apps-dev,apps-dev"}), "duplicate accepted"
    assert _refused(_base | {clusters = "apps-dev", cluster_access = "admin"}), "bad access accepted"
    assert _refused(_base | {clusters = "writer"}), "cluster named like the writer entry accepted"
    assert _refused({name = "k10-m", management_cluster = "other", source_path = "x/y.yaml", clusters = "apps-dev"}), "cluster keys without Vault accepted"
}

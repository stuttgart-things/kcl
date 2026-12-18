# Golden tests: the module against hand-written MinioBuckets in
# stuttgart-things/stuttgart-things (copied verbatim to testdata/, commit
# 132f474c5). Run with `kcl test ./...` from the module directory.
import file
import yaml
import render

# The hand-written documents of a fixture, by XR name.
_fixture = lambda f: str -> {str:} {
    {d.metadata.name = d for d in yaml.decode_all(file.read("tests/testdata/${f}")) if d}
}

# What the module writes on top of a hand-written XR: the XRD's default
# deletionPolicy made explicit (the PR shows what a teardown does), and no
# metadata.namespace (the XR is cluster-scoped; the hand-written ones carry a
# meaningless `namespace: default`).
_expected = lambda d: {str:} -> {str:} {
    {
        apiVersion = d.apiVersion
        kind = d.kind
        metadata = {name = d.metadata.name, annotations = d.metadata.annotations}
        spec = d.spec | {deletionPolicy = "Orphan"}
    }
}

# labda-infra-zitadel-backup: a bucket on the LabDA MinIO with one user whose
# keys land in default/<bucket> -- exactly what an order makes.
test_golden_zitadel_backup_labda = lambda {
    _want = _expected(_fixture("minio-zitadel-backup.yaml")["labda-infra-zitadel-backup"])
    _got = render.render({
        name = "labda-infra-zitadel-backup"
        provider_config = "minio-labda"
        access_name = "backup"
        management_cluster = "machinery"
        source_path = "clusters/labda/vsphere/machinery-xrs/minio-zitadel-backup.yaml"
    })
    assert len(_got) == 1
    assert yaml.encode(_got[0], sort_keys=True) == yaml.encode(_want, sort_keys=True), "render differs from the hand-written XR:\n${yaml.encode(_got[0])}\n---\n${yaml.encode(_want)}"
}

# The same file's LabUL bucket: provider_config minio, from machinery.
test_golden_zitadel_backup_labul = lambda {
    _want = _expected(_fixture("minio-zitadel-backup.yaml")["labul-infra-zitadel-backup"])
    _got = render.render({
        name = "labul-infra-zitadel-backup"
        provider_config = "minio"
        access_name = "backup"
        source_path = "clusters/labda/vsphere/machinery-xrs/minio-zitadel-backup.yaml"
    })
    assert yaml.encode(_got[0], sort_keys=True) == yaml.encode(_want, sort_keys=True)
}

# homerun2-visuals: identical apart from bucketPolicy (anonymous GetObject),
# which an order does not offer.
test_golden_homerun2_visuals_without_bucket_policy = lambda {
    _d = _fixture("minio-homerun2-visuals.yaml")["homerun2-visuals"]
    _want = _expected(_d | {spec = {k = v for k, v in _d.spec if k != "bucketPolicy"}})
    _got = render.render({
        name = "homerun2-visuals"
        provider_config = "minio"
        source_path = "clusters/labda/vsphere/machinery-xrs/minio-homerun2-visuals.yaml"
    })
    assert yaml.encode(_got[0], sort_keys=True) == yaml.encode(_want, sort_keys=True)
}

# An order as machinery-order-service places it (#4822 acceptance).
test_order = lambda {
    _xr = render.render({
        name = "mos-test1"
        provider_config = "minio"
        deletion_policy = "DeleteIfEmpty"
        order_id = "ord-0123456789ab"
        requested_by = "user:default/patrick.hermann"
        owner = "group:default/platform"
        management_cluster = "machinery"
        source_path = "clusters/labda/vsphere/machinery-orders-xrs/mos-test1.yaml"
    })[0]
    assert _xr.metadata.labels["stuttgart-things.com/order-id"] == "ord-0123456789ab"
    assert _xr.metadata.annotations["stuttgart-things.com/order-id"] == "ord-0123456789ab"
    assert _xr.metadata.annotations["stuttgart-things.com/requested-by"] == "user:default/patrick.hermann"
    assert _xr.metadata.annotations["stuttgart-things.com/owner"] == "group:default/platform"
    assert _xr.metadata.annotations["stuttgart-things.com/source-path"] == "clusters/labda/vsphere/machinery-orders-xrs/mos-test1.yaml"
    assert _xr.spec.deletionPolicy == "DeleteIfEmpty"
    assert _xr.spec.providerConfigRef.name == "minio"
    assert "namespace" not in _xr.metadata
}

# Defaults of a direct render: Orphan, ProviderConfig minio, the fallback
# cluster's orders directory, owner = orderer.
test_defaults = lambda {
    _xr = render.render({name = "bk1", requested_by = "user:default/x"})[0]
    assert _xr.spec.deletionPolicy == "Orphan"
    assert _xr.spec.providerConfigRef.name == "minio"
    assert _xr.metadata.annotations["stuttgart-things.com/source-path"] == "clusters/labda/vsphere/machinery-orders-xrs/minio-bk1.yaml"
    assert _xr.metadata.annotations["stuttgart-things.com/owner"] == "user:default/x"
    assert "labels" not in _xr.metadata
    _labul = render.render({name = "bk1", management_cluster = "machinery-labul", provider_config = "minio"})[0]
    assert _labul.metadata.annotations["stuttgart-things.com/source-path"] == "clusters/labul/proxmox/machinery-labul-orders-xrs/minio-bk1.yaml"
}

# user=false (also as the string -D passes): the bucket alone, no access.
test_no_user = lambda {
    assert "access" not in render.render({name = "bk1", user = False})[0].spec
    assert "access" not in render.render({name = "bk1", user = "false"})[0].spec
}

# Vault (storage/minio v0.3.0 access[].vault): on by default for a
# user-owned bucket with a user, entry users/<owner name>/<bucket>.
test_vault_for_user_owner = lambda {
    _a = render.render({name = "dev-b", requested_by = "user:default/mcfly", management_cluster = "machinery-dev"})[0].spec.access[0]
    assert _a.vault == {mount = "minio-buckets", path = "users/mcfly/dev-b"}, "${_a}"
    _b = render.render({name = "dev-b", requested_by = "user:default/sthings", owner = "user:default/mcfly", vault_mount = "kv-buckets", management_cluster = "machinery-labul"})[0].spec.access[0]
    assert _b.vault == {mount = "kv-buckets", path = "users/mcfly/dev-b"}, "${_b}"
}

# A team-owned bucket (0.7.0): groups/<team>/<bucket>, read by the team's
# members (external group team-<team> in vault-minio-buckets).
test_vault_for_group_owner = lambda {
    _a = render.render({name = "hv-b", requested_by = "user:default/biff", owner = "group:default/hill-valley", management_cluster = "machinery-dev"})[0].spec.access[0]
    assert _a.vault == {mount = "minio-buckets", path = "groups/hill-valley/hv-b"}, "${_a}"
}

# LabDA's machinery (0.8.0): its own OpenBao, through openbao-cluster-secrets;
# LabUL's clusters keep the XRD default (no providerConfigRef rendered).
test_vault_labda_openbao = lambda {
    _a = render.render({name = "dev-b", requested_by = "user:default/mcfly", management_cluster = "machinery", provider_config = "minio-labda"})[0].spec.access[0]
    assert _a.vault == {mount = "minio-buckets", path = "users/mcfly/dev-b", providerConfigRef = {name = "openbao-cluster-secrets", kind = "ClusterProviderConfig"}}, "${_a}"
    _g = render.render({name = "hv-b", requested_by = "user:default/biff", owner = "group:default/hill-valley", management_cluster = "machinery", provider_config = "minio-labda"})[0].spec.access[0]
    assert _g.vault.path == "groups/hill-valley/hv-b" and _g.vault.providerConfigRef.name == "openbao-cluster-secrets", "${_g}"
    assert "providerConfigRef" not in render.render({name = "dev-b", requested_by = "user:default/mcfly", management_cluster = "machinery-labul"})[0].spec.access[0].vault
}

# No vault: off by parameter (also as the -D string), an owner of another kind, no owner
# at all, or no user (then there is no access entry).
test_vault_off = lambda {
    _dev = {name = "dev-b", requested_by = "user:default/mcfly", management_cluster = "machinery-dev"}
    assert "vault" not in render.render(_dev | {vault = "false"})[0].spec.access[0]
    assert "vault" not in render.render(_dev | {vault = False})[0].spec.access[0]
    assert "vault" not in render.render(_dev | {owner = "component:default/x"})[0].spec.access[0]
    assert "vault" not in render.render({name = "dev-b", management_cluster = "machinery-dev"})[0].spec.access[0]
    assert "access" not in render.render(_dev | {user = False})[0].spec
}

# Clusters that read the bucket (stuttgart-things#5615, 0.9.0): one entry
# per cluster after the writer, keys only for that cluster in Vault at
# clusters/<cluster>/<bucket>; read-only by default.
test_clusters_read = lambda {
    _acc = render.render({name = "k10-m", requested_by = "user:default/sthings", management_cluster = "machinery-labul", clusters = "apps-dev, oidc-test1"})[0].spec.access
    assert [a.name for a in _acc] == ["writer", "apps-dev", "oidc-test1"], "${_acc}"
    _a = _acc[1]
    assert _a.scope == "custom" and _a.user == True, "${_a}"
    assert "s3:GetObject" in _a.rawPolicy and "s3:PutObject" not in _a.rawPolicy and "s3:DeleteObject" not in _a.rawPolicy
    assert "arn:aws:s3:::k10-m/*" in _a.rawPolicy
    assert _a.connectionSecret == {name = "k10-m-apps-dev", namespace = "default"}, "${_a}"
    assert _a.vault == {mount = "minio-buckets", path = "clusters/apps-dev/k10-m"}, "${_a}"
}

test_clusters_write_and_list_param = lambda {
    _a = render.render({name = "k10-m", management_cluster = "machinery-dev", clusters = ["apps-dev"], cluster_access = "write"})[0].spec.access
    # no owner: no Vault for the writer, the cluster entry still has it
    assert "vault" not in _a[0] and _a[1].scope == "bucket" and "rawPolicy" not in _a[1], "${_a}"
    assert _a[1].vault.path == "clusters/apps-dev/k10-m"
}

# Without a writer user: the cluster entries alone.
test_clusters_without_user = lambda {
    _a = render.render({name = "k10-m", management_cluster = "machinery-dev", user = "false", clusters = "apps-dev"})[0].spec.access
    assert [a.name for a in _a] == ["apps-dev"], "${_a}"
}

# LabDA: the cluster entries write through the OpenBao provider config too.
test_clusters_labda_openbao = lambda {
    _a = render.render({name = "k10-m", management_cluster = "machinery", provider_config = "minio-labda", clusters = "apps-dev"})[0].spec.access
    assert _a[1].vault.providerConfigRef.name == "openbao-cluster-secrets", "${_a}"
}

test_no_clusters_unchanged = lambda {
    assert len(render.render({name = "k10-m", management_cluster = "machinery-dev", clusters = ""})[0].spec.access) == 1
}

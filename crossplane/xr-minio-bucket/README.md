# XR-MINIO-BUCKET

KCL module for **MinIO bucket orders**: the `MinioBucket` XR
(`storage.stuttgart-things.com/v1alpha1`) of crossplane-configurations
`storage/minio`, as claim-machinery-api renders it for machinery-order-service
and the claims CLI (stuttgart-things/stuttgart-things#4822).

It writes the same XR as the hand-written buckets in
`clusters/labda/vsphere/machinery-xrs/minio-*.yaml`; `tests/` renders it
against them (see [Tests](#tests)).

ClaimTemplate: [`templates/minio-bucket.yaml`](templates/minio-bucket.yaml),
`orderRoles: [backstage-platform, backstage-developer, order-bucket]`. The
template carries no role profiles (see [Role profiles](#role-profiles)).

## Output

One `MinioBucket` (cluster-scoped, so no namespace), named after the bucket:

| | |
|---|---|
| `metadata.labels`, `metadata.annotations` `stuttgart-things.com/order-id` | when `order_id` is set |
| `stuttgart-things.com/management-cluster` | `management_cluster` (set by the order service; the template has no default, a direct `kcl run` falls back to `machinery`) |
| `stuttgart-things.com/source-path` | `source_path`, default `<orders directory>/minio-<name>.yaml` |
| `stuttgart-things.com/requested-by` / `owner` | `requested_by` (`identity: user`) / `owner` (`identity: owner`, default = orderer) |
| `kustomize.toolkit.fluxcd.io/prune: disabled` | always: orders are deleted file first, then the XR |
| `spec.providerConfigRef.name` | `provider_config` |
| `spec.bucketName` | `name` |
| `spec.deletionPolicy` | `deletion_policy`, **always written**, also the default `Orphan` |
| `spec.access` | with `user` (default): one entry `writer`, `scope: bucket`, keys in Secret `default/<name>` |
| `spec.access[0].vault` | with `vault` (default) on `machinery-labul`/`machinery-dev`/`machinery` and an owner `user:…/<name>` or `group:…/<team>`: `{mount: <vault_mount>, path: users/<name>/<bucket>}` (or `groups/<team>/…`), on `machinery` plus `providerConfigRef: openbao-cluster-secrets` (storage/minio v0.3.0+) |

Orders directories: `machinery` → `clusters/labda/vsphere/machinery-orders-xrs`,
`machinery-labul` → `clusters/labul/proxmox/machinery-labul-orders-xrs`,
`machinery-dev` → `clusters/labul/proxmox/machinery-dev-orders-xrs`. Another
management cluster needs `source_path` (machinery-order-service always sets it
from the ManagementCluster's `ordersPath`).

## Keys in Vault

From 0.6.0, a user-owned bucket on LabUL's management clusters also gets its
writer's keys in Vault: `access[0].vault` makes the Composition
(crossplane-configurations `storage/minio` v0.3.0+) compose a `VaultSecretSet`.
That set copies the key Secret to `minio-buckets/users/<owner name>/<bucket>`
on the LabUL infra Vault, keeps it in sync and removes it with the XR. The
owner reads it after an OIDC login with role `developer` (stuttgart-things
`vault-minio-buckets`, policy `minio-buckets-owner`).

- **Where (0.8.0):** each lab into its own Vault (`VAULT_CLUSTERS`), where
  the owner's name is the same person as in that Vault's OIDC login:
  `machinery-labul` and `machinery-dev` into the LabUL infra Vault (XRD
  default `vault-cluster-secrets`), LabDA's `machinery` into the LabDA
  OpenBao (`providerConfigRef` `openbao-cluster-secrets`; stuttgart-things
  `openbao-minio-buckets`, login through LabDA's ZITADEL). Before 0.8.0
  LabDA kept the Secret only.
- **Team owners (0.7.0):** an owner `group:default/<team>` gets
  `minio-buckets/groups/<team>/<bucket>`. The team's members read it after the
  same OIDC login: ZITADEL puts their `backstage-team-<team>` roles into the
  claim `vault_groups`, and `vault-minio-buckets` binds the external Vault group
  `team-<team>` (policy `minio-buckets-team-<team>`). A team missing from that
  root's `teams` list is readable by admins only.
- **Off:** with `vault: false`, an owner that is neither a user nor a group,
  or `user: false`.
- **Usage text:** it names the entry, a Vault link and `vault`/`vals`
  commands. The ManagementCluster's `spec.usageValues` `vault.addr` turns
  this on, and machinery-order-service needs `.order.ownerKind`/`ownerName`
  (v0.29.0+). Without them the text names the Secret, as before.

## Clusters (0.9.0)

`clusters` (comma-separated cluster names) orders the bucket *for* clusters
as well (stuttgart-things#5615): one more `access` entry per cluster, named
after it, with its own MinIO user `<bucket>-<cluster>` and key Secret
`<secret_namespace>/<bucket>-<cluster>` on the management cluster, copied to
`<vault_mount>/clusters/<cluster>/<bucket>` in the lab's Vault. The cluster's
External Secrets read it through a ClusterSecretStore scoped to its own
`clusters/<cluster>/` (policy `minio-buckets-cluster-<cluster>` in
stuttgart-things `vault-minio-buckets`).

- One user per cluster: one cluster can be revoked alone, and the MinIO audit
  names it.
- `cluster_access: read` (default): `s3:GetObject`, `s3:ListBucket`,
  `s3:GetBucketLocation` only (`scope: custom`), e.g. a restore or migration
  target. `write`: every operation on the bucket (`scope: bucket`).
- Needs a management cluster in `VAULT_CLUSTERS`; the render refuses
  otherwise, and a cluster name that repeats or equals `access_name`.
- Independent of `user` and `vault`: `user: false` gives the cluster entries
  alone.
- The usage text shows the ExternalSecret and, since 0.9.1, how a pod
  trusts the lab CA of the MinIO endpoint: ConfigMap `cluster-trust-bundle`
  (trust-manager) mounted, `AWS_CA_BUNDLE` pointing at `trust-bundle.pem`.
  Without it aws-cli fails with `CERTIFICATE_VERIFY_FAILED` (found in the
  #5615 acceptance on apps-dev).
- Who may order a bucket for which cluster is not decided here (an open
  machinery-order-service rule); the profile can narrow `clusters` per role.

## ProviderConfig

`provider_config` names the provider-minio ProviderConfig on the management
cluster, i.e. the MinIO the bucket is created on. Since 0.4.0 the template
offers a free name (a DNS-1123 subdomain, no `enum`, no `enumWhen`) with
the conventional default `minio`: which ProviderConfigs exist on which management
cluster, and which MinIO a name means, is deployment-specific. A deployment
limits it per role in its claim-machinery-api profile file, e.g.
`provider_config: {enum: [<name>, ...], default: <name>}` (see
[Role profiles](#role-profiles)). The module checks only the name; a name
that does not exist on the management cluster fails in Crossplane, not here.
An order or a direct `kcl run` without `provider_config` renders `minio`;
an order for another MinIO names it explicitly.

## Role profiles

The ClaimTemplate carries **no** `spec.profiles` (removed in 0.3.0). Role
profiles -- what a non-admin role may order -- name deployment-specific values
(management clusters, orders paths, ProviderConfigs), so they belong in the
profile file of the claim-machinery-api that serves the template, not in this
shared module. Since claim-machinery-api v0.45.0 a template entry there can be
an object that pins the template and brings its own profiles, which replace the
template's:

```yaml
templates:
  - source: https://raw.githubusercontent.com/stuttgart-things/kcl/xr-minio-bucket-<version>/crossplane/xr-minio-bucket/templates/minio-bucket.yaml
    name: minio-bucket
    profiles:
      - roles: [<role>]
        parameters:
          management_cluster: {enum: [<cluster>], default: <cluster>}
          provider_config: {enum: [<providerconfig>], default: <providerconfig>}
          source_path: {pattern: '^<orders-dir>/[a-z0-9-]+\.yaml$'}
          order_id: {pattern: '^ord-[0-9a-f]{12}$'}
```

Values the order service sets itself (`management_cluster`, `source_path`,
`order_id`) should be limited by `enum` or `pattern`, never `fixed`
(claim-machinery-api replaces a non-admin's value for a fixed field).

**A deployment that lists this template as a plain URL entry, without
profiles of its own, serves the full template to every role in `orderRoles`.**
To refuse non-admin roles that no profile covers, enable
`AUTH_REQUIRE_ROLE_COVERAGE` (claim-machinery-api v0.46.0+, see its README,
"Role coverage").

## Teardown: what is deleted

Crossplane itself only knows `deletionPolicy: Delete | Orphan` on a managed
resource. The XRD's `deletionPolicy` (`Orphan | DeleteIfEmpty | DeleteAll`) is
mapped by the Composition (crossplane-configurations
`storage/minio/apis/composition.yaml`) and provider-minio v0.4.5:

| XR `deletionPolicy` | composed `Bucket` | effect on deleting the XR |
|---|---|---|
| `Orphan` (default) | `deletionPolicy: Orphan`, no `bucketDeletionPolicy` | crossplane-runtime v1.18 `ShouldDelete()` is false → no external delete; the finalizer goes, **bucket and objects stay on the MinIO** |
| `DeleteIfEmpty` | `deletionPolicy: Delete`, `bucketDeletionPolicy: DeleteIfEmpty` | provider-minio `Delete()` (operator/bucket/delete.go) skips the object sweep (only `DeleteAll` runs it) and calls `RemoveBucket`. MinIO refuses a bucket with objects (`BucketNotEmpty`): the error keeps the finalizer, the Bucket MR stays and retries, **no object is deleted**. An empty bucket is removed |
| `DeleteAll` | `deletionPolicy: Delete`, `bucketDeletionPolicy: DeleteAll` | every object is removed, then the bucket. **This module refuses it**; write such an XR by hand |

In every case the Composition composes `Policy` and `User` with
`deletionPolicy: Delete`: they are access, not data, and go with the XR. The key
Secret (`default/<name>`) is the User's connection secret; crossplane-runtime
leaves it to Kubernetes garbage collection through its controller
ownerReference to the User, so it goes when the User is gone.

So after a teardown of an order with `DeleteIfEmpty` and an empty bucket
nothing is left: no bucket, no policy, no user, no Secret. With `Orphan` the
bucket (and its data) stays on the MinIO by design and has to be removed there
if it is really unwanted.

## Refusals

- `deletion_policy` other than `Orphan` / `DeleteIfEmpty` (`DeleteAll` named explicitly)
- `provider_config` that is not a Kubernetes object name (DNS-1123 subdomain)
- `name` not 3-50 of `a-z0-9-` (S3 allows 63; 50 is machinery-order-service's limit for the order file name, so claims and the service accept the same names) starting and ending alphanumeric, or starting with `xn--` / `sthree-`
- an unknown management cluster without `source_path`

## Run

```bash
kcl run oci://ghcr.io/stuttgart-things/xr-minio-bucket --tag 0.1.0 \
  -D name=my-bucket -D requested_by=user:default/me -D order_id=ord-0123456789ab
```

## Tests

```bash
kcl test ./...
```

- `tests/golden_test.k`: renders against copies of hand-written XRs from
  stuttgart-things (`tests/testdata/`, verbatim at `132f474c5`):
  `labda-infra-zitadel-backup` and `labul-infra-zitadel-backup`
  (`minio-zitadel-backup.yaml`) and `homerun2-visuals` without its
  `bucketPolicy`. Identical except that the module writes the default
  `deletionPolicy: Orphan` and no `metadata.namespace` (the hand-written ones
  carry a `namespace: default` that a cluster-scoped XR ignores).
- `tests/refusals_test.k`: every refusal above, and the allowed combinations.
- `tests/template_test.k`: the template's `orderRoles`, and that it carries
  no `spec.profiles`.

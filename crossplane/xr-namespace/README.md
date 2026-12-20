# XR-NAMESPACE

KCL module for the `ManagedNamespace` XR (`resources.stuttgart-things.com/v1alpha1`),
which declaratively creates/adopts a `Namespace` on a target cluster via the
[`namespace` Crossplane Configuration](../../../crossplane/crossplane-configurations/k8s/namespace).

## Templates

| Template | Description |
|---|---|
| `minimal`   | Simplest option - just a namespace `name` and a target cluster (`providerConfig`). |
| `annotated` | `name` + target cluster + a generic, user-defined `annotations` map applied to the Namespace. |

```bash
# minimal - just a name and a target cluster
kcl run oci://ghcr.io/stuttgart-things/xr-namespace --tag 0.4.1 \
  -D templateName=minimal -D name=team-alpha -D providerConfig=in-cluster
```

```bash
# annotated - generic annotations as a comma-separated key=value string.
# Reproduces the Harvester `vms` case (assign the namespace to the Rancher
# "Default" project so the UI lists the VMs running in it):
kcl run oci://ghcr.io/stuttgart-things/xr-namespace --tag 0.4.1 \
  -D templateName=annotated -D name=vms -D providerConfig=harvester \
  -D annotations='field.cattle.io/projectId=c-cxgxd:p-sfgv4'
```

The `annotations` parameter is a comma-separated `key=value` string, e.g.
`field.cattle.io/projectId=c-cxgxd:p-sfgv4,owner=team-x`. It is a string (not an
object) on purpose: the claim-machinery API renders OCI modules via `kcl -D
key=value` and cannot round-trip object params, so a string is parsed in
`main.k` instead. `providerConfig` is free text (no fixed enum) so profiles can
target a ProviderConfig that isn't in the common list.

## Who may order, and reserved names (0.4.0)

Both ClaimTemplates carry `orderRoles: [backstage-platform,
backstage-developer, order-namespace]`; admins may always order. Which
clusters (`providerConfig`) a role may pick belongs in the deploying
claim-machinery-api's profile file, not in this module.

The Composition **owns** the Namespace (`managementPolicies: ['*']`): an
existing Namespace of the same name is taken over, and deleting the XR --
every teardown -- deletes the Namespace with all its contents. So `main.k`
refuses names that belong to the cluster itself, for every caller
([`guard/guard.k`](guard/guard.k)): `default`, `local`, `kube-system` and the
other system namespaces, the prefixes `kube-`, `cattle-`, `fleet-`,
`rancher-`, `harvester-`, `longhorn-`, Rancher's `c-`, `p-`, `u-`, `user-`, and
anything ending in `-system`.

It does **not** refuse another team's namespace: this module cannot know
which exist. That stays the reviewer's check in the order's pull request
(the platform usage part says so).

## Order metadata parameters (0.4.1)

machinery-order-service sends `order_id`, `management_cluster`, `source_path`
and `requested_by` with every order, and `main.k` writes them onto the XR.
Both templates declare them as hidden parameters (`requested_by` with
`identity: user`): claim-machinery-api lets a caller with a role profile send
only the template's parameters, so without the declarations every
non-admin order through the order service failed with `not a parameter of
this template` (machinery-order-service#112).

## Usage text

`spec.usage` (everyone who may see the order): the namespace, the target
cluster, `kubectl`, and that a teardown deletes everything in it.
`spec.platformUsage` (admins, `USAGE_PLATFORM_ROLES`; machinery-order-service
v0.28.0+, claim-machinery-api v0.51.0+): the XR, the Composition's takeover
and the teardown check.

## Tests

`kcl test ./...`: `guard/guard_test.k` (reserved and allowed names),
`tests/template_test.k` (orderRoles, usage parts, tag = kcl.mod version).

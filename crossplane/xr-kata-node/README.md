# XR-KATA-NODE

KCL module for **Kata node orders**: the `KataNode` XR of crossplane-configurations
`machinery/kata-node`, as claim-machinery-api renders it for
machinery-order-service and the claims CLI
(stuttgart-things/crossplane-configurations#616, ADR 0010 step 2).

ClaimTemplate: [`templates/kata-node.yaml`](templates/kata-node.yaml),
`orderRoles: [backstage-platform]`.

## Parameters

| Parameter | Default | |
|---|---|---|
| `name` | required | host name, starts with the cluster's name: `kata-labul-2` |
| `cluster` | `kata-labul` | the cluster that gets the node |
| `owner` | the platform team | |

`requested_by`, `order_id`, `management_cluster` and `source_path` are set by the
services.

Size, template, tags and the RKE2 server of a cluster are in `CLUSTERS` in
[`render/render.k`](render/render.k). The size is not a parameter: the order
service's capacity pool adds a fixed amount per node.

## What an order needs besides this module

- kata-node and Kata's CronJob (`KATA_RECONCILE: "true"`) on the cluster
- the profile entry and `KataNode` in `allowedKinds` of the ManagementCluster
- **a lifetime rule `default: 0s` for the template `kata-node`.** Without one, the
  node gets the default of 7 days and is then torn down with its micro-VMs
- `KataNode` in machinery's watch set (stuttgart-things/flux
  `cicd/machinery/watch-config.yaml`)

## Tests

```bash
kcl test ./...
```

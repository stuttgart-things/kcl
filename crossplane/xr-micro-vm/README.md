# XR-MICRO-VM

KCL module for **micro-VM orders**: the `MicroVM` XR of crossplane-configurations
`machinery/micro-vm`, as claim-machinery-api renders it for
machinery-order-service and the claims CLI
(stuttgart-things/crossplane-configurations#616).

ClaimTemplate: [`templates/micro-vm.yaml`](templates/micro-vm.yaml),
`orderRoles: [backstage-platform, backstage-developer]`.

## Parameters

| Parameter | Default | |
|---|---|---|
| `name` | required | 3-40 characters `a-z 0-9 -` |
| `size` | `S` | `S` or `M`; on `kata-labul` only `S`, for admins as well (its disk is too small for M) |
| `allowed_hosts` | none | more host names to reach over HTTPS, separated by commas. The only parameter an order may change later |
| `owner` | the orderer | the one user who may log in. A team is refused |
| `cluster` | `kata-labul` | hidden: where it runs |
| `runtime_class` | `kata` | hidden: the Kata RuntimeClass there |

`requested_by`, `order_id`, `management_cluster`, `source_path` and
`environment_config` are set by the services.

`kata-labul` is the LabUL cluster with Kata (stuttgart-things/stuttgart-things#5771).
The lab's claim-machinery-api
profile should pin both for everyone but admins.

## What an order needs besides this module

- the profile entry and `MicroVM` in `allowedKinds` of the ManagementCluster
- a lifetime rule for the template `micro-vm` (planned: 48h, at most 168h)
- `MicroVM` with `spec.allowedHosts` in `hack/claim-change.py` of
  stuttgart-things/stuttgart-things, which checks every change pull request
- `MicroVM` in machinery's watch set (stuttgart-things/flux
  `cicd/machinery/watch-config.yaml`) with the info fields `URL`
  (`status.url`) and `Message` (`status.message`), which the usage text shows

## Tests

```bash
kcl test ./...
```

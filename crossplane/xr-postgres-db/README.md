# XR-POSTGRES-DB

KCL module for **Postgres database orders**: the `PostgresDB` XR of
crossplane-configurations `database/postgres-db`, as claim-machinery-api renders
it for machinery-order-service and the claims CLI
(stuttgart-things/crossplane-configurations#604).

ClaimTemplate: [`templates/postgres-db.yaml`](templates/postgres-db.yaml),
`orderRoles: [backstage-platform, backstage-developer, order-database]`.

## Parameters

| Parameter | Default | |
|---|---|---|
| `name` | required | 3-40 characters `a-z 0-9 -`. Database and user get it with `_` instead of `-` |
| `cluster` | `shared` | shared Postgres cluster, see below |
| `app_namespace` | `postgres-<name>` | where the app finds its credentials, as `postgres-<name>`; created if missing. Namespaces of the cluster itself are refused |
| `connection_limit` | `20` | 5, 10, 20 or 50. The only parameter an order may change later |
| `deletion_policy` | `Orphan` | what a teardown does: `Orphan` keeps database and password for the same owner, `Delete` drops both. A lab profile may preselect `Delete` (LabUL does, for everyone but admins) |
| `owner` | the orderer | who may read the password, and who gets a left-behind name back |

`requested_by`, `order_id`, `management_cluster` and `source_path` are set by the
services.

## Clusters

`POSTGRES_CLUSTERS` in [`render/render.k`](render/render.k) says which shared
clusters exist per management cluster, and where they run. Today: `shared` on
`apps-dev`, ordered through `machinery-labul`. A new one goes there **and** into
the template's `enum`; a test compares the two.

The XR is named `<prefix>-<name>` (`apps-dev-<name>`), like the hand-written pilot.
The fleet repo allows one file per XR, so a database that has an order cannot be
ordered twice.

## Changing the connection limit

The change pull request is checked by `hack/claim-change.py` in
stuttgart-things/stuttgart-things, which has the same list of limits. Change both.

## Usage text

Host, Vault path and backup retention come from `.live.info`: the `infoFields` of
`PostgresDB` in machinery's watch set (stuttgart-things/flux
`cicd/machinery/watch-config.yaml`).

The pgAdmin section appears when the ManagementCluster has the `usageValues` key
`<target cluster>.pgadmin` with the address, e.g. `apps-dev.pgadmin`.

## Tests

```bash
kcl test ./...
```

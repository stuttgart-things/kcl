# xplane-platform

`function-kcl` module for the
[`platform`](https://github.com/stuttgart-things/crossplane-configurations/tree/main/bootstrap/platform)
Crossplane Configuration — the umbrella that assembles a cluster's platform from
the bootstrap building blocks.

## What it emits

| Child XR | Configuration | When |
|---|---|---|
| `FluxInit` | [flux-init](https://github.com/stuttgart-things/crossplane-configurations/tree/main/bootstrap/flux-init) | `spec.fluxInit.enabled` (default true) |
| `FluxApps` | [flux-apps](https://github.com/stuttgart-things/crossplane-configurations/tree/main/bootstrap/flux-apps) | any enabled entry in `spec.apps` |
| `Workspace` (opentofu) | — | `spec.clusterSecrets.enabled` — the cluster's own secrets in Vault |

Plus the XR status: the resolved `shared` contract and per-component readiness.

## Why it exists

stuttgart-things/flux publishes **one OCI artifact per app**, so a Flux source
name and an app are the same fact. Deploying one by hand means adding an
`OCIRepository` to a `FluxInit` **and** referencing it by name in a `FluxApps` —
two objects, one hand-maintained string, nothing validating it until a
Kustomization stalls.

Here, one toggle produces both:

```yaml
spec:
  clusterName: kind1
  apps:
    dapr:
      components:
        template-execution:
          # requires GITHUB_TOKEN / BACKSTAGE_AUTH_TOKEN / REDIS_PASSWORD —
          # either point at a Secret as here, or set enabled: false
          substituteFrom:
            - kind: Secret
              name: dapr-backstage-template-execution-vars
```

→ an `OCIRepository` named `dapr` on the FluxInit child, **and** a
`dapr-control-plane` + `dapr-template-execution` Kustomization pair on the
FluxApps child, each with `sourceRef: {kind: OCIRepository, name: dapr}` and
`dependsOn` rewritten to the emitted names.

App definitions come from
[`xplane-flux-catalog`](../xplane-flux-catalog/) — structural facts only.

## Layout

```
logic.k        pure functions — every rule, no option("params")
main.k         render entry point: params in, items out
logic_test.k   unit tests (`kcl test`)
```

The split is the point: platform's logic used to be inline in the Composition,
where it could not be tested at all.

## Rules

| Rule | Enforced |
|---|---|
| apps enabled while `fluxInit.enabled: false` | rejected — fluxInit creates the sources apps reference |
| a component depending on a **disabled** sibling | rejected, naming the offenders — it would otherwise sit in `DependencyNotReady` forever |
| unknown app name | rejected by the catalog |
| a dependency's app is not enabled | rejected, naming what to add: `trust-manager-install depends on cert-manager:install, but app 'cert-manager' is not enabled — add it to spec.apps`. Deliberately **not** auto-enabled: a toggle that silently installs artifacts you did not list gets confusing with transitive chains, and conflicts with disable-prunes |
| a dependency's component is disabled | rejected the same way |
| catalog `optional` components | not deployed unless the XR enables them explicitly |
| required substitution variable not supplied, and **no** `substitutionSources` entry declares where it could come from | rejected — Flux substitutes empty strings rather than failing, so this would deploy silently broken. Satisfied by `substitute` keys, or skipped when the component carries a `substituteFrom` (resolved at build time, not statically checkable) |
| required substitution variable not supplied, but a `substitutionSources` entry declares one | **the component is deferred**, not rejected — see below |
| disabling an app | prunes it — the entry stops being emitted, and flux-apps' Objects use `managementPolicies: ["*"]`, so the Kustomization and its workload are removed |

### Deferring, not aborting

A required variable that nothing supplies is one of two very different things,
and treating them alike made some apps impossible to enable at all
([crossplane-configurations#277](https://github.com/stuttgart-things/crossplane-configurations/issues/277)):

- **no source declared** — nothing will ever supply it. A typo or a missing
  decision. Fatal, by name, at render time.
- **a source declared** — the platform *can* discover it, just not yet. The
  status it reads is produced by this same Composition, so on the reconcile that
  enables both halves it is legitimately absent.

The second used to be fatal too, which deadlocked: enabling
`vaultIssuer.additionalAuths[eso]` and `apps.external-secrets` in one step
aborted the render **before** it emitted the `VaultK8sAuth` the app was waiting
for. Nothing converged, and because a failed render emits nothing, every
*unrelated* component stopped reconciling with it. Only a second, manual apply
escaped it.

Now such a component is held back — **alone**, not with its siblings. That
distinction is the point: `external-secrets/install` deploys the operator on the
very reconcile that `external-secrets/cluster-store-vault` waits through, and
the store needs a CRD that operator owns anyway.

Held-back components are listed on the XR:

```yaml
status:
  components:
    fluxApps:
      pendingSubstitutions:
        - "external-secrets-cluster-store-vault: VAULT_K8S_AUTH_MOUNT_PATH"
```

They are absent from `appCount`, so without that list an app enabled on the XR
would simply not appear anywhere — indistinguishable from being ignored. The
list is expected to empty out on its own; one that stays put names both the
variable and the component that wants it.

## Bound ServiceAccounts for the additional Vault auths

A Kubernetes-auth role binds a ServiceAccount **by name**, and Vault creates
nothing. On homerun2-test1 `external-secrets/eso` came from hand-written
Terraform, so a cluster built from an XR ended up with a mount and a role bound
to an identity that did not exist — the ClusterSecretStore then fails at login,
with the same shape as the missing `certmanager` SA in
[crossplane-configurations#435](https://github.com/stuttgart-things/crossplane-configurations/issues/435).

```yaml
vaultIssuer:
  additionalAuths:
    - name: eso
      boundServiceAccountNames: [eso]
      boundServiceAccountNamespaces: [external-secrets]
      createServiceAccounts: true     # ← composes external-secrets/eso
      tokenPolicies: [read-all-secrets]
```

Opt-in per auth, deliberately: cert-manager's auth binds the **chart's own**
ServiceAccount, and composing a second one beside it would be wrong.

The namespace is adopted rather than owned (`managementPolicies: [Observe,
Create]`): external-secrets normally arrives with its own Argo CD app, and
creating it only when it is missing is what keeps the ServiceAccount from
erroring in a retry loop until that app shows up.

## An auth on another Vault, and the cluster's own KV mount (0.26.0)

**Reviewer token (≥ 0.28.0).** With `autoReviewer` an Object reads the target's token into its connection Secret `<platform>-reviewer-conn`; the module itself never sees it. Up to 0.27.0 the module copied it out of an Object's status into another Object's spec, so whoever could read Objects could read the token, and provider-kubernetes with `--sanitize-secrets` would have taken the reviewer off every mount. On upgrade the old Secret `<platform>-reviewer` stays until no `VaultK8sAuth` names it. The Object that creates the token Secret still shows it in its status; `--sanitize-secrets` redacts that.

LabDA runs two Vaults: cert-manager signs from the PKI Vault, External Secrets reads from an OpenBao (crossplane-configurations#508 point 6). A `VaultK8sAuth` drives one Vault through one provider config, so an `additionalAuths` entry that names a **different** `vaultProviderConfigRef` gets a `VaultK8sAuth` of its own — one per foreign provider config, named `<platform>-vault-auth-<providerConfig>`. It needs its own `vaultAddr` (published as the address consumers log in to) and `authProvider: provider-vault`; the OpenTofu path drives every auth with one AppRole Secret and cannot aim two apart. Both are render failures, not silent fallbacks. `status.components.vaultIssuer.auths` merges every `VaultK8sAuth`'s auths, so `auths.eso.mountPath` reads the same whichever Vault it lives on.

`ownKvMount: true` on an auth composes the cluster's **own** KV v2 mount — named after the cluster, never chosen — plus a policy `xp-<cluster>-<auth>-own` that reads it whole, and appends that policy to the auth's `tokenPolicies`. It exists because `vault/vault-k8s-auth` builds policies from subtrees (`own`, `_shared`) and cannot grant a whole mount, while LabDA keeps a cluster's entries at the top of its mount (`<cluster>/data/backstage`). The mount is adopted by path and **never deleted** (`managementPolicies` without `Delete`), so a teardown keeps the secrets; the policy has a full lifecycle. Both use the auth's provider config, so the AppRole behind it needs `sys/mounts/*` without delete and `sys/policies/acl/xp-*` — see stuttgart-things `sthings-infra/openbao-approles`. `ownKvProviderConfigRef` (≥ 0.27.0) moves just the mount and its policy to another provider config while the auth stays where it is — LabUL keeps the `eso` auth on the issuer's AppRole and creates own mounts through `vault-cluster-eso` (AppRole `cluster-eso-provisioner`, stuttgart-things#5016 A2). It needs `ownKvMount`.

An order that uses neither field renders byte-identically to 0.25.0.

## Cluster-owned secrets in Vault

The values that belong to the **cluster** rather than to an app — the Grafana
admin, the Alertmanager webhook token. They were seeded by hand, survived no
teardown and were reconciled by nothing
([#438](https://github.com/stuttgart-things/crossplane-configurations/issues/438),
decision 5.5).

```yaml
clusterSecrets:
  enabled: true                       # opt-in; vaultAddr falls back to vaultIssuer's
```

That is sufficient: the defaults write exactly what
`infra/kube-prometheus-stack/secrets` reads out of `observability/<cluster>` —
`grafana-admin-user` and a generated `grafana-admin-password`. Everything is
overridable:

```yaml
clusterSecrets:
  enabled: true
  vaultAddr: https://vault.infra.sthings-vsphere.labul.sva.de
  mount: observability                # the ONLY mount a cluster build may seed
  path: my-cluster                    # default: clusterName
  credentialSecret: vault-cluster-secrets-writer   # terraform.tfvars on the mgmt cluster
  generate:
    - {key: grafana-admin-password, length: 32}
  data:
    grafana-admin-user: admin
```

Three things worth knowing:

- **One mount.** `observability` is the only one the credential reaches
  (`observability/data/+` — one path segment). The app-owned sets stay
  Terraform: a credential that can write those is a credential that can rewrite
  an app's database password.
- **Generated values live in the Workspace's tfstate**, a Secret on the control
  plane. The same exposure `VaultK8sAuth` already carries for its AppRole
  credentials; accepted as such.
- **Destroy deletes every version** (`delete_all_versions`), so the next cluster
  of the same name does not read the old password.

**The Alertmanager webhook token is not generated** (it was in 0.23). It is the
omni-pitcher's `AUTH_TOKEN` on platform-sthings, identical on every cluster — a
generated one synced cleanly on rancher-join-test5 and would have made every
alert a 401. It lives once in `observability/_omni-pitcher`, and the stack reads
it from there.

Passwords are alphanumeric on purpose: they travel through Helm values, a URL
query and a file an Alertmanager config reads back, each with its own quoting
rules — and 32 alphanumeric characters carry more entropy than 16 with
punctuation.

## Overrides

```yaml
apps:
  dapr:
    version: v1.17.0                    # else catalog defaultVersion
    substitute: {DAPR_NAMESPACE: dapr-system}   # applied to all components
    components:
      control-plane: {enabled: false}
      template-execution:
        substitute: {FLUX_SOURCE_API_VERSION: v1}   # merged, wins
        substituteFrom:
          - kind: Secret
            name: dapr-backstage-template-execution-vars
```

`substituteFrom` is **component-scoped on purpose**. It resolves at *build* time
and a missing Secret fails the build, so an app-level one would break components
that do not need it.

## Gotchas found building this

- KCL does **not** interpolate `${}` inside `assert` messages — it prints the
  placeholder. Concatenate.
- A nested `all` comprehension does not capture the outer loop binding; flatten
  with a list comprehension instead.
- Schema instances must be explicit (`s.Component { ... }`) or a cross-package
  import fails even though in-module tests pass.

# xplane-cluster-catalog

Structural facts about the cluster shapes the stuttgart-things fleet builds: what a t-shirt `size` means, and how each Kubernetes distribution is installed.

Consumed by the `cluster` Configuration in [stuttgart-things/crossplane-configurations](https://github.com/stuttgart-things/crossplane-configurations) (issue #167 / #169), the same way [`xplane-flux-catalog`](../xplane-flux-catalog/) is consumed by `xplane-platform`.

## Why this exists

The knobs a cluster varies on were spread across three unrelated places, and the rules connecting them existed only as **prose comments**. The sharpest example, from `xrs/proxmoxvm/labul/kind1/remotecluster-u26-kind1.yaml`:

> This cluster already runs cilium (installed by `sthings.rke.k3s_cluster`, which must install it — the k3s config disables flannel and kube-proxy). A Platform XR for u26-kind1 must therefore leave `cni.enabled` off, or it would install a second CNI.

and its mirror image in `platform-kind-test1.yaml`, where `cni.enabled: true` is correct *because* the kind cluster is deliberately built without one. Two clusters, opposite settings, and the only thing preventing a mistake was that someone read the comment.

Here it is `cniOwnership`, and `platformCniEnabled(name)` derives the Platform setting from it. A unit test asserts the two are opposites.

## What it holds — and what it does not

**Structural facts only**: core counts, playbook names, var names, required inventory groups, CNI ownership. Environment-specific *values* — IPs, endpoints, Vault roles, credentials, template UUIDs — stay in the per-environment `EnvironmentConfig` or on the XR. Same line `xplane-flux-catalog` draws for apps.

## Sizes

Since 0.12.0 a `size` is the shape of **one node**. How many nodes a cluster gets is a separate number, the order's `nodes` (1, 3 or 5; default 1), combined through `getShape(size, nodes)`.

| size | vCPU | memory (MiB) | disk (GiB) |
|---|---|---|---|
| `small` | 2 | 4096 | 40 |
| `medium` | 4 | 8192 | 64 |
| `medium-mem` | 4 | 12288 | 100 |
| `large` | 8 | 16384 | 100 |

Values are a rounding of what the fleet actually runs, not new invention: `small` is the vspherevm XRD default, `large` matches `kind-test1` (sized for a kind cluster plus crossplane, flux and the app catalog on top). `medium-mem` is the per-node shape of the LabDA app cluster: medium's cores, more memory and disk for a workload platform on top.

All values are **strings** — both VM XRDs take strings, and emitting ints fails schema validation on the composed resource. A unit test enforces it.

### Deprecated aliases

| alias | equals | vCPU | memory | disk | nodes |
|---|---|---|---|---|---|
| `medium-ha` | `medium` × 3 | 4 | 8192 | 64 | 3 |
| `app-ha` | `medium-mem` × 3 | 4 | 12288 | 100 | 3 |

Until 0.11.0 a size carried the node count (`masters`) as well. The two multi-node names stay as **deprecated aliases** because `size` is immutable on the `cluster` XRD ([#172](https://github.com/stuttgart-things/crossplane-configurations/issues/172)) and a live order uses `app-ha` (labda-apps-test1). Each alias carries `aliasOf`, and a unit test asserts it is exactly its t-shirt times `masters`, so `size: medium-mem, nodes: 3` resolves to the same shape as `size: app-ha`. New orders write `size` + `nodes`; do not add aliases.

An alias combined with `nodes` is accepted only when the two agree (`app-ha` + `nodes: 3`); `app-ha` + `nodes: 1` fails with a message naming the replacement.

### Node count (`nodes`)

`getShape(size, nodes)` returns a `Size` whose `masters` is the node count (`nodes` 0 = the order did not set it: one node for a t-shirt, the alias's own count for an alias). Allowed counts are `nodeCounts = [1, 3, 5]` — odd, so etcd keeps quorum.

More than one node is buildable through the **rancher** entries only (`rancher-k3s`, `rancher-rke2` declare `multiNode = True`); every other distribution rejects it, because `assertShapeSupported()` refuses `masters > 1` unless the distribution declares `multiNode`. A unit test also asserts that only rancher entries may declare it — the consumer (`xplane-cluster` >= 0.26.0) composes extra nodes on the Rancher custom-node path only, so an ansible entry flipped to `multiNode` would build one VM for an order that asks for three.

What multi-node means there:

- **Every node carries all three roles** (etcd, control-plane, worker), so `k8sServiceHost: 127.0.0.1` in `cniDefaults` holds on each node: each runs its own API server. Worker-only nodes are future work — they need an API address every node can reach first.
- **Node 1 is the single-node path, unchanged**; it uploads the kubeconfig. Nodes 2..N join with `rancher_upload_kubeconfig: false`.
- **The API endpoint is node 1's address** ([crossplane-configurations#171](https://github.com/stuttgart-things/crossplane-configurations/issues/171)) — three etcd members, one address in the kubeconfig.
- **No resize** ([#172](https://github.com/stuttgart-things/crossplane-configurations/issues/172)): the `cluster` XRD makes `size` and `nodes` immutable.

There is **no three-node reference run yet** — the first order (the LabDA rke2 app cluster) is it; record it in `distributions/rancher_rke2.k`.

## Distributions

| | `k3s` | `kind` | `rke2` | `rancher-k3s` / `rancher-rke2` |
|---|---|---|---|---|
| provisioner | `ansible` | `ansible` | `ansible` | **`rancher`** |
| playbook | `sthings.rke.k3s_cluster` | `sthings.container.kind` | `sthings.rke.rke2_cluster` | `sthings.rke.rancher_register` (a **join**, not an install) |
| version pin | `k3s_k8s_version 1.35.1`, `k3s_release_kind k3s1` | `kind_version 0.31.0`, `kubectl_version 1.35.0` | `rke2_k8s_version 1.35.1`, `rke2_release_kind rke2r1` | none — Rancher owns the version |
| CNI ownership | `self` — the role installs cilium | `platform` — built deliberately without one | `self` — `rke2_cni: none`, the role installs cilium | `platform` — see below |
| inventory groups | `initial_master_node`, `additional_master_nodes`, `workers` | `all` | `initial_master_node`, `additional_master_nodes`, `workers` | `all` |
| cluster-name vars | — (`cluster_name` only) | `kind_cluster_name` | — (`cluster_name` only) | — (`cluster_name` only) |
| multi-node | no | no | no | **yes** — all-role nodes, Rancher custom-node path (0.11.0) |

Every var in the tables is load-bearing, with the incident history in the comments. Three worth repeating:

- **k3s `install_cilium: "true"` is mandatory.** The role's `k3s_config` default writes `flannel-backend=none`, `disable-kube-proxy=true` and `disable-network-policy=true` — k3s comes up deliberately without a CNI *and* without kube-proxy. With it false the cluster has no working pod network at all.
- **rke2 pins the pair the fleet runs, not the play's defaults.** `sthings.rke.rke2_cluster` defaults to `1.36.1` / `rke2r2`; every rke2 cluster in this fleet is on `1.35.1` / `rke2r1`. Shipping the default would pin a combination nobody here has ever booted. The entry was added only after a reference run on 2026-08-11 — an `AnsibleRun` on the u26-kind3 machinery cluster driving the play against a Proxmox VM, which produced `Ready control-plane,etcd v1.35.1+rke2r1` with cilium up. That rule ("no entry without a reference run") is enforced by `catalog_test.k`, not just stated here.
- **k3s's three inventory groups are not cosmetic.** `sthings.rke.deploy_configure_rke` branches on `groups['initial_master_node']` and `groups['additional_master_nodes']`; a flat `all+[...]` inventory fails with an undefined-group error. Empty groups render as header-only INI sections, which ansible registers as existing-but-empty — exactly what the role's `in groups[...]` tests need.

### Two rancher entries, one per server

`rancher-k3s` and `rancher-rke2` are the same entry except for
`machineGlobalConfig`, whose keys belong to the **server** Rancher provisions,
and k3s and rke2 do not share them:

| | `rancher-k3s` | `rancher-rke2` |
|---|---|---|
| no bundled CNI | `flannel-backend: none` + `disable-network-policy: true` | `cni: none` |
| no bundled ingress | `disable: [traefik, servicelb]` | `ingress-controller: none`, `disable: [rke2-traefik-crd, rke2-gateway-api-crd]` |
| no kube-proxy | `disable-kube-proxy: true` | `disable-kube-proxy: true` |

**An unknown key is ignored, not refused.** Building a k3s cluster with the rke2
entry therefore leaves flannel and traefik running: cilium cannot create
`cilium_vxlan` ("address already in use"), no pod reaches a ClusterIP, CoreDNS
cannot reach the API, `cattle-cluster-agent` cannot resolve Rancher, and the
cluster never registers — after looking healthy for ten minutes
([#282](https://github.com/stuttgart-things/kcl/issues/282)). The distribution
has to match the environment's `distro`; nothing checks it for you.

### `provisioner: rancher` — the cluster exists before any node does

`k3s`, `kind` and `rke2` are installed **onto** a VM the consumer already built. The rancher entries invert that: **Rancher creates the cluster**, publishes a node-registration command, and the playbook here *joins* a node into it and uploads that node's admin kubeconfig to Vault. So a consumer of this entry composes a `RancherCluster` XR first, waits for the Secret it publishes, and runs **one** stage instead of the distribution + kubeconfig pair.

Three facts drive everything else in the entry:

- **The CNI cannot come from Rancher, and not from the play either.** Every path Rancher offers runs through its proxy, and that proxy needs `cattle-cluster-agent` — an ordinary Deployment on the pod network. Without a CNI it stays `Pending` and the Rancher kubeconfig answers **403** (measured on `rancher-join-test4`). The cluster is reachable only through the node's own kubeconfig, which is why `cniOwnership` is `platform` and why `cniDefaults` carries `k8sServiceHost: 127.0.0.1` — the API server on the node itself, immune to a DHCP lease change on a single-node cluster.
- **rke2 is told to stay out of the network.** `cni: none`, `disable-kube-proxy: true` (cilium replaces it, and L2 announcements and Gateway API both require that), `ingress-controller: none` (traefik is rke2's default since v1.36; Cilium's Gateway replaces it), and the bundled Gateway API CRD chart disabled — it lands *after* the CNI and at rke2's pin (v1.5.1 on v1.36.4), pairing with neither cilium 1.19 (1.4.1) nor 1.20 (1.6.1). Both chart names are listed because it was renamed between rke2 versions.
- **No version is pinned here.** The Kubernetes version belongs to Rancher (`RancherCluster.kubernetesVersion`, or the EnvironmentConfig). A version var in this entry would be a second place for it to drift, so `catalog_test.k` exempts rancher entries from the version rule — explicitly, not by omission.

Reference run: `rancher-join-test4` on u26-kind3, 2026-09-15 — join clean, kubeconfig in Vault, cilium 1.19.6 through the node kubeconfig, and only then `cattle-cluster-agent` up and Rancher `Connected`. Then Argo CD registration with a clusterbook IP, a Vault-signed certificate, and an L2-announced LoadBalancer answering from another subnet ([#422](https://github.com/stuttgart-things/crossplane-configurations/issues/422), [#438](https://github.com/stuttgart-things/crossplane-configurations/issues/438)).

### The cluster name is not one var

`cluster_name` is what the consumer passes to every stage, but it is **not** a universal handle. `sthings.container.kind` never reads it: the cluster is named from `kind_cluster_name`, which the play defaults to `dev`. A `ClusterStack` asking for `kindstack-test` therefore built a kind cluster called `dev`, and the Platform's `Cni` child — whose `k8sServiceHost` defaults to `<clusterName>-control-plane` — aimed cilium at a container that was never created. With `kubeProxyReplacement: true` that is a **deadlock**, not a slow failure: cilium cannot fall back to the `10.96.0.1` VIP either, because nothing programs that VIP until cilium is up. All nodes stay `NotReady`, the operator crashloops, the agents sit in `Init:0/6` ([crossplane-configurations#232](https://github.com/stuttgart-things/crossplane-configurations/issues/232)).

So `clusterNameVars` names the extra keys that must carry the cluster name, and the consumer applies them to **every** stage — not just the distribution one. That second half is load-bearing: `sthings.container.upload_kubeconfig_vault` derives `kubeconfig_path` from `kind_cluster_name` as well, so before this field both plays independently defaulted to `dev` and agreed *by accident*. Setting the name in the distribution stage alone would have broken an upload that used to work.

With the name set, `kind_cluster_name == clusterName` and the `Cni` XRD's default becomes correct by construction — the fix is one fact, not two derivations kept in sync.

### Versions are pinned per distribution, not globally

Each distribution pins its own versions, and a test asserts that none is left unpinned. Unpinned meant real drift: a live build produced k3s **v1.36.1** while the hand-written XR this catalog replaces pins **1.35.1**, so two clusters from the same profile could differ by build date.

There is deliberately **no shared `kubernetesVersion` field**, because the two distributions do not pin the same thing:

- `k3s` pins **Kubernetes** (`k3s_k8s_version` + `k3s_release_kind`);
- `kind` pins the **kind binary** (`kind_version`) — its Kubernetes version follows from the node image that binary defaults to.

One field mapped onto both would be accurate for one and a lie for the other. If a per-cluster override is ever wanted, it belongs per distribution and only once *changing* it is supported — today a version change re-runs the install play against a live cluster, which is [#172](https://github.com/stuttgart-things/crossplane-configurations/issues/172) territory.

**`rke2` is deliberately absent.** The fleet runs multinode rke2 through ansible (`exec/labul/sthings-infra-rke2`), but no Crossplane path has ever built one, so an entry here would be a guess wearing the same clothes as a verified fact. Add it after a reference run — a unit test currently asserts its absence, so adding it forces updating that test in the same commit.

## The kubeconfig-upload stage

`kubeconfigStage` is shared across distributions and deliberately **separate** from the distribution playbooks. A completed Tekton `PipelineRun` is immutable, so folding the upload into the distribution run would mean re-running the whole cluster build — including `cilium install` against a live cluster — to redo an upload. A unit test asserts no distribution absorbs it.

> **Decided:** this per-stage split is option **A** of crossplane-configurations#168 — normalize both providers onto per-stage runs — chosen 2026-07-27, staggered: the `cluster` Configuration emits per-stage runs for both providers from the start, while `machinery/vspherevm`'s own combined-run path stays as it is for direct users. So `Distribution` needs no `staging` key.

## Profiles

Named Argo CD label sets selecting app platforms (decision 6.2 in
[crossplane-configurations#438](https://github.com/stuttgart-things/crossplane-configurations/issues/438)).

| profile | labels | annotation defaults |
|---|---|---|
| `network` | `network-platform`; **off:** `cert-manager-vault-pki`, `cilium-gateway-secondary` | — |
| `security` | `security-platform` | — |
| `storage-openebs` | `storage-platform`; **off:** `longhorn`, `nfs-csi-install`, `nfs-csi-storageclasses` | `storage-class: openebs-hostpath` for observability, homerun2 and cicd |
| `storage-longhorn` | `storage-platform`; **off:** `openebs`, `nfs-csi-install`, `nfs-csi-storageclasses` | `longhorn-default-class: true`; `storage-class: longhorn` for observability, homerun2 and cicd. Nodes need `sthings.baseos.longhorn_node`; replica count and UI route stay on the order |
| `observability` | `observability-platform` | — |
| `base` | `base-platform` | — |
| `kargo` | `cicd-platform`; **off:** `argo-rollouts`, `crossplane`, `dapr`, `kro`, `machinery`, `openebs`, `tekton` — Kargo is the one component the umbrella keeps | — · **appSecrets:** `kargo` |
| `workflows` | `cicd-platform`; **on:** `dapr`, `kro`, `dapr-workflows`, `template-execution`, `cluster-build-watch` — the dapr workflow workers (#3796) | — · **appSecrets:** `dapr-workflows` |
| `harbor` | `cicd-platform`; **on:** `harbor` | — · **appSecrets:** `harbor` |
| `zot` | `cicd-platform`; **on:** `zot` | — · **appSecrets:** `zot` |
| `argocd` | `cicd-platform`; **on:** `argocd` — a cluster's own Argo CD for Kargo stages (stuttgart-things#5364); issuer and root path are order annotations | — · **appSecrets:** `argocd` |
| `homerun2` | `homerun2-platform` | — · **appSecrets:** `homerun2` |
| `tabletennis` | `tabletennis-platform`; **on:** `storage-platform/cloudnative-pg` (schmetterpause's database; needs a storage profile for the umbrella) | — · **appSecrets:** `schmetterpause`, `zaehlwerk`, `tabletennis` |

The cicd component profiles (`workflows`, `harbor`, `zot`, `argocd`) only switch ON — never a `"false"`. Profiles merge last-wins, so a `"false"` in one would undo another's `"true"` depending on the order. Which of `cicd-platform`'s opt-out components stay off is the **order's** to state: create-cluster-stack writes every `cicd-platform/*` gate explicitly into `spec.rancher.argocd.labels`, which wins over every profile; a hand-written order must do the same. `harbor` and `zot` are alternatives (one registry per cluster).

`storage-openebs` and `storage-longhorn` are alternatives, never both: each switches the other's class off, so an order naming both gets no StorageClass at all.

Whether these labels still match what the AppSets select on is checked daily against stuttgart-things/argocd main by [`tests/lint/profile-gates.py`](../../tests/lint/profile-gates.py): a label no AppSet selects on (a gate renamed upstream) fails, and so does an opt-out gate an exclusive profile such as `kargo` leaves on.

The platform ApplicationSets are **opt-out** — an umbrella label turns every
component on unless it says `"false"`. So a profile is the umbrella plus what
cannot render on a ClusterStack-built cluster: the Platform owns the Vault
issuer, and a ClusterStack makes one clusterbook reservation, not two.

**`appSecrets`** names the `AppSecretProfile`s
([crossplane-configurations#464](https://github.com/stuttgart-things/crossplane-configurations/issues/464))
the workloads of a profile read. A list, not the profile's name: `tabletennis-platform`
is one Application shipping schmetterpause, zaehlwerk and the light-catcher, and each
of those declares its own secrets. `xplane-cluster` fetches exactly these, fails the
render when one is missing, and derives the stores, the eso policies, the
`…/secrets-config` gate and the `VaultSecretSet`s from them.

**Opt-in gates are rejected by the schema**
(`…/secrets-config`, `security-platform/external-secrets-stores`). They assert
that a Vault role can read a mount — only the stack that composes the role can
know that, so `xplane-cluster` derives them. No environment values either: no
URLs, no Vault addresses.

## API

```python
import xplane_cluster_catalog as cat

cat.getSize("medium")                       # -> Size of ONE node, fails loudly on unknown
cat.getShape("medium-mem", 3)               # -> Size with masters 3 (nodes 0 = not set)
cat.getShape("app-ha", 1)                   # -> fails: alias contradicts nodes
cat.getDistribution("k3s")                  # -> Distribution, fails loudly on unknown
cat.platformCniEnabled("k3s")               # -> False
cat.assertShapeSupported("k3s", "medium", 3)            # -> fails: no verified multi-node path
cat.assertShapeSupported("rancher-rke2", "medium-mem", 3) # -> True (all-role nodes)
cat.assertSizeSupported("rancher-rke2", "app-ha")       # -> 0.11.x form, = assertShapeSupported(.., 0)
cat.kubeconfigStage                         # -> Stage
cat.tshirtNames, cat.deprecatedSizeNames    # per-node sizes / deprecated aliases
cat.nodeCounts                              # [1, 3, 5]
cat.sizeNames, cat.distributionNames        # sorted names, for error messages
```

## Test

```bash
kcl test .     # 49 tests, no Crossplane and no cluster required
```

The tests are the point: these rules — CNI ownership, the mandatory cilium var, the inventory groups, the separate upload stage — are exactly what should fail in CI rather than on a live cluster.

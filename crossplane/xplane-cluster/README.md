# xplane-cluster

Composition logic for the `ClusterStack` XR in [stuttgart-things/crossplane-configurations](https://github.com/stuttgart-things/crossplane-configurations) (`bootstrap/cluster`, issue #169): one XR that builds a cluster from a bare VM up through its platform.

Depends on [`xplane-cluster-catalog`](../xplane-cluster-catalog/) for sizes and distributions.

## What it emits

```
ClusterStack                                                provisioner: ansible
├─ NativeProxmoxVM | NativeVsphereVM   {name}-vm            VM + base-OS ansible
├─ AnsibleRun                          {name}-distribution  k3s / kind install
├─ AnsibleRun                          {name}-kubeconfig    kubeconfig -> Vault
├─ ClusterAccess                       {name}-access        -> the ClusterProviderConfigs
├─ Platform                            {name}-platform      flux, apps, cilium, …
└─ Usage ×3                                                 teardown ordering
```

```
ClusterStack                                                provisioner: rancher
├─ Workspace                           {name}-kubeconfig-vault  owns kubeconfigs/<cluster>
├─ RancherCluster                      {name}-rancher       Rancher creates the cluster
├─ NativeProxmoxVM | NativeVsphereVM   {name}-vm            waits for the node command
├─ AnsibleRun                          {name}-join          join + kubeconfig -> Vault
├─ NativeProxmoxVM | NativeVsphereVM   {name}-vm-2 … -vm-N  nodes > 1 only (0.26.0): base OS + join
│                                                           in one run, after {name}-join succeeded
├─ ClusterAccess                       {name}-access        -> the ClusterProviderConfigs
├─ Platform                            {name}-platform      cni (from the catalog), …
├─ VaultSecretSet ×n                   {name}-secrets-<app> per-cluster app secrets (0.17.0)
└─ Usage ×4                                                 + the VM outlives the RancherCluster
                                                            + node 1's guards for every extra node
```

```
ClusterStack                                  provisioner: rancher, provider: harvester (0.22.0)
├─ Workspace                           {name}-kubeconfig-vault  owns kubeconfigs/<cluster>
├─ Object (IPReservation)              {name}-node-ip          the node's address, from clusterbook
├─ RancherCluster                      {name}-rancher          infrastructure: harvester — Rancher builds the VM,
│                                                               at that address (static networkData), no CNI
├─ AnsibleRun                          {name}-kubeconfig       node's admin kubeconfig -> Vault, retries itself
├─ ClusterAccess                       {name}-access           -> node:6443
├─ Platform                            {name}-platform         cilium, …  — as on every rancher path
├─ VaultSecretSet ×n                   {name}-secrets-<app>    per-cluster app secrets, unchanged
└─ Usage                                                       the RancherCluster is "the machine"; it outlives
                                                                nothing that runs through it, the IP outlives it
```

## Two provisioners (0.13.0)

The catalog entry decides which shape a stack has — `provisioner: ansible` (k3s, kind, rke2) or `provisioner: rancher` (`rancher-k3s`, `rancher-rke2`).

On the **rancher** path the cluster exists before any node does:

1. **`RancherCluster` first.** It creates the cluster in Rancher and publishes the node-registration command as a Secret. `nodeRegistration.publish` is forced on and `secretNamespace` defaults to the ansible pipeline namespace — `ansible-run` reads `extraEnvSecretName` from the **PipelineRun's** namespace, so a command published only next to the XR is one the join cannot read.
2. **The VM waits for that Secret.** A node that boots before Rancher minted a token has nothing to join, and the play would fail on an empty env var rather than retry. So `{name}-vm` is gated on `status.nodeCommandSecret`, read straight off the child.
3. **One join stage instead of two.** `{name}-join` runs `sthings.rke.rancher_register`, which registers the node **and** uploads its admin kubeconfig to Vault — both need this node at this moment. The command travels as an env Secret, never through `varsFile`: it carries a token, and varsFile lands in a ConfigMap. Re-runs work the same as elsewhere: `spec.runIDs.join`.
4. **Everything after is unchanged** — `ClusterAccess` reads the kubeconfig from Vault, `Platform` follows. The CNI is the difference: `cniOwnership: platform` on this entry, so the Platform installs cilium through the node kubeconfig, and the catalog's `cniDefaults` (API address, Gateway API, L2, externalIPs, hubble) are merged **under** whatever the caller put in `spec.platform.cni`.

**Why the CNI cannot come from Rancher:** every path Rancher offers runs through its proxy, which needs `cattle-cluster-agent` — an ordinary Deployment on the pod network. With no CNI it stays `Pending` and the Rancher kubeconfig answers 403. Measured on `rancher-join-test4`; see [crossplane-configurations#422](https://github.com/stuttgart-things/crossplane-configurations/issues/422).

**One extra Usage:** the VM must outlive the `RancherCluster`, which applies Objects *through* the cluster its own node runs (bootstrap namespace, Argo CD service account, vault reviewer). If the machine goes first those finalizers hang against a dead API server — the shape that took manual patching in #430.

`spec.rancher` is a verbatim passthrough of the `RancherCluster` spec, the same contract `spec.platform` has: `environmentConfig`, `argocd`, `vaultAuth`, `clusterSpec`, and `machineGlobalConfig` merged **over** the catalog's.

### The admin kubeconfig path is detected (0.19.1)

The join stage no longer tells the play where the admin kubeconfig sits. The rancher entries name a *provisioner*, and the same registration command installs k3s or rke2 depending on the environment, which the catalog cannot read off the `RancherCluster`'s EnvironmentConfig. `rancher-rke2` pinned `/etc/rancher/rke2/rke2.yaml`, so every k3s join failed on the last task after the full 900 s wait ([kcl#277](https://github.com/stuttgart-things/kcl/issues/277)).

`rancher_kubeconfig_path` is now emitted **empty**, and `sthings.rke.rancher_register` polls both candidates and takes whichever appears. Emitted empty rather than omitted: an absent var leaves the play on its own default, which is the guess this removed. Needs catalog 0.8.1 and collection `sthings-rke-26.920.1327` or newer.

**The entry still has to match the environment's distro (catalog 0.8.2).** Only
the kubeconfig *path* is detected. `machineGlobalConfig` is not: those keys
belong to the server Rancher provisions, k3s and rke2 do not share them, and an
unknown key is ignored rather than refused. So `rancher-k3s` and `rancher-rke2`
are both provisioner `rancher` but are not interchangeable — picking the wrong
one leaves the bundled CNI and ingress running and the cluster never registers
([kcl#282](https://github.com/stuttgart-things/kcl/issues/282)). The catalog
README tabulates the two key sets.

## Who owns `kubeconfigs/<cluster>` (0.14.0)

The upload writes that Vault entry; nothing removed it. A torn-down cluster left its kubeconfig behind — `rancher-join-test3` and `-test4` both did.

`spec.kubeconfig.lifecycle` composes a **Workspace** (provider-opentofu, the same machinery `VaultK8sAuth` uses) that claims the entry with `custom_metadata` and, on destroy, `DELETE`s `<mount>/metadata/<cluster>` — which removes every version. It never touches the secret data: the join play writes that, and `disable_read` keeps opentofu from diffing a value it does not own.

- **Default follows the provisioner:** on for `rancher`, off for the ansible path — not because that path does not leak the same entry (it does), but because turning it on changes the teardown of clusters that already exist. `enabled` wins either way.
- **`vaultAddr` is required when enabled.** The Workspace has to know which Vault it owns the entry in; the render fails saying so, and naming `enabled: false` as the alternative.
- **The credential** is the writer approle in `terraform.tfvars` form (`vault-kubeconfig-writer` by default). Its policy needs `create`/`update` on `kubeconfigs/metadata/*` — added and verified on the infra Vault on 2026-09-16; before that the same call was a 403.
- **Values travel as Workspace vars**, so the HCL stays a constant and a cluster name never lands inside a quoted HCL literal.
- **One more Usage:** `ClusterAccess` reads the entry, so the Workspace outlives it.

## A read-only kubeconfig for clusterscope (0.28.0)

clusterscope on `platform` reads the lab's clusters through the OpenBao KV mount `clusterscope`, one entry per cluster, property `kubeconfig` ([harvester#753](https://github.com/stuttgart-things/harvester/issues/753)). Those must be **read-only ServiceAccount kubeconfigs, never the admin ones** in `kubeconfigs`: a ClusterSecretStore on platform can be referenced from any namespace ([crossplane-configurations#454](https://github.com/stuttgart-things/crossplane-configurations/issues/454)). Until now each entry was seeded by hand (`seed-clusterscope-kubeconfig.sh` in harvester); this does the same per ClusterStack, opt-in:

```yaml
spec:
  clusterscope:
    reader:
      enabled: true          # default false
      # all optional:
      # vaultAddr: …         default kubeconfig.lifecycle.vaultAddr
      # mount: clusterscope
      # entry: <clusterName> the cluster's name in clusterscope
      # server: https://…    default: the admin kubeconfig's server
      # credentialSecret: vault-kubeconfig-writer
      # providerConfigName: in-cluster  (else kubeconfig.lifecycle's)
```

It composes **one Workspace, `{name}-clusterscope-reader`**, once `ClusterAccess` is Ready (the Platform's gate, sticky like every gate). Its inline module

1. reads the admin kubeconfig from `<kubeconfig.lifecycle.mount>/<kubeconfig.vaultPath or clusterName>` — only to reach the cluster, it is written nowhere,
2. creates `ServiceAccount`, `ClusterRole`, `ClusterRoleBinding` and a `service-account-token` Secret, all `clusterscope-reader` in `kube-system`, with **exactly the seed script's rules**: get/list/watch on what clusterscope shows, no Secrets, no writes,
3. writes a kubeconfig (server, the token Secret's `ca.crt`, the token, user `clusterscope-reader`) to `<mount>/<entry>` with `custom_metadata` `managed-by: crossplane`, `cluster: <clusterName>`.

- **Destroy** removes the RBAC (revoking the token) and every version of the entry (`delete_all_versions`). `enabled: false` is how you get there.
- **The token lives in TF state only.** The module has no outputs, so nothing reaches the Workspace's or the XR's status.
- **Credential:** the kubeconfig-writer AppRole (`vault-kubeconfig-writer`), which already reads `kubeconfigs/data/+`; the OpenBao side gives it `write-clusterscope-kubeconfigs` (harvester `clusters/platform/openbao/machinery-fleet`). Without that policy the Workspace fails with a 403 on `clusterscope/data/<entry>` and the stack stays at `stages.clusterscopeReader.ready: false`.
- **A cluster seeded by hand first** already has the four objects; the Workspace then fails with `AlreadyExists`. Delete them (`kubectl -n kube-system delete sa,secret clusterscope-reader clusterscope-reader-token; kubectl delete clusterrole,clusterrolebinding clusterscope-reader`) before opting in — the Vault entry itself is simply overwritten with a new version.
- **Usages:** the machine, the `ClusterAccess` and the `kubeconfig-vault` Workspace outlive it (its destroy talks to the API server with the admin kubeconfig), plus a guard on the **ClusterStack itself**, as for the Platform: the stack cannot be deleted while the Workspace exists. Teardown phase 1 is therefore `platformEnabled: false` **and** `clusterscope.reader.enabled: false`.
- **Status:** `status.stages.clusterscopeReader = {ready, emitted}`, only when enabled — a stack without it renders byte-identical to 0.27.4. The `status.ready` field ignores it; the XR's `Ready` condition (function-auto-ready) waits for it, as it does for `kubeconfig-vault`.

## Rancher builds the Harvester VM: a machine pool (0.22.0)

On Harvester the rancher path has a second shape. Harvester is registered in
Rancher as a cloud provider, so the `RancherCluster` can carry a **machine pool**
(`infrastructure: harvester`, a HarvesterConfig) and Rancher creates, boots and
joins the node itself — the way `tabletennis` was built on crossplane-mgmt. For
`provider: harvester` with a rancher entry that is now the **default**; the
custom-node shape stays reachable with `spec.rancher.infrastructure: generic`.

Why default: the custom-node Harvester VM this stack builds boots with no user
its own ansible stages can log in as — no cloud-init users, `ssh_pwauth: false`
([crossplane-configurations#503](https://github.com/stuttgart-things/crossplane-configurations/issues/503)).
Rancher's node driver boots the lab's Packer image, whose login the ansible
credentials already are.

**Everything after the node is the rancher path as it was:** the distribution
comes up without a CNI (the catalog's `machineGlobalConfig`), the node's own
admin kubeconfig goes to Vault, ClusterAccess talks to `node:6443`, and the
Platform installs cilium. The one thing that has to be different is how the
stack finds the node. Rancher's proxy cannot be the way in — it needs
`cattle-cluster-agent`, which needs the pod network the Platform has not
installed yet — and Rancher names the VM at random while DHCP picks its
address. So the address is decided **before** the VM exists:

1. **`{name}-node-ip`** reserves it in clusterbook (`IPReservation`,
   provider-clusterbook), keyed `<cluster>-node` so it cannot collide with the
   LoadBalancer address the Argo CD registration reserves under `<cluster>`.
2. **`{name}-rancher`** waits for that address and hands it to the VM as a
   static cloud-init network config (`spec.harvester.networkData`,
   rancher-cluster >= v0.10.0). The address is also kept as the annotation
   `cluster.stuttgart-things.com/node-ip`, so a momentarily unreadable
   reservation cannot rewrite the node's network.
3. **`{name}-kubeconfig`** runs the ansible path's upload stage against that
   address, with the kubeconfig path of the server the entry names
   (`serverDistro`: `/etc/rancher/k3s/k3s.yaml` for `rancher-k3s`).

Taking the API address off a DHCP lease is a gain of its own: a lease change is
what cost `homerun2-dev` its etcd peer URL (harvester#238).

**The kubeconfig stage retries on its own.** Nothing can tell it when the node
is ready: Rancher reports nothing useful while there is no CNI, and VM, system
agent and k3s take their time. A run against a node that is not up yet fails
fast (no SSH, no `k3s.yaml`), and a failed run under the cap gets a successor
under a new name — `-try2`, `-try3`, … appended to `runIDs.kubeconfig` — which
is exactly what bumping that runID by hand does. After
`KUBECONFIG_MAX_ATTEMPTS` (12) failures it stops, so wrong credentials end as a
failed stage rather than a loop. The attempt is read back off the observed
run's name; `status.stages.kubeconfigAttempts` shows it.

Sizing comes from the catalog size (`spec.harvester.{cpuCount,memorySize,diskSize,quantity}`,
`medium` = 4 CPU / 8 GiB / 64 GiB), with `spec.rancher.harvester` on top. The
cloud credential, image, network and SSH user are rancher-cluster's own
EnvironmentConfig. The environment half here, in the stack's EnvironmentConfig:

```yaml
data:
  machinePool:
    networkKey: "192.168.10"            # clusterbook network the node address comes from
    prefixLength: 24
    gateway: 192.168.10.1
    nameservers: [192.168.10.1]
    clusterbookProviderConfigRef: default   # provider-clusterbook, the default
```

A missing `networkKey`, `prefixLength` or `gateway` fails the render.

Teardown: the three machine guards (`platform-uses-`, `access-uses-`,
`mgmt-uses-`) point at the RancherCluster instead of a VM, and
`rancher-uses-node-ip` keeps the address reserved until the VM holding it is
gone.

## Multi-node: N all-role nodes on the Rancher custom-node path (0.26.0)

Since 0.27.0 (catalog 0.12.0) the order says it in two fields: `size` is the shape of **one node** (`small`, `medium`, `medium-mem`, `large`) and `nodes` is the count (1, 3 or 5; unset = 1). `nodes > 1` builds that many VMs, each one **etcd + control-plane + worker** of the cluster Rancher created ([crossplane-configurations#170](https://github.com/stuttgart-things/crossplane-configurations/issues/170)). Only `rancher-k3s` / `rancher-rke2` accept it, and only on custom nodes:

| shape | result |
|---|---|
| rancher, provider `proxmox` / `vsphere` | N nodes |
| ansible path (`k3s`, `kind`, `rke2`) | refused by the catalog (`multiNode = False`) |
| rancher machine pool (provider `harvester`) | refused: Rancher sizes the pool, quantity 1 |
| rancher, `provider: harvester` + `infrastructure: generic` | refused: `HarvesterVM` has no `ansible.extraEnvSecretName` |
| proxmox with a static `vm.ipv4Address` | refused: one address cannot be three nodes' |

| `nodes` other than 1, 3, 5 | refused: an even count cannot hold etcd quorum |
| deprecated alias + a contradicting `nodes` (`app-ha` + `nodes: 1`) | refused, with the replacement named |

Refusals only ever hit a new order — `size` and `nodes` are immutable on the XRD.

**Deprecated aliases.** `medium-ha` (= `medium` × 3) and `app-ha` (= `medium-mem` × 3) are the 0.26.0 spelling, where the size carried the count. They still resolve — `size` is immutable, and `labda-apps-test1` runs on `app-ha` — to exactly the same shape: `l.orderShape()` hands main.k a catalog `Size` with per-node cpu/memory/disk and `masters` = the node count, so `size: medium-mem, nodes: 3` composes byte-identical children to `size: app-ha` (unit tests here, goldens in crossplane-configurations). An alias with a matching `nodes` is accepted. `nodes` has **no XRD default** on purpose: a default would read back as `nodes: 1` on a live `app-ha` order and turn it into a contradiction.

**Node 1 is the single-node path, unchanged:** `{name}-vm`, its base-OS stage, then `{name}-join`, which registers it and uploads the kubeconfig. Every single-node order renders byte-identical to 0.25.1 (checked across the build states of every example XR and the live orders, see the PR).

**Nodes 2..N** are `{name}-vm-2` … `{name}-vm-N`, emitted once `{name}-join` **succeeded**, sticky like every gate (once one exists, all keep being emitted). Each one runs base OS and the join in **one** run, from its own VM XR's `spec.ansible`:

- playbooks: `sthings.baseos.setup` + the base-OS `extraPlaybooks` + the catalog's join play;
- varsFile: node 1's base-OS vars with `vm_hostname: <cluster>-<i>` (Rancher names the node after it), the base-OS `extraVars`, the catalog's join vars with `rancher_upload_kubeconfig: false` and `rancher_node_etcd/controlplane/worker: true` stated explicitly, `cluster_name`, the join `extraVars` — deduplicated;
- `extraCollections`: base-OS ∪ join;
- `extraEnvSecretName`: the node-command Secret the RancherCluster publishes (also read back off the join run and the first extra VM, so a status blip cannot rebuild a booting node without it); `pipelineNamespace`: the Secret's namespace (`rancher.nodeRegistration.secretNamespace`, else the join stage's).

**Why on the VM XR and not a VM plus a `{name}-join-<i>` AnsibleRun:** the VM XRs already make their run sticky and publish its verdict as `share.ansibleSucceeded` — what `_reemit`/`_sealed` rebuild by hand for node 1. And nothing has to happen *between* base OS and join on an extra node: node 1 needs the split because its VM must not boot before Rancher has a command, which is long true by the time node 2 exists. The cost: no `runIDs` lever for an extra node. A failed extra node is rebuilt by deleting its VM XR (the stack re-emits it).

**Order.** Rancher picks the init node from the nodes that registered. Joining 2..N only after node 1's join succeeded — which waits for node 1's admin kubeconfig, i.e. a running API server — makes node 1 the init node, so the kubeconfig in Vault points at the etcd that bootstrapped.

**Readiness is an aggregate.** `ClusterAccess` and the `Platform` do **not** wait for nodes 2..N — they talk to node 1, and cilium is what lets the other nodes go Ready at all. The **stack** waits: `status.ready` is true only when every extra node's run succeeded, and `status.stage` reads `nodes` while platform and management plane are done but a node is not. `status.stages.nodes` carries `total`, `ready` (node 1 counts with its join), `emitted`, `pending` (who is missing) and `members` (name, ip, joined). No "proceed with what came up": a cluster smaller than its order would look finished.

**Teardown.** Every extra node gets node 1's guards — it outlives the RancherCluster, the ClusterAccess, the Platform and the ManagementPlane (`rancher-uses-vm-<i>`, `access-uses-vm-<i>`, `platform-uses-vm-<i>`, `mgmt-uses-vm-<i>`). One more reason than node 1 has: two of three etcd members gone and node 1's API server loses quorum, so anything still applied through it hangs. Node 1's Usages keep their labels.

**Cilium.** `k8sServiceHost: 127.0.0.1` holds on every node because every node runs an API server. Worker-only nodes are future work — they need an address every node can reach first.

**Limits** (unchanged by this release):

- the kubeconfig, ClusterAccess and Argo CD point at **node 1's IP** ([#171](https://github.com/stuttgart-things/crossplane-configurations/issues/171)). Node 1 down = the fleet loses the API, the cluster keeps running.
- **no resize** ([#172](https://github.com/stuttgart-things/crossplane-configurations/issues/172)).
- **DHCP.** vSphere has no static addressing here; a changed lease on reboot breaks that node's etcd peer URL — true of node 1 since the single-node path, now of three.
- the join play's success means the **agent** is installed and running on the node, not that Rancher has finished adding the etcd member. Rancher's own cluster status is where that shows.

## One default StorageClass on k3s (0.24.0)

k3s bundles `local-path` as a **default** StorageClass, and `openebs-hostpath` is one too, so a `rancher-k3s` cluster with a storage platform came up with two defaults (labda-rancher-2, 2026-09-28) and a PVC without a class landed on whichever the API server picked. The RancherCluster now appends `local-storage` to k3s's `machineGlobalConfig.disable` **when something else brings storage**: a profile that sets `storage-platform: "true"` (e.g. `storage-openebs`) or `platform.apps.openebs.enabled`. Without either, `local-path` stays — a cluster with no StorageClass at all is worse than one with two.

It is appended to the `disable` the catalog and the XR produced, not merged over it, so an XR's own `disable` survives. rke2 is untouched (it bundles no StorageClass). **On a running cluster the change re-plans the node**: Rancher restarts the k3s server, and k3s removes the local-path provisioner — check for PVCs on `local-path` first.

## Stores on another Vault: LabDA's OpenBao (0.25.0)

LabDA signs certificates from its PKI Vault but keeps External Secrets on an OpenBao, with **one KV mount per cluster**, named after it (crossplane-configurations#508 point 6). The environment says so under `vault.eso`:

```yaml
vault:
  certManagerPolicies: [pki-issue-4sthings]
  eso:
    providerConfigName: openbao-labda      # provider-vault ClusterProviderConfig
    vaultAddr: https://openbao.sthings-infra.4sthings.tiab.ssc.sva.de
    ownMount: true                         # one KV mount per cluster
```

and the order asks for its own store with `secretStores: [own]`. The derived `eso` auth then carries `vaultProviderConfigRef`/`vaultAddr` (xplane-platform ≥ 0.26.0 gives it a VaultK8sAuth of its own) and `ownKvMount: true` (the Platform composes the mount `<cluster>` and `xp-<cluster>-eso-own`); `kv-mounts` names `<cluster>`, and `external-secrets.stuttgart-things.com/vault-server` tells the stores AppSet where to log in. `own` needs `vault.eso.ownMount`, and `providerConfigName` needs `vaultAddr` — render errors otherwise. It mixes with mapped stores. An environment without `vault.eso` renders exactly as before.

**Own mounts on the issuer's Vault** (LabUL, stuttgart-things#5016 A2): `vault.eso: {ownMount: true, mountProviderConfigName: vault-cluster-eso}` without `providerConfigName`. The `eso` auth then stays **local** — no `vaultProviderConfigRef`, so no VaultK8sAuth of its own and nothing for an existing order to adopt — and carries `ownKvProviderConfigRef` (xplane-platform ≥ 0.27.0): only the mount `<cluster>` and `xp-<cluster>-eso-own` go through that provider config, whose AppRole may create mounts. Orders without `own` render exactly as before. `mountProviderConfigName` needs `ownMount`.

## Argo CD labels: profiles, derived facts, overrides (0.15.0)

`rancher-join-test5` carried ~35 hand-written labels and annotations and needed
five edits after it was ordered. That list mixed two different things, and the
stack now treats them differently:

**Choices** — which app platforms run. `spec.profiles` names catalog profiles
(`network`, `security`, `storage-openebs`, `observability`, `base`), so a choice
is a word, not a label set.
The storage choice is `storage-openebs` or, since 0.27.1 (catalog 0.13.0),
`storage-longhorn` -- one of the two, never both.

**Facts** — values this stack already knows because it composes them:

| derived | from |
|---|---|
| `auto-project: true` — without it no AppProject exists and every AppSet refuses its Applications (0.15.1, found on rancher-join-test6) | `rancher.argocd.register` |
| `clusterbook…/vault-server`, `…/wildcard-issuer-name`, `network-platform/cert-manager-vault-pki: false` | `platform.vaultIssuer` (enabled, and `platformEnabled`) |
| `external-secrets…/kv-mounts`, `security-platform/external-secrets-stores: true` | `spec.secretStores` |
| `security-platform/oidc-rbac: true` — ClusterRoleBindings for the lab's ZITADEL roles (argocd `oidc-rbac-security`); the AppSet also needs `security-platform: true` from a profile (0.29.0) | `rancher.apiserverAuthentication.enabled` |
| `observability-platform…/secrets-config: true`, `…/secret-store: vault-observability`, `…/alert-webhook-secret-key: _omni-pitcher` | `platform.clusterSecrets.enabled` **and** `observability` in `secretStores` |

The opt-in gates are only ever derived: each asserts that a Vault role can read
a mount, and only the stack composing that role can say so. Environment values
(`alert-webhook-url`) stay on the XR.

**Precedence:** profile < derived < `spec.rancher.argocd.{labels,annotations}`.
A hand-written value always wins.

Loud failures: an unknown profile; `secretStores` without `vaultIssuer`; or
without an `additionalAuths` entry named `eso` (the stores AppSet logs in through
`<cluster>-eso`). A stack with no `rancher.argocd`, no profiles and no stores gets
no `argocd` block, so existing RancherClusters see no diff.

### A component needs its platform (0.19.0)

A profile may switch on a single component of another platform — `tabletennis` turns on `storage-platform/cloudnative-pg` for schmetterpause's database. The ApplicationSets select on the component label **and** the umbrella, so the component alone deploys nothing and reports nothing. The render therefore fails when a profile sets `<platform>/<x>: "true"` and the merged labels do not have `<platform>: "true"` (from another profile, or hand-written):

```
profiles security, tabletennis switch on storage-platform/cloudnative-pg without its platform (storage-platform) — add the matching profile, e.g. storage-openebs for storage-platform
```

## Vault token policies: derived, never passed through, in rancher mode (0.16.0)

A Kubernetes-auth role in Vault has no `allowed_policies`: whoever may write `auth/<mount>/role/*` may attach **any** existing policy, including ones they do not hold. Passing `tokenPolicies` from the order let whoever orders a ClusterStack bind, say, a `kubeconfigs` reader to a ServiceAccount on a cluster they control — cluster-admin on every cluster (crossplane-configurations#454).

In **rancher mode** the order names *stores*, never policies:

| auth | policies come from |
|---|---|
| cert-manager (`vaultIssuer.tokenPolicies`) | `vault.certManagerPolicies` in the EnvironmentConfig |
| `eso` — derived as a whole: SA `external-secrets/eso`, `createServiceAccounts`, policies | `vault.secretStores[<store>]` for every entry in `spec.secretStores` |

The mapping is an **environment** value — policy names differ per Vault — so it lives in the EnvironmentConfig labelled `cluster.stuttgart-things.com/environment: <spec.environmentConfig>`, cluster-scoped and admin-owned:

```yaml
data:
  vault:
    certManagerPolicies: [pki-issue]
    secretStores:
      homerun2-pr: [read-homerun2-pr]
      schmetterpause: [read-schmetterpause]
      observability: [read-observability-clusters]
```

A policy name may contain `{cluster}` (0.34.0): it becomes the order's `clusterName`, or `metadata.name` when the order sets none (0.34.1), so one mapping gives each cluster a policy of its own, e.g. `minio-buckets: [minio-buckets-cluster-{cluster}]` (bucket keys under `minio-buckets/clusters/<cluster>/`, stuttgart-things#5615). The policy has to exist in Vault.

The render **fails** on a hand-written `tokenPolicies` (on `vaultIssuer` or any `additionalAuths` entry), a hand-written `eso` entry, a store the environment does not map, and a missing `certManagerPolicies` while the issuer is enabled. The store map doubles as an allow-list: `secretStores: [kubeconfigs]` is rejected.

The **ansible path is unchanged** — seed-labda-1 passes `tokenPolicies` today; closing it there is a migration of its own.

## App secrets from AppSecretProfiles (0.17.0)

crossplane-configurations#464, step 5. A catalog profile names the `AppSecretProfile`s its workloads read (`appSecrets`, catalog 0.7.0); `profiles: [homerun2, tabletennis]` therefore selects the ApplicationSets **and** the secrets. Rancher mode only.

The stack fetches exactly those profiles (function-kcl `ExtraResources`, by name) and derives:

| derived | from |
|---|---|
| one `VaultSecretSet` `{name}-secrets-<app>` per app that owns entries: `<mount>/<cluster><suffix>`, `generate` / `literal` keys, `deleteAllVersions`, `mount.create: false` | the profile's `entries`; `vault.mounts`, `vault.writer.providerConfigName` |
| `spec.secretStores` + every real mount a consumer reads → eso policies and `kv-mounts` as in 0.16.0 | own mount, `vault.shared.<name>.mount`, the `from` source's mount |
| `<platform>.stuttgart-things.com/secrets-config: "true"` | every platform whose profile has `appSecrets` (0.18.0; before: only single-store platforms) |
| per **owner** a platform reads from: `<platform>.stuttgart-things.com/<app>-secret-store: vault-<mount>` + `<app>-secret-key: <cluster>`; for shared values `shared-<name>-secret-store` + `shared-<name>-secret-key: <_entry>` (0.18.0) | own entries, `from` sources, `shared` keys |
| `<platform>.stuttgart-things.com/secret-store: vault-<mount>` | only where **one** store serves everything the platform reads (what the homerun2 ApplicationSet reads today) |

**Per owner, not per consumer (0.18.0).** `tabletennis-platform` ships schmetterpause, zaehlwerk and the light-catcher, which read from two mounts: schmetterpause's own entries, the shared backup pair, and homerun2's entry. A chart addresses a value by where it lives ("homerun2's Redis password"), so that is how the facts are keyed. For `rancher-join-test7` with `homerun2` + `tabletennis`:

```yaml
tabletennis-platform.stuttgart-things.com/secrets-config: "true"                                     # label
tabletennis-platform.stuttgart-things.com/schmetterpause-secret-store: vault-schmetterpause
tabletennis-platform.stuttgart-things.com/schmetterpause-secret-key: rancher-join-test7              # + "-scoreboard" in the chart
tabletennis-platform.stuttgart-things.com/shared-object-store-backup-secret-store: vault-schmetterpause
tabletennis-platform.stuttgart-things.com/shared-object-store-backup-secret-key: _backup
tabletennis-platform.stuttgart-things.com/homerun2-secret-store: vault-homerun2
tabletennis-platform.stuttgart-things.com/homerun2-secret-key: rancher-join-test7
```

`shared` and `from` keys are **never written**: consumers read the `_` entry or the owning app's entry directly. An order adopts an existing value per key instead of generating it:

```yaml
spec:
  profiles: [homerun2, tabletennis]
  secretOverrides:
    - {app: schmetterpause, key: password, vaultRef: {mount: schmetterpause, entry: schmetterpause, key: password}}
    - {app: homerun2, key: authToken, secretKeyRef: {name: homerun2-token, key: token}}   # XR namespace only
```

A list with `app`/`suffix`/`key` rather than an `app/key` string: app names contain dashes, so a string would be ambiguous (the same reason `reads[].from` is structured).

Environment half, next to the 0.16.0 keys:

```yaml
data:
  vault:
    secretStores: {homerun2: [read-homerun2-clusters], schmetterpause: [read-schmetterpause-clusters], observability: [read-observability-clusters]}
    mounts: {homerun2: homerun2, schmetterpause: schmetterpause}          # logical -> real
    shared:
      git-pat: {mount: homerun2, entry: _git-pat}
      object-store-backup: {mount: schmetterpause, entry: _backup}
    reservedEntries:                                                     # live hand-seeded entries
      schmetterpause: [schmetterpause, schmetterpause-backup, schmetterpause-scoreboard, zaehlwerk]
    writer: {providerConfigName: vault-cluster-secrets}
```

**The render fails** on: a listed `AppSecretProfile` that does not exist; a logical mount or shared name the environment does not map; a `from` naming an app no profile of the order brings; a key its source does not declare; an override for an unknown or non-overridable key, with zero or two sources, or twice; written entries without a writer; a cluster name ending in an entry suffix (`a-scoreboard` would own cluster `a`'s scoreboard entry); a written entry in `vault.reservedEntries`. Failing is also what protects the secrets: a failed function changes nothing, while a `VaultSecretSet` that is merely not emitted is **deleted with every version**.

Before Crossplane has answered the requirement (the first call of each reconcile) nothing is derived — that output is discarded. A profile that is not found is answered as empty, and fails loudly.

The `VaultSecretSet`s follow the **stack**, not the Platform: `platformEnabled: false` removes the stores and gates, never the generated values. `status.stages.appSecrets` lists the profiles, the sets and whether all are Ready.

## OIDC clients in ZITADEL (0.31.0)

stuttgart-things#5016 A4. `spec.oidc.argocd.enabled: true` composes a
`ZitadelOidcClient` (crossplane-configurations `zitadel/zitadel-oidc-client`)
for the cluster's own Argo CD:

| | from |
|---|---|
| ZITADEL app `argocd-<cluster>` in project `oidc.projects.argocd` | EnvironmentConfig |
| redirect `https://argocd.<cluster>.<oidc.clusterDomain>/auth/callback` | EnvironmentConfig (the zone clusterbook's wildcard lives in) |
| ZITADEL domain, machine-key Secret (`oidc.zitadel.credentialsSecretName`, in the stack's namespace) | EnvironmentConfig |
| tofu state: `oidc.stateProviderConfigName` (S3) | EnvironmentConfig |
| org by ID: `oidc.zitadel.orgId` (optional, 0.33.0; zitadel-oidc-client >= v0.3.0) — skips the org lookup by name, which lists orgs at instance level and fails for a key with only org roles (PermissionDenied, AUTH-5mWD2) | EnvironmentConfig |
| Vault: `<mount>/<argocd-entry>-oidc` through `vault.writer.providerConfigName` | the AppSecretProfile `argocd` — the name appset-argo-cd derives from `argocd-secret-key` |
| annotation `cicd-platform.stuttgart-things.com/argocd-oidc-issuer: https://<zitadel>` | derived; an order's own annotation wins |

- **Opt-in, default off.** apps-dev's client was ordered by hand on machinery-dev; a default-on switch would give it a second ZITADEL app with new credentials after a module bump.
- **Rancher mode only, and it needs the profile `argocd`** — without its AppSecretProfile there is no entry for the credentials to sit next to. Both are render errors, as is any missing `oidc` key.
- **Owned by the stack** (`releaseOnDelete: false`): deleting the stack, or switching `enabled` off, removes the ZITADEL app and the Vault entry. `platformEnabled: false` keeps them, like the app secrets.
- **No gate and no Usage.** ZITADEL, the state bucket and Vault are lab services; nothing the client deletes through is composed by the stack. It appears once the app plan has resolved.
- Status: `stages.oidc.argocd: {ready, emitted}`, outside the stack's own readiness.

## The two things that make this non-trivial

### Sticky, success-based gates

Every stage is gated on `(the previous stage SUCCEEDED) OR (this child already exists)`.

The second clause is not defensive programming — it is the difference between working and destructive. **Not emitting a composed resource is what makes Crossplane delete it**, and bpg / VMware Tools both read the VM address from the guest agent, so a momentarily empty value is normal rather than exceptional. Without stickiness a blip deletes an `AnsibleRun`, and its recreation re-runs the play against a live machine. That failure was real (crossplane-configurations#163).

The `AnsibleRun` children are additionally re-emitted **verbatim from `ocds`** rather than rebuilt: during the very blip being defended against the IP is empty, so a rebuild would rewrite the inventory to nothing — and since the wrapped Object excludes `Update`, that rewrite would silently never reach Tekton.

Gates check **`succeeded`, not `Ready`**. An `AnsibleRun` whose PipelineRun failed still reports Ready once its Object is applied; unblocking on that would run a kubeconfig upload against a cluster that was never installed.

### Teardown ordering

Three `Usage` resources, only the pairs whose absence strands a finalizer:

| `of` (dies last) | `by` (dies first) | why |
|---|---|---|
| VM | Platform | else every Platform Object hangs against a dead API server |
| ClusterAccess | Platform | else the ClusterProviderConfigs its Objects reference are gone before they can be finalized |
| VM | ClusterAccess | so the Vault read ends before the machine does |

`Usage` orders **deletion only, never creation** — build order stays the ready gates. The AnsibleRuns need no protection: they only create PipelineRuns on the management cluster, and those disappearing blocks nobody.

Both sides of every `Usage` resolve their `apiVersion` through one kind→group map, `logic.groupOf`. A kind that is missing from it is a **KCL error at render time**, not a plausible default — which matters because a wrong group here is invisible: the `Usage` is admitted, goes `Ready`, and points at a group/kind pair that does not exist, so it guards nothing and the teardown runs through unordered with no error anywhere. `logic.vmKindOf` (provider→VM kind) is asserted against that map, so a fourth provider cannot be added without giving its kind a group.

## Provider differences: exactly one

`vm.memory` (Proxmox) vs `vm.ram` (vSphere), plus the fact that only Proxmox has a `cloudInit` block. Staging, gating and everything downstream are identical — that is option **A** of crossplane-configurations#168. A unit test asserts there is no second difference; if one appears, the "provider is a one-word switch" claim is no longer true and the README should stop saying it.

## Re-runs are per stage

### A finished stage is sealed (0.8.0)

Re-emitting a child verbatim is a flap guard — it applies while the VM's IP is
momentarily missing — but a **finished** `PipelineRun` needs the same treatment
for an unrelated reason: it is immutable. provider-kubernetes rejects any spec
change on one with `Once the PipelineRun is complete, no updates are allowed:
spec`, and keeps rejecting it every reconcile.

Until 0.8.0 the rebuild was keyed on the VM's IP and not on the stage, so ANY
edit to `spec.ansible` rewrote EVERY stage's spec — including stages that
finished hours ago. A change aimed at an open stage therefore parked a closed
one in a permanent `ReconcileError`, and the rebuild could not have delivered
the change anyway, because the write is refused.

The seal lifts the moment the derived name stops matching what is observed, so
the documented repair still works: bumping `spec.runIDs.<stage>` changes both
`pipelineRunName` and `crossplaneObjectName`, and the fix arrives as a NEW
Object instead of an update to a sealed one.

`spec.runIDs` is a map, not a single value:

```yaml
runIDs:
  kubeconfig: "2"    # re-runs the upload only
```

A single global `runID` was the first design and it is a footgun by construction: bumping it renames **every** stage, so repairing the kubeconfig upload also re-ran the k3s install against a live cluster. That happened on the first live build, and it is exactly the hazard the fleet's hand-written XRs warn about in their headers. A re-run has to name its stage.

The base-OS stage is deliberately absent from the map: it runs from the VM XR's own `spec.ansible`, whose XRD has no re-run knob, so it is not expressible from here.

## Per-stage ansible overrides

`ansible` is the shared block; `ansible.stages.<stage>` is **merged over** it, so the common case stays a single list:

```yaml
ansible:
  extraCollections: [...]                 # every stage
  stages:
    baseos:       {extraCollections: [...]}   # this stage only
    distribution: {extraCollections: [...]}
```

Why it exists: the shared list reaches every run, so pinning one collection for the base-OS stage silently replaced the set the k3s stage needed. On the first live build that meant restating `sthings-rke` — required only by the distribution stage — in order to bump `sthings-baseos`, required only by the base-OS stage.

### `stages.baseos.extraPlaybooks`

Playbooks run **after** `sthings.baseos.setup`, in the same run and with the same `varsFile` (0.23.0). Appended, never replacing setup.

The case it exists for: a node that has to reach something by a name the lab resolver cannot resolve before the next stage runs. In LabDA the Rancher answers only under `4sthings.tiab.ssc.sva.de`, whose PowerDNS the lab resolver `10.100.101.5` does not reach, so the join stage's `curl` fails with "could not resolve the rancher host" ([crossplane-configurations#508](https://github.com/stuttgart-things/crossplane-configurations/issues/508)):

```yaml
ansible:
  stages:
    baseos:
      extraPlaybooks: [sthings.baseos.dns_zones]
      extraVars:
        - 'dns_forward_zones+-[{"zone": "4sthings.tiab.ssc.sva.de", "server": "10.100.136.115"}]'
```

Stage `extraVars` **replace** the shared ones, like every other stage key.

### `setHostname`

The base-OS stage sets `vm_hostname` by default; on Proxmox that is what actually names the guest, since bpg cloud-init cannot without a snippets datastore.

It needs **`sthings-baseos >= 26.5.695`**. On an older collection set the var is **silently ignored** — the guest keeps the template's hostname and nothing reports an error. `ansible.setHostname: false` turns it off, so a fleet still on an older pin can make that explicit rather than wonder why the hostname is unset.

## kube-apiserver OIDC on the ansible path (0.32.0)

`spec.ansible.apiserverAuthentication.enabled` (default off) is the ansible
path's counterpart of rancher-cluster's `spec.apiserverAuthentication`
(stuttgart-things#5016 A3). The distribution run gets the lab's
`AuthenticationConfiguration` as `rke2_authentication_config` in its
**`varsFile`** (base64 YAML, deep-merged over the `key+-value` vars by the
Tekton task). `sthings.rke.rke2_cluster` checks that the node reaches and
trusts each issuer, writes `/etc/rancher/rke2/authn/authentication-config.yaml`
and adds `kube-apiserver-arg: authentication-config=…`.

The file comes from the **cluster EnvironmentConfig**, key
`apiserverAuthenticationConfig`, which is the same key and the same lab file as
the rancher environment. The order only switches it on. Render-time refusals:

| Refused | Why |
|---|---|
| distribution not `rke2` | the k3s play writes no authentication config |
| no `apiserverAuthenticationConfig` in the environment | nothing to write |
| `{{` / `{%` in the file | ansible templates every var; Jinja in this dict turned it into a string and kept machinery-dev's apiserver down for 25 min (#4878) |
| apiVersion not served by the stack's rke2 version (`v1` from 1.34, else `v1beta1`; `rke2_k8s_version` from the catalog or `extraVars`) | the apiserver would not start |
| no `sthings-rke` >= 26.1124.1555 in the distribution stage's `extraCollections` | older roles lack the issuer check; the working image's bundled collection is not readable off the order |

**Build time only.** A finished distribution run is sealed, so switching it on
for a live stack changes nothing until `runIDs.distribution` re-runs the play
against the live node, which restarts rke2-server.

**No RBAC from here.** The ansible path does not register the cluster in
Argo CD (only the rancher path does, through `rancher.argocd`). The
`security-platform/oidc-rbac` label therefore comes with whatever registers the
cluster. Without it, a login authenticates and may do nothing.

## The API endpoint is derived, not copied

Every `Platform` in the fleet states `vaultIssuer.kubernetesHost` by hand today — a copied node IP such as `https://10.31.102.108:6443`. It goes stale the moment the machine is rebuilt, and nothing notices until an issuer stops working.

`ClusterAccess` **discovers** the endpoint from the running cluster, so when `vaultIssuer` is enabled and `kubernetesHost` is not set, it is injected from `status.share.apiEndpoint`. An explicit value always wins — it may deliberately differ, e.g. a VIP or a load balancer in front of the API.

**This does not make the endpoint highly available.** It is still one node's address. It removes the hand-copied-value failure, not the single point of failure — see [crossplane-configurations#171](https://github.com/stuttgart-things/crossplane-configurations/issues/171), which also carries the finding that the fleet's ansible layer has no `tls-san` or kube-vip support today, so a real VIP needs work there first.

## What the user cannot set

`Platform.cni.enabled` comes from the catalog's `cniOwnership`, never from `spec.platform.cni.enabled`. A k3s role installs cilium itself; a kind cluster is built without one. Setting it by hand is how a cluster ends up with two CNIs. The user's other `cni` keys (chart version, values) pass through untouched — only `enabled` is overridden, and a test covers both halves.

`Platform.clusterName` is likewise supplied, not passed through.

## The cluster name goes into every var that names the cluster

`cluster_name` is passed to every stage, but it is not the handle every play reads. `sthings.container.kind` ignores it and names the cluster from **`kind_cluster_name`**, which its play defaults to `dev` — so a `ClusterStack` for `kindstack-test` built a kind cluster called `dev`, and the `Cni` child's `k8sServiceHost` (`<clusterName>-control-plane`) named a container that never existed. With `kubeProxyReplacement: true` that deadlocks: nothing programs the `10.96.0.1` VIP until cilium is up, so there is no fallback route to the API and every node stays `NotReady` ([crossplane-configurations#232](https://github.com/stuttgart-things/crossplane-configurations/issues/232)).

Which extra keys a distribution needs is a **catalog fact** (`Distribution.clusterNameVars`), not a branch on the distribution name here: this module states *"the name goes everywhere it is read"*, the catalog states where that is.

They are applied to **both** ansible stages, deliberately. `upload_kubeconfig_vault` derives `kubeconfig_path` from `kind_cluster_name` too, and before this fix both plays independently defaulted to `dev` and therefore agreed *by accident* — the upload worked only because the cluster was also wrongly named. Setting the name in the distribution stage alone would have broken it.

**Existing stacks are not retro-fixed.** The AnsibleRun children are re-emitted verbatim while the VM's IP is momentarily missing, and a completed Tekton `PipelineRun` is immutable — a cluster already built as `dev` stays `dev` until its stage is re-run with a bumped `runIDs.distribution` (`rebuild_kind_cluster` is `false`, so that re-run does not by itself rename a live cluster either). The fix applies to clusters built from here on.

## Layout

| file | role |
|---|---|
| `logic.k` | pure resource construction — explicit args in, dict out, unit-tested |
| `main.k` | wiring: reads `option("params")`, decides which gates are open, patches status |
| `logic_test.k` | 156 tests, no Crossplane and no cluster required |

`main.k` is deliberately thin and untested-by-unit: it is exercised by the Configuration's `crossplane render` with synthetic `--observed-resources`, which is the only way to test gate transitions honestly.

## Test

```bash
kcl test .
```

## Gotchas found while writing this (KCL, not Crossplane)

- **`kcl fmt` deleted code.** `[_acc := _acc | x for p in ps]` inside a lambda
  returned an empty dict without error, and `kcl fmt` then rewrote the line to
  `[_acc for p in ps]` — the expression was gone from the source. Diff after
  formatting.
- **A dict comprehension with a repeated key is an `EvaluationError`**, not an
  overwrite. "Later wins" needs `mergeLastWins`.
- **Unused lambdas are never evaluated.** A function calling a catalog function
  that did not exist passed `kcl test` until a test called it.

- **`kcl fmt` from a newer CLI can emit source the runtime cannot parse.** kcl 0.12.8 rewrites a long `lambda a: str, b: str -> T {` parameter list into a multi-line `lambda { a: str, … } -> T {` block. `function-kcl` v0.12.0 — the thing that actually runs this module — rejects that outright (`expected one of ["="] got ,`), so 0.3.1 was published unrenderable and superseded by 0.3.2. CI now pins `KCL_VERSION`; keep the two in step.
- **Commas are load-bearing in multi-line list literals.** `[a]` followed by a line starting with `[` parses as a *subscript*, silently dropping entries instead of failing. Cost an hour; the assembled `items` list carries a comment.
- **No `enumerate()`**, and no multi-line ternary chains — both are single-line or comprehension-only.
- **A dict literal is typed by its keys**, so `base | {newKey = …}` fails type checking. Tests write specs out in full instead of merging.
- **A bare top-level name is part of the output document.** `oxr`/`ocds` must be `_`-prefixed or `kcl run` echoes the whole observed state.

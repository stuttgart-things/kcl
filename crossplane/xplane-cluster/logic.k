"""
Resource construction for the ClusterStack XR.

Pure functions only — everything here takes explicit arguments and returns a
dict, so it can be unit-tested without Crossplane, a cluster, or an ocds map.
main.k does the wiring: it reads option("params"), decides which stages are
open, and calls these.

The build order is:

    VM (+ base-OS ansible)  ->  distribution run  ->  kubeconfig upload
                            ->  ClusterAccess     ->  Platform

Each stage is gated on the previous one having actually SUCCEEDED, and every
gate is sticky (see main.k): once a child exists it keeps being emitted, because
not emitting a composed resource is what makes Crossplane delete it — and a
deleted, recreated AnsibleRun re-runs its play against a live machine.
"""

import xplane_cluster_catalog as cat
import yaml
import base64

# --- small helpers ---------------------------------------------------------

# The ansible-run XR takes vars as "key+-value" strings; the catalog holds them
# as a map so a consumer can override one entry without restating the set.
renderVars = lambda vars: {str:str} -> [str] {
    ["{}+-{}".format(k, v) for k, v in vars]
}

# Inventory in the ansible-run `group+[...]` syntax. The FIRST group gets the
# host; the rest are emitted present-but-empty.
#
# Empty groups are not decoration: sthings.rke.deploy_configure_rke branches on
# `groups['initial_master_node']` and `groups['additional_master_nodes']`, so a
# flat `all+[...]` inventory fails with an undefined-group error. Header-only
# INI sections register as existing-but-empty, which is what the role's
# `in groups[...]` tests need.
renderInventory = lambda groups: [str], ip: str -> [str] {
    # No enumerate() in KCL — index by position against the first element.
    [('{}+["{}"]'.format(g, ip) if g == groups[0] else "{}+[]".format(g)) for g in groups]
}

# Every varsFile entry that must carry the cluster name, for EVERY stage.
#
# `cluster_name` alone is not enough and never was: sthings.container.kind does
# not read it — it names the cluster from `kind_cluster_name` and otherwise uses
# the play's own default, `dev`. So a ClusterStack for `kindstack-test` built a
# kind cluster called `dev`, and the Platform's Cni child pointed cilium at
# `kindstack-test-control-plane`, a container that does not exist. With
# kubeProxyReplacement that deadlocks rather than degrades: the 10.96.0.1 VIP is
# not programmed until cilium is up, so there is no fallback path to the API
# (crossplane-configurations#232).
#
# APPLIED TO BOTH STAGES, deliberately. upload_kubeconfig_vault derives
# kubeconfig_path from `kind_cluster_name` too, and before this both plays
# defaulted to `dev` and therefore agreed by accident — setting the name in the
# distribution stage only would have broken a working upload.
#
# WHICH keys is a catalog fact (Distribution.clusterNameVars), not a branch on
# the distribution name here: the consumer states "the name goes everywhere it
# is read", the catalog states where that is.
clusterNameVars = lambda distribution: str, cluster: str -> [str] {
    ["{}+-{}".format(k, cluster) for k in ["cluster_name"] + cat.getDistribution(distribution).clusterNameVars]
}

# Per-stage ansible overrides. `ansible.extraCollections` is the shared list; a
# stage entry is MERGED OVER it rather than replacing it, so the common case
# stays a single list.
#
# Why per stage at all: the shared list is passed to every run, so pinning one
# collection for the base-OS stage silently replaced the default set for the k3s
# stage too. On the first live build that meant restating sthings-rke — needed
# only by the distribution stage — in order to bump sthings-baseos, needed only
# by the base-OS stage.
stageAnsible = lambda spec: {str:any}, stage: str -> {str:any} {
    _ans = spec?.ansible or {}
    _stages = _ans?.stages or {}
    _over = _stages[stage] if stage in _stages else {}
    _shared = {k: v for k, v in _ans if k not in ["stages"]}

    # KCL's `|` UNIFIES, it does not override: a key holding a list on BOTH
    # sides is a conflict ("conflicting values on the attribute ..."), not a
    # replacement. Drop the overridden keys from the shared side first, so the
    # union has nothing to conflict about. Unit tests with literal dicts did not
    # catch this — it only surfaced rendering a real XR.
    {k: v for k, v in _shared if k not in _over} | _over
}

# --- the VM child ----------------------------------------------------------

# provider -> the kind vmChild emits for it. Lives here rather than in main.k
# because it is the same fact the `if _provider ==` chain below encodes, and
# because `groupOf` is checked against it: a provider added to this map without
# a group entry is a compile error, not a Usage that guards nothing.
#
# An unknown or absent provider is proxmox, matching vmChild's `else` branch.
vmKindOf = {
    "proxmox" = "NativeProxmoxVM"
    "vsphere" = "NativeVsphereVM"
    "harvester" = "HarvesterVM"
}

vmKind = lambda provider: str -> str {
    vmKindOf[provider] or vmKindOf["proxmox"]
}

# --- who builds the machine: this stack, or Rancher (0.22.0) ---------------
# On the rancher path there are two ways to get a node, and they differ in who
# creates the VM:
#
#   generic    this stack builds the VM (NativeProxmoxVM, NativeVsphereVM,
#              HarvesterVM), the base-OS play prepares it and the join play
#              registers it with the command Rancher publishes. A custom-node
#              cluster.
#   harvester  RANCHER builds the VM. Harvester is registered in Rancher as a
#              cloud provider, so the RancherCluster gets a machine pool backed
#              by a HarvesterConfig, and Rancher creates, boots and joins the
#              node itself -- the way `tabletennis` was built on crossplane-mgmt.
#
# For `provider: harvester` the second one is the DEFAULT. The first builds a VM
# its own ansible stages cannot log into (no cloud-init users, ssh_pwauth false,
# crossplane-configurations#503), while Rancher's node driver carries its own
# cloud-init and needs no play at all. An order can still ask for the custom-
# node shape with `spec.rancher.infrastructure: generic`.
#
# Only `harvester` has a node driver behind it here; `infrastructure: harvester`
# with another provider is a contradiction and fails the render.
MACHINE_POOL_PROVIDERS = ["harvester"]

rancherInfrastructure = lambda spec: {str:any} -> str {
    _provider = spec?.provider or "proxmox"
    _r = spec?.rancher or {}
    _default = "harvester" if _provider in MACHINE_POOL_PROVIDERS else "generic"
    _infra = _r?.infrastructure or _default
    assert _infra == "generic" or _provider in MACHINE_POOL_PROVIDERS, "rancher.infrastructure '" + _infra + "' needs provider " + " or ".join(MACHINE_POOL_PROVIDERS) + ", not '" + _provider + "' -- Rancher can only build machines on a cloud it has a node driver for"
    _infra
}

isMachinePool = lambda spec: {str:any} -> bool {
    """True when RANCHER builds the machines (a machine pool), not this stack."""
    cat.getDistribution(spec?.distribution or "k3s").provisioner == "rancher" and rancherInfrastructure(spec) != "generic"
}

vmChild = lambda name: str, ns: str, spec: {str:any}, size: any -> {str:any} {
    _provider = spec?.provider or "proxmox"
    _cluster = spec?.clusterName or name
    _vm = spec?.vm or {}
    _ans = stageAnsible(spec, "baseos")

    # Base-OS stage. vm_hostname is not cosmetic on Proxmox: bpg cloud-init
    # cannot set the guest hostname without a snippets datastore, so
    # sthings.baseos.setup does it from this var.
    # setHostname defaults TRUE, but is a knob rather than a hard-wire: the var
    # needs sthings-baseos >= 26.5.695, and on an older collection set it is
    # SILENTLY IGNORED — the guest simply keeps the template hostname with no
    # error anywhere. A fleet still on an older pin can turn it off and know why
    # the hostname is not set, instead of wondering.
    _setHostname = _ans?.setHostname if "setHostname" in _ans else True
    _hostnameVars = ["vm_hostname+-{}".format(_cluster)] if _setHostname else []
    _baseVars = [
        "manage_filesystem+-true"
        "update_packages+-true"
    ] + _hostnameVars + (_ans?.extraVars or [])

    # extraPlaybooks run AFTER setup, in the same run and with the same varsFile.
    # The hook exists for what has to be on the machine before the next stage
    # can reach anything: in LabDA the Rancher answers only under
    # 4sthings.tiab.ssc.sva.de, which the lab resolver cannot resolve, so a node
    # has to be pointed at the zone's PowerDNS (sthings.baseos.dns_zones) before
    # the join stage curls it (crossplane-configurations#508). Appended, never
    # replacing setup: the base-OS stage without setup is not a base-OS stage.
    _ansible = {
        enabled = True
        playbooks = ["sthings.baseos.setup"] + (_ans?.extraPlaybooks or [])
        varsFile = _baseVars
        crossplaneProviderConfig = _ans?.crossplaneProviderConfig or "in-cluster"
        pipelineNamespace = _ans?.pipelineNamespace or "tekton-ci"
        if _ans?.extraCollections:
            extraCollections = _ans.extraCollections
        if _ans?.ansibleWorkingImage:
            ansibleWorkingImage = _ans.ansibleWorkingImage
    }

    _common = {
        metadata = {
            name = "{}-vm".format(name)
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = "vm"}
        }
    }

    # vsphere and proxmox differ only in FIELD NAMES; staging, gating and
    # everything downstream are identical (crossplane-configurations#168,
    # option A). Harvester breaks that symmetry and is therefore written out in
    # full rather than folded into the others:
    #
    #   - the boot disk is a PVC of its own (`volume`), not a `disk` field
    #   - cpu is an OBJECT (cores/sockets/threads), and the scheduler wants a
    #     separate `resources.cpu` string on top of it
    #   - memory is a quantity string, not a number of MiB
    #   - cloud-init is a first-class block with a REQUIRED vmName/hostname
    #   - ansible.enabled defaults to FALSE there, so the base-OS stage has to
    #     be switched on explicitly or the cluster never gets provisioned
    #
    # Sizes are strings in the catalog (cpu "4", memory "8192" MiB, disk "64"
    # GiB); the suffixes below are what turns them into Kubernetes quantities.
    _res = {
        if _provider == "harvester":
            apiVersion = "resources.stuttgart-things.com/v1alpha1"
            kind = "HarvesterVM"
            spec = {
                environmentConfig = spec?.environmentConfig or "labul"
                volume = {
                    pvcName = "{}-disk-0".format(_cluster)
                    storage = "{}Gi".format(size.disk)
                    if _vm?.imageId:
                        imageId = _vm.imageId
                }
                cloudInit = {
                    vmName = _cluster
                    hostname = _cluster
                }
                vm = {
                    cpu.cores = int(size.cpu)
                    resources = {
                        cpu = size.cpu
                        memory = "{}Mi".format(size.memory)
                    }
                }
                # NOT optional: the XRD defaults this to false, and without it
                # the VM comes up bare -- no base OS, no kubernetes, and the
                # ClusterStack waits forever on a stage that was never emitted.
                ansible = _ansible | {enabled = True}
            }
        elif _provider == "vsphere":
            apiVersion = "resources.stuttgart-things.com/v1alpha1"
            kind = "NativeVsphereVM"
            spec = {
                environmentConfig = spec?.environmentConfig or "labul"
                vm = {
                    name = _cluster
                    cpu = size.cpu
                    ram = size.memory
                    disk = size.disk
                    if _vm?.templateUuid:
                        templateUuid = _vm.templateUuid
                }
                ansible = _ansible
            }
        else:
            apiVersion = "resources.stuttgart-things.com/v1alpha1"
            kind = "NativeProxmoxVM"
            spec = {
                environmentConfig = spec?.environmentConfig or "labul"
                vm = {
                    name = _cluster
                    cpu = size.cpu
                    memory = size.memory
                    disk = size.disk
                    if _vm?.templateVmId:
                        templateVmId = _vm.templateVmId
                }
                cloudInit = {
                    ipv4Address = _vm?.ipv4Address or "dhcp"
                }
                ansible = _ansible
            }
    }
    _res | _common
}

# --- the two ansible stages ------------------------------------------------
# Per-stage re-run IDs. NOT one global runID: bumping that renamed EVERY stage,
# so repairing the kubeconfig upload also re-ran the k3s install against a live
# cluster — observed on the first live build, and exactly the hazard the fleet's
# hand-written XRs warn about in their headers. A re-run has to name its stage.
#
# The base-OS stage is deliberately absent: it runs from the VM XR's own
# spec.ansible, whose XRD has no runID, so it is not expressible from here.
runIDFor = lambda spec: {str:any}, stage: str -> str {
    _ids = spec?.runIDs or {}
    str(_ids[stage]) if stage in _ids else ""
}

_ansibleRun = lambda name: str, ns: str, stage: str, spec: {str:any}, playbooks: [str], vars: [str], inventory: [str], vaultSecret: str, extraEnvSecret: str -> {str:any} {
    _ans = stageAnsible(spec, stage)
    _runID = runIDFor(spec, stage)
    _suffix = "-{}".format(_runID) if _runID else ""
    _runName = "{}-{}{}".format(name, stage, _suffix)
    {
        apiVersion = "resources.stuttgart-things.com/v1alpha1"
        kind = "AnsibleRun"
        metadata = {
            name = "{}-{}".format(name, stage)
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = stage}
        }
        spec = {
            pipelineRunName = _runName
            namespace = _ans?.pipelineNamespace or "tekton-ci"
            ansiblePlaybooks = playbooks
            ansibleVarsFile = vars
            ansibleVarsInventory = inventory
            crossplaneObjectName = _runName
            crossplaneNamespace = ns
            crossplaneProviderConfig = _ans?.crossplaneProviderConfig or "in-cluster"
            # Emitted only when non-empty, so the distribution run's params stay
            # byte-identical to before this field existed.
            if vaultSecret:
                vaultSecretName = vaultSecret
            # The Rancher join reads its registration command from the
            # environment, not from varsFile: the command carries a token, and
            # varsFile lands in a ConfigMap. Empty for every other stage, so
            # their params stay byte-identical.
            if extraEnvSecret:
                extraEnvSecretName = extraEnvSecret
            if _ans?.extraCollections:
                ansibleExtraCollections = _ans.extraCollections
            if _ans?.extraCollections:
                installExtraCollections = "true"
            if _ans?.ansibleWorkingImage:
                ansibleWorkingImage = _ans.ansibleWorkingImage
        }
    }
}

distributionRun = lambda name: str, ns: str, spec: {str:any}, ip: str -> {str:any} {
    _cluster = spec?.clusterName or name
    _dist = cat.getDistribution(spec?.distribution or "k3s")
    _vars = renderVars(_dist.vars) + clusterNameVars(spec?.distribution or "k3s", _cluster) + (stageAnsible(spec, "distribution")?.extraVars or [])
    _ansibleRun(name, ns, "distribution", spec, _dist.playbooks, _vars, renderInventory(_dist.inventoryGroups, ip), "", "")
}

# --- kube-apiserver OIDC on the ansible path (0.32.0, stuttgart-things#5016 A3)
# The rancher path hands the lab's AuthenticationConfiguration to Rancher
# (rancher-cluster spec.apiserverAuthentication). Here the distribution play
# writes it: sthings.rke.rke2_cluster takes it as the DICT
# rke2_authentication_config, writes it to /etc/rancher/rke2/authn/ and adds
# kube-apiserver-arg authentication-config= (deploy-configure-rke #56).
#
# It goes in through the AnsibleRun's `varsFile` (base64 YAML, deep-merged over
# the key+-value vars by the Tekton task), not as a key+-value string: those are
# flat strings, the config is a nested document. The file comes from the
# cluster EnvironmentConfig (`apiserverAuthenticationConfig`, the same key and
# the same lab file as the rancher environment), never from the order.
#
# Refused at render time rather than discovered on the node:
#   - not rke2: the k3s path of the role has no authentication config;
#   - Jinja in the file: ansible templates every var, and a `{{` inside this
#     dict is what turned it into a string and kept machinery-dev's apiserver
#     down for 25 minutes (#4878);
#   - an apiVersion the stack's kube-apiserver does not serve (v1 from 1.34);
#   - sthings-rke older than 26.1124.1555 (the issuer check before the file
#     goes live) or not pinned at all: the working image's bundled collection is
#     not a version anyone can read off the order.
APISERVER_AUTHN_MIN_RKE = [26, 1124, 1555]

apiserverAuthnOn = lambda spec: {str:any} -> bool {
    ((spec?.ansible or {})?.apiserverAuthentication or {})?.enabled or False
}

# The last `key+-value` wins, as in the vars file the task writes.
effectiveDistVar = lambda spec: {str:any}, key: str -> str {
    _base = str(cat.getDistribution(spec?.distribution or "k3s").vars[key] or "")
    _over = [v[len(key) + 2::] for v in (stageAnsible(spec, "distribution")?.extraVars or []) if v.startswith(key + "+-")]
    _over[-1] if _over else _base
}

rkeAuthnVersionOk = lambda collections: [str] -> bool {
    _names = [c.split("/")[-1] for c in collections]
    _found = [[int(x) for x in n[len("sthings-rke-"):-len(".tar.gz"):].split(".")] for n in _names if n.startswith("sthings-rke-") and n.endswith(".tar.gz")]
    len(_found) > 0 and all v in _found {
        v[0] > APISERVER_AUTHN_MIN_RKE[0] or (v[0] == APISERVER_AUTHN_MIN_RKE[0] and (v[1] > APISERVER_AUTHN_MIN_RKE[1] or (v[1] == APISERVER_AUTHN_MIN_RKE[1] and v[2] >= APISERVER_AUTHN_MIN_RKE[2])))
    }
}

apiserverAuthnVarsFile = lambda spec: {str:any}, env: {str:any} -> str {
    _dist = spec?.distribution or "k3s"
    assert _dist == "rke2", "ansible.apiserverAuthentication needs distribution rke2 (the k3s play writes no authentication config); got {}".format(_dist)
    _raw = str(env?.apiserverAuthenticationConfig or "")
    assert _raw, "ansible.apiserverAuthentication is set, but the cluster EnvironmentConfig has no apiserverAuthenticationConfig"
    assert "{{" not in _raw and "{%" not in _raw, "apiserverAuthenticationConfig contains Jinja; ansible would template it (#4878)"
    _doc = yaml.decode(_raw)
    assert _doc?.kind == "AuthenticationConfiguration", "apiserverAuthenticationConfig is not an AuthenticationConfiguration"
    _minor = int((effectiveDistVar(spec, "rke2_k8s_version").lstrip("v").split(".") + ["0", "0"])[1])
    _api = "apiserver.config.k8s.io/v1" if _minor >= 34 else "apiserver.config.k8s.io/v1beta1"
    assert _doc?.apiVersion == _api, "apiserverAuthenticationConfig is {}, but rke2 1.{} serves {}".format(_doc?.apiVersion, _minor, _api)
    assert rkeAuthnVersionOk(stageAnsible(spec, "distribution")?.extraCollections or []), "ansible.apiserverAuthentication needs sthings-rke >= 26.1124.1555 pinned in ansible.extraCollections (or stages.distribution)"
    base64.encode(yaml.encode({rke2_authentication_config = _doc}))
}

# Wraps distributionRun so its signature (and every render without the switch)
# stays as it was.
withApiserverAuthn = lambda run: {str:any}, spec: {str:any}, env: {str:any} -> {str:any} {
    run | {spec = run.spec | {varsFile = apiserverAuthnVarsFile(spec, env)}} if apiserverAuthnOn(spec) else run
}

kubeconfigRun = lambda name: str, ns: str, spec: {str:any}, ip: str -> {str:any} {
    _cluster = spec?.clusterName or name
    _stage = cat.kubeconfigStage

    # Where the kubeconfig sits on the node differs per distribution, and the
    # upload play cannot guess: its default is
    # `/home/{{ ansible_user }}/.kube/{{ kind_cluster_name }}` — a KIND path,
    # with kind_cluster_name defaulting to `dev`.
    #
    #   k3s   /etc/rancher/k3s/k3s.yaml
    #   rke2  /etc/rancher/rke2/rke2.yaml
    #   kind  no override — the play's own default is correct, precisely BECAUSE
    #         clusterNameVars sets kind_cluster_name in THIS stage too. Hard-
    #         coding it here would need ansible_user, which this module does not
    #         know.
    #
    # rke2 was added on 2026-08-11 with catalog 0.4.0. Without it an rke2
    # ClusterStack inherits the kind default and the upload looks for
    # /home/sthings/.kube/dev on a host that only has
    # /etc/rancher/rke2/rke2.yaml — verified on the reference-run VM. That is
    # the same shape of bug as crossplane-configurations#232: a distribution-
    # specific fact the consumer has to supply, invisible to `crossplane render`.
    _serverPaths = {
        k3s = "/etc/rancher/k3s/k3s.yaml"
        rke2 = "/etc/rancher/rke2/rke2.yaml"
    }
    _dist = spec?.distribution or "k3s"

    # A rancher entry names the SERVER it provisions (serverDistro): on a
    # machine pool this stage fetches Rancher's k3s or rke2 admin kubeconfig.
    _srv = cat.getDistribution(_dist).serverDistro or _dist
    _paths = ["kubeconfig_path+-" + _serverPaths[_srv]] if _srv in _serverPaths else []

    # extraVars belongs here too. It was wired into the base-OS and
    # distribution stages only, so an override aimed at THIS stage —
    # secret_path_kubeconfig is the obvious one — vanished without a word:
    # the XRD documents the field, nothing rejects the value, and the
    # rendered varsFile simply does not contain it.
    _vars = renderVars(_stage.vars) + clusterNameVars(_dist, _cluster) + _paths + (stageAnsible(spec, "kubeconfig")?.extraVars or [])

    # STATED EXPLICITLY, even though `vault` is also ansible-run's own default.
    # Which Vault the upload authenticates against is a decision this module
    # makes, not one it inherits: if ansible-run's default ever moves, an
    # unset field here would follow it silently and the upload would write
    # kubeconfigs into whatever Vault that is.
    #
    # `vault` is CORRECT and `vault-kubeconfigs` WAS WRONG, which is the reverse
    # of what this comment said until 0.4.1. The old claim — "vault points at the
    # infra Vault and carries no AppRole" — described kind1 in July 2026 and has
    # not been true since: secrets/vault.enc.yaml carries VAULT_ADDR
    # https://vault-vsphere.labul.sva.de:8200 plus the AppRole that owns the
    # kubeconfigs mount (policy `superuser`), and the infra credential moved to
    # its own blob, `vault-infra`. The two names cannot collide any more.
    #
    # Nothing ever created a Secret called `vault-kubeconfigs`. The fleet's
    # sops-git-secrets chart derives a Secret's name from metadata.name inside
    # its encrypted blob, so the name could only have come from a fourth blob
    # duplicating a credential that is already on every cluster — a second copy
    # to rotate, and a silent breakage the day someone rotates only one. Verified
    # on u26-kind3 (2026-08-12): VAULT_ADDR, VAULT_ROLE_ID and VAULT_SECRET_ID of
    # a hand-made `vault-kubeconfigs` sha256-matched `vault` exactly.
    #
    # So an rke2/k3s upload on a fresh machinery cluster failed with "failed to
    # determine alias name from login request" — the same symptom the old comment
    # blamed on leaving the field unset — until someone hand-created the alias.
    #
    # NOT the same name as ClusterAccess's kubeconfigProviderConfigRef below,
    # which stays `vault-kubeconfigs`: that is a ClusterProviderConfig created by
    # the provider-kubeconfig-vault chart, not a Secret.
    _vaultSecret = (spec?.kubeconfig or {})?.vaultSecretName or "vault"
    _ansibleRun(name, ns, "kubeconfig", spec, _stage.playbooks, _vars, renderInventory(_stage.inventoryGroups, ip), _vaultSecret, "")
}

# --- the rancher path ------------------------------------------------------
# One stage instead of two. On the ansible path the distribution run installs
# Kubernetes and a second run uploads the kubeconfig; here Rancher installs it
# (the node runs the registration command Rancher published) and the SAME play
# uploads the kubeconfig, because both need this node at this moment.
joinRun = lambda name: str, ns: str, spec: {str:any}, ip: str, nodeCommandSecret: str -> {str:any} {
    _cluster = spec?.clusterName or name
    _dist = cat.getDistribution(spec?.distribution or "k3s")
    _kc = spec?.kubeconfig or {}

    # The same credential the ansible path uses for its upload stage — the play
    # writes to kubeconfigs/<cluster> with it.
    _vaultSecret = _kc?.vaultSecretName or "vault"
    _vars = renderVars(_dist.vars) + clusterNameVars(spec?.distribution or "k3s", _cluster) + (stageAnsible(spec, "join")?.extraVars or [])
    _ansibleRun(name, ns, "join", spec, _dist.playbooks, _vars, renderInventory(_dist.inventoryGroups, ip), _vaultSecret, nodeCommandSecret)
}

# --- multi-node: nodes 2..N on the rancher custom-node path (0.26.0) --------
# An order with nodes > 1 -- or a deprecated alias, medium-ha / app-ha --
# builds that many VMs, each one an etcd + control-plane + worker node of the
# cluster Rancher created (crossplane-configurations#170). Only here: the ansible path installs with
# deploy_configure_rke and stays single-node (its catalog entries reject the
# size), and a machine pool is sized by Rancher (asserted below).
#
# NODE 1 IS TODAY'S PATH, UNCHANGED: `{name}-vm`, the base-OS stage in its own
# spec.ansible, then `{name}-join`, which registers it AND uploads the
# kubeconfig. Every single-node child renders byte-identical to 0.25.x.
#
# NODES 2..N are `{name}-vm-2` .. `{name}-vm-N`, emitted once node 1's join
# SUCCEEDED. Each runs base OS and join in ONE run -- its own VM XR's
# spec.ansible -- with rancher_upload_kubeconfig false: one node publishes the
# kubeconfig, and it is node 1. Why one run on the VM XR and not a VM plus a
# separate `{name}-join-K` AnsibleRun:
#
#   - the VM XRs already make their run sticky (re-emitted verbatim once it has
#     a pipelineRunName) and publish its verdict as share.ansibleSucceeded --
#     the two things main.k's _reemit/_sealed rebuild by hand for node 1. A
#     separate run per extra node would need that machinery N-1 more times, and
#     its own IP flap guard.
#   - nothing has to happen between base OS and join on an extra node. Node 1
#     needs the split because the VM must not even boot before Rancher has a
#     registration command; by the time nodes 2..N are emitted it exists.
#
# The cost: no runIDs lever for an extra node's join (the base-OS stage never
# had one either). A failed extra node is rebuilt by deleting its VM XR.
#
# ORDER: Rancher picks the init node itself, from the nodes that registered.
# Joining 2..N only after node 1's join succeeded -- which waits for node 1's
# admin kubeconfig, i.e. a running API server -- means node 1 IS the init node,
# so the kubeconfig node 1 published points at the etcd that bootstrapped.

# The order's `nodes` as written; 0 = not set (0.27.0). The catalog decides
# what unset means: one node for a t-shirt, three for a deprecated alias
# (medium-ha, app-ha). Kept apart from the size, and not defaulted to 1 here
# or in the XRD: a default would turn a live `app-ha` order into `app-ha` +
# `nodes: 1`, which the catalog refuses as a contradiction.
orderNodes = lambda spec: {str:any} -> int {
    int(spec?.nodes or 0)
}

# The order's shape: one node's cpu/memory/disk, masters = the node count.
# Fails loudly on an unknown size, a count other than 1/3/5 and an alias that
# contradicts `nodes`.
orderShape = lambda spec: {str:any} -> any {
    cat.getShape(spec?.size or "medium", orderNodes(spec))
}

# The shape's node count on the custom-node path, else 1.
nodeCount = lambda spec: {str:any}, size: any -> int {
    _masters = (size?.masters or 1) if size else 1
    _masters if (isRancherProvisioner(spec) and not isMachinePool(spec)) else 1
}

# Fails the render on shapes that would build fewer or broken nodes. Size and
# nodes are immutable on the XRD, so this can only ever refuse a NEW order.
assertMultiNode = lambda spec: {str:any}, size: any -> bool {
    _masters = (size?.masters or 1) if size else 1
    _provider = spec?.provider or "proxmox"
    _ip = (spec?.vm or {})?.ipv4Address or "dhcp"
    # Rancher sizes a machine pool by its own quantity, which is 1 here.
    assert _masters == 1 or not isMachinePool(spec), "the order asks for " + str(_masters) + " nodes, but a Rancher machine pool (provider harvester) is sized by Rancher with quantity 1 -- multi-node is the custom-node path only (rancher.infrastructure: generic, provider proxmox or vsphere)"

    # HarvesterVM has no spec.ansible.extraEnvSecretName, so an extra node could
    # not read the registration command.
    assert _masters == 1 or _provider != "harvester", "the order asks for " + str(_masters) + " nodes, but provider harvester cannot hand an extra node the registration command (HarvesterVM has no ansible.extraEnvSecretName) -- use proxmox or vsphere"
    # One static address cannot be three nodes'.
    assert _masters == 1 or _ip == "dhcp", "the order asks for " + str(_masters) + " nodes, but vm.ipv4Address pins ONE static address (" + _ip + ") -- every node would get it; leave it unset (dhcp) on a multi-node order (crossplane-configurations#170)"
    True
}

# [2..N]; empty for a single node.
extraNodeIndices = lambda count: int -> [int] {
    [i for i in range(2, count + 1)]
}

extraNodeName = lambda name: str, index: int -> str {
    "{}-vm-{}".format(name, index)
}

# The join stage's vars on an extra node. Distribution vars without the upload
# (one node publishes the kubeconfig, node 1), all three roles stated rather
# than left to the play's defaults -- the role choice is this module's, and a
# changed default upstream must not turn the second etcd member into a worker.
EXTRA_NODE_JOIN_VARS = {
    rancher_upload_kubeconfig = "false"
    rancher_node_etcd = "true"
    rancher_node_controlplane = "true"
    rancher_node_worker = "true"
}

# Read only by the upload, which an extra node does not run.
EXTRA_NODE_DROPPED_VARS = ["rancher_kubeconfig_path"]

extraNodeChild = lambda name: str, ns: str, spec: {str:any}, size: any, index: int, nodeCommandSecret: str -> {str:any} {
    _cluster = spec?.clusterName or name
    _host = "{}-{}".format(_cluster, index)
    _distName = spec?.distribution or "k3s"
    _dist = cat.getDistribution(_distName)
    _base = stageAnsible(spec, "baseos")
    _join = stageAnsible(spec, "join")
    _r = spec?.rancher or {}

    # Base-OS half: node 1's base-OS varsFile with this node's hostname. The
    # hostname is what Rancher names the node after, so it has to differ.
    _setHostname = _base?.setHostname if "setHostname" in _base else True
    _baseVars = [
        "manage_filesystem+-true"
        "update_packages+-true"
    ] + (["vm_hostname+-{}".format(_host)] if _setHostname else []) + (_base?.extraVars or [])

    # Join half: node 1's join varsFile, upload off, roles explicit. Filtered
    # rather than merged with `|`, which unifies instead of overriding.
    _distVars = {k: v for k, v in _dist.vars if k not in EXTRA_NODE_JOIN_VARS and k not in EXTRA_NODE_DROPPED_VARS}
    _joinVars = renderVars(_distVars) + renderVars(EXTRA_NODE_JOIN_VARS) + clusterNameVars(_distName, _cluster) + (_join?.extraVars or [])

    # The run has to live where the registration Secret is: ansible-run reads
    # extraEnvSecretName from the PipelineRun's namespace. Same expression the
    # RancherCluster child publishes it with.
    _secretNs = (_r?.nodeRegistration or {})?.secretNamespace or _join?.pipelineNamespace or "tekton-ci"
    _collections = dedup((_base?.extraCollections or []) + (_join?.extraCollections or []))
    _image = _join?.ansibleWorkingImage or _base?.ansibleWorkingImage or ""

    _ansible = {
        enabled = True
        # setup + the base-OS hooks (dns_zones in LabDA: the node has to resolve
        # the Rancher before it can join) + the join itself.
        playbooks = dedup(["sthings.baseos.setup"] + (_base?.extraPlaybooks or []) + _dist.playbooks)
        # Deduplicated: a SHARED ansible.extraVars reaches both stages, and two
        # identical lines in one varsFile help nobody.
        varsFile = dedup(_baseVars + _joinVars)
        crossplaneProviderConfig = _join?.crossplaneProviderConfig or _base?.crossplaneProviderConfig or "in-cluster"
        pipelineNamespace = _secretNs
        extraEnvSecretName = nodeCommandSecret
        if _collections:
            extraCollections = _collections
        if _image:
            ansibleWorkingImage = _image
    }

    # The node-1 VM with this node's name, minus its ansible block. vmChild
    # takes the VM name from clusterName; filtered first, see _distVars.
    _vm = vmChild(name, ns, {k: v for k, v in spec if k != "clusterName"} | {clusterName = _host}, size)
    {
        apiVersion = _vm.apiVersion
        kind = _vm.kind
        metadata = {
            name = extraNodeName(name, index)
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = "vm-{}".format(index)}
        }
        spec = {k: v for k, v in _vm.spec if k != "ansible"} | {ansible = _ansible}
    }
}

# The RancherCluster child: Rancher creates the cluster, and its
# nodeRegistration Secret is what the VM's join stage waits for.
#
# publish is forced on and secretNamespace defaults to the ansible pipeline
# namespace, because ansible-run reads extraEnvSecretName from the PipelineRun's
# namespace — not from next to this XR. A registration command published only
# beside the XR is a command the join cannot read.
#
# On a MACHINE POOL there is no join: Rancher builds and joins the node itself,
# at the static address `nodeIP` this stack reserved in clusterbook (see
# nodeReservation below). The address is also written to an annotation, so a
# momentarily unreadable reservation cannot rewrite the node's network config.
NODE_IP_ANNOTATION = "cluster.stuttgart-things.com/node-ip"

# Whether something other than the distribution brings a StorageClass: the
# storage-platform AppSets (a profile such as storage-openebs) or the Platform's
# own openebs app.
providesStorage = lambda spec: {str:any} -> bool {
    profileLabels(spec)?["storage-platform"] == "true" or bool((((spec?.platform or {})?.apps or {})?.openebs or {})?.enabled)
}

# k3s bundles local-path as a DEFAULT StorageClass, and openebs-hostpath is one
# too — labda-rancher-2 (2026-09-28) came up with both marked default, so a PVC
# without a class landed on whichever the API server picked. When the platform
# brings storage, k3s's is switched off; without it, local-path stays, because
# a cluster with no StorageClass at all is worse than one with two.
#
# Appended to whatever `disable` the catalog and the XR produced rather than
# merged with `|`, so an XR that sets its own `disable` keeps it.
#
# k3s only: rke2 bundles no StorageClass, and an unknown key is ignored there.
# CHANGING THIS ON A RUNNING CLUSTER re-plans the node (Rancher restarts the
# k3s server) and k3s deletes the local-path provisioner.
withoutK3sLocalStorage = lambda dist: any, spec: {str:any}, mgc: {str:any} -> {str:any} {
    _disable = mgc?.disable or []
    _add = dist.serverDistro == "k3s" and providesStorage(spec) and "local-storage" not in _disable
    ({k: v for k, v in mgc if k != "disable"} | {disable = _disable + ["local-storage"]}) if _add else mgc
}

rancherChild = lambda name: str, ns: str, spec: {str:any}, appArgocd: {str:any} = {}, size: any = None, nodeIP: str = "", env: {str:any} = {} -> {str:any} {
    _cluster = spec?.clusterName or name
    _dist = cat.getDistribution(spec?.distribution or "k3s")
    _r = spec?.rancher or {}
    _ans = stageAnsible(spec, "join")
    _pool = isMachinePool(spec)

    # On a machine pool `infrastructure` and `harvester` are composed below;
    # on the custom-node path they pass through untouched, as before.
    _passthrough = {k: v for k, v in _r if k not in ["name", "machineGlobalConfig", "nodeRegistration"] + (["infrastructure", "harvester"] if _pool else [])}

    # Catalog first, XR on top: a caller can override one key without
    # restating the set that keeps rke2 out of the network.
    #
    # The same on a machine pool: the node comes up WITHOUT a CNI, and the
    # Platform installs cilium through the node's own admin kubeconfig, which
    # the kubeconfig stage fetches over SSH from the reserved address. Rancher's
    # proxy cannot be that path -- it needs cattle-cluster-agent, which needs a
    # pod network -- and does not have to be.
    _mgc = withoutK3sLocalStorage(_dist, spec, _dist.machineGlobalConfig | (_r?.machineGlobalConfig or {}))
    _nodeReg = (_r?.nodeRegistration or {}) | {
        publish = True
        secretNamespace = (_r?.nodeRegistration or {})?.secretNamespace or _ans?.pipelineNamespace or "tekton-ci"
    }
    {
        apiVersion = "resources.stuttgart-things.com/v1alpha1"
        kind = "RancherCluster"
        metadata = {
            name = "{}-rancher".format(name)
            namespace = ns
            annotations = {
                "krm.kcl.dev/composition-resource-name" = "rancher"
                if _pool and nodeIP:
                    "${NODE_IP_ANNOTATION}": nodeIP
            }
        }
        spec = _passthrough | {
            name = _cluster
            machineGlobalConfig = _mgc
            if _pool:
                infrastructure = rancherInfrastructure(spec)
                harvester = machinePoolHarvester(spec, size, nodeIP, env)
                # Nothing joins by hand, so nothing needs the command -- and it
                # is a credential. Passed through only if the order asks.
                if _r?.nodeRegistration:
                    nodeRegistration = _r.nodeRegistration
            else:
                nodeRegistration = _nodeReg
            # Only when there is something to register or derive — an empty
            # argocd block would be a diff on every existing RancherCluster.
            if (_r?.argocd or spec?.profiles or spec?.secretStores):
                # clusterName resolved: an order may leave it to metadata.name,
                # and the `own` store is named after it (0.25.1).
                argocd = argocdBlock(spec | {clusterName = _cluster}, appArgocd, env)
        }
    }
}

# The HarvesterConfig of a machine pool: sizing from the catalog size, the
# static address as cloud-init networkData, and the order's
# `spec.rancher.harvester` on top. The catalog keeps memory in MiB and disk in
# GiB as strings; the RancherCluster XRD wants integer GiB for both.
#
# The infra identity (cloud credential, image, network, VM namespace, SSH user)
# is deliberately NOT set here: rancher-cluster falls back to its own
# EnvironmentConfig for those, which is where a lab's Harvester is described
# once. Writing a default here would override that for every order.
#
# One node: assertMultiNode rejects nodes > 1 (and the deprecated multi-node
# aliases) on a machine pool before this runs.
machinePoolHarvester = lambda spec: {str:any}, size: any, nodeIP: str = "", env: {str:any} = {} -> {str:any} {
    _user = (spec?.rancher or {})?.harvester or {}
    _sized = {
        cpuCount = int(size.cpu)
        memorySize = int(int(size.memory) / 1024)
        diskSize = int(size.disk)
        quantity = 1
        if nodeIP:
            networkData = nodeNetworkData(nodeIP, env)
    } if size else {}
    # KCL's `|` unifies rather than overrides, so drop what the order sets.
    {k: v for k, v in _sized if k not in _user} | _user
}

# --- the machine pool's node address: reserved, then static (0.22.0) -------
# The kubeconfig stage has to reach the node by SSH, and ClusterAccess the API
# server on it -- both BEFORE the cluster has a CNI. Rancher names the VM at
# random and DHCP picks its address, so nothing here could find it. Instead the
# address is decided first: reserved in clusterbook, then handed to the VM as a
# static cloud-init network config (rancher-cluster >= v0.10.0,
# `harvester.networkData`).
#
# That also takes the API address off a DHCP lease, which is what broke
# homerun2-dev's etcd peer URL (harvester#238).
#
# Environment half, in the stack's EnvironmentConfig
# (cluster.stuttgart-things.com/environment):
#
#   machinePool:
#     networkKey: "192.168.10"          clusterbook network to reserve from
#     prefixLength: 24
#     gateway: 192.168.10.1
#     nameservers: [192.168.10.1]
#     clusterbookProviderConfigRef: default   (provider-clusterbook)
#
# The reservation is keyed `<cluster>-node` in clusterbook, NOT `<cluster>`:
# the Argo CD registration reserves the cluster's LoadBalancer address under the
# cluster's own name, and one key would hand both the same address.
NODE_RESERVATION_SUFFIX = "-node"

machinePoolNetwork = lambda spec: {str:any}, env: {str:any} -> {str:any} {
    _n = env?.machinePool or {}
    _envName = spec?.environmentConfig or "(unset)"
    _missing = [k for k in ["networkKey", "prefixLength", "gateway"] if not _n?[k]]
    assert len(_missing) == 0, "machinePool." + ", machinePool.".join(_missing) + " missing in the EnvironmentConfig for environment '" + _envName + "' (label cluster.stuttgart-things.com/environment) -- a machine pool's node gets a static address reserved in clusterbook, and needs the network it lives on"
    _n
}

nodeReservation = lambda name: str, ns: str, spec: {str:any}, env: {str:any} -> {str:any} {
    _cluster = spec?.clusterName or name
    _n = machinePoolNetwork(spec, env)
    {
        apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
        kind = "Object"
        metadata = {
            name = "{}-node-ip".format(name)
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = "node-ip"}
        }
        spec = {
            # IPReservation is a cluster-scoped managed resource, and a
            # namespaced composite cannot compose one directly.
            providerConfigRef = {name = "in-cluster", kind = "ClusterProviderConfig"}
            readiness.policy = "DeriveFromObject"
            forProvider.manifest = {
                apiVersion = "ipreservation.clusterbook.stuttgart-things.com/v1alpha1"
                kind = "IPReservation"
                metadata.name = _cluster + NODE_RESERVATION_SUFFIX
                spec = {
                    forProvider = {
                        networkKey = str(_n.networkKey)
                        clusterName = _cluster + NODE_RESERVATION_SUFFIX
                        count = 1
                        createDNS = False
                    }
                    providerConfigRef = {name = _n?.clusterbookProviderConfigRef or "default", kind = "ClusterProviderConfig"}
                }
            }
        }
    }
}

observedNodeIP = lambda obj: {str:} -> str {
    """The reserved address off an observed nodeReservation, "" until clusterbook answered."""
    _ips = ((((obj?.status?.atProvider or {})?.manifest or {})?.status or {})?.atProvider or {})?.ipAddresses or []
    str(_ips[0]) if _ips else ""
}

# cloud-init network-config v2 for the node. `match: en*` rather than an
# interface name: the name depends on the machine type Harvester gives the VM,
# and matching is what netplan offers for exactly that.
nodeNetworkData = lambda ip: str, env: {str:any} -> str {
    _n = env?.machinePool or {}
    yaml.encode({
        version = 2
        ethernets = {
            nic0 = {
                match.name = "en*"
                dhcp4 = False
                addresses = ["{}/{}".format(ip, _n?.prefixLength or 24)]
                routes = [{to = "default", via = str(_n?.gateway or "")}]
                if _n?.nameservers:
                    nameservers.addresses = [str(x) for x in _n.nameservers]
            }
        }
    })
}

# The kubeconfig stage retries on its own on a machine pool, because nothing
# can tell it when to start: Rancher reports nothing useful while the cluster
# has no CNI, and the VM, the rancher-system-agent and k3s take their time. A
# run against a node that is not up yet fails fast (no SSH, or no k3s.yaml), and
# the next attempt is the same thing a hand-bumped runIDs.kubeconfig does: a new
# PipelineRun under a new name. Capped, so a real failure -- wrong credentials --
# ends as a failed stage and not as an endless loop.
KUBECONFIG_MAX_ATTEMPTS = 12
ATTEMPT_MARK = "-try"

attemptOf = lambda runName: str -> int {
    """The attempt a kubeconfig PipelineRun name carries; 1 when it carries none."""
    _parts = runName.split(ATTEMPT_MARK)
    int(_parts[-1]) if (len(_parts) > 1 and _parts[-1].isdigit()) else 1
}

withAttempt = lambda spec: {str:any}, stage: str, attempt: int -> {str:any} {
    """spec with runIDs.<stage> extended by the attempt, from the second on."""
    _ids = spec?.runIDs or {}
    _rid = str(_ids[stage]) if stage in _ids else ""
    _new = (_rid + ATTEMPT_MARK + str(attempt)) if (attempt > 1 and _rid) else (("try" + str(attempt)) if attempt > 1 else _rid)
    _rest = {k: v for k, v in _ids if k != stage}
    _runIDs = _rest | ({"${stage}": _new} if _new else {})
    {k: v for k, v in spec if k != "runIDs"} | ({runIDs = _runIDs} if _runIDs else {})
}

# --- Argo CD labels and annotations: profiles, derived facts, overrides -----
# rancher-join-test5 carried ~35 hand-written labels and annotations and needed
# five edits after it was ordered. Two different things were mixed in that list:
#
#   CHOICES — which app platforms this cluster runs. Named profiles from the
#   catalog (decision 6.2), so a choice is one word instead of a label set.
#
#   FACTS — values this stack already knows because it composes them: the Vault
#   address, the issuer name, which KV mounts the eso role opens, whether the
#   cluster seeds its own observability entry. Written by hand they drift, and
#   the opt-in gates among them (…/secrets-config,
#   security-platform/external-secrets-stores) assert that a Vault role can read
#   a mount — only the stack that composes the role can state that honestly.
#
# Precedence: profile < derived < spec.rancher.argocd.{labels,annotations}. A
# hand-written value always wins, so nothing a cluster needs is ever blocked.
ESO_AUTH_NAME = "eso"

# `secretStores: [own]` -- the cluster's OWN KV mount, named after it, where the
# environment keeps one per cluster (LabDA's OpenBao, vault.eso.ownMount). It
# becomes the mount `<cluster>` in kv-mounts and `ownKvMount` on the eso auth;
# its policy is composed by the Platform, not looked up in vault.secretStores.
OWN_STORE = "own"
SHARED_WEBHOOK_ENTRY = "_omni-pitcher"

# Later profile wins on a shared key. Two KCL traps shaped this:
#   - a dict comprehension with a repeated key is an EvaluationError, not an
#     overwrite, so `{k: v for p in profiles for k, v in ...}` fails as soon as
#     two profiles share a key;
#   - the first draft accumulated with `_acc := _acc | ...` inside a list
#     comprehension. KCL returned an empty dict without error, and `kcl fmt`
#     then silently DELETED the `:=` expression from the source. The profile
#     tests caught the first; reading the diff caught the second.
# So: flatten to [key, value] pairs in list order, keep each key once, take its
# last value.
mergeLastWins = lambda pairs: [[str]] -> {str:str} {
    _keys = [x[0] for i, x in pairs if x[0] not in [y[0] for y in pairs[:i:]]]
    {k: [x[1] for x in pairs if x[0] == k][-1] for k in _keys}
}

profileLabels = lambda spec: {str:any} -> {str:str} {
    mergeLastWins([[k, v] for p in (spec?.profiles or []) for k, v in cat.getProfile(p).labels])
}

profileAnnotations = lambda spec: {str:any} -> {str:str} {
    mergeLastWins([[k, v] for p in (spec?.profiles or []) for k, v in cat.getProfile(p).annotations])
}

derivedArgocd = lambda spec: {str:any}, appArgocd: {str:any} = {}, env: {str:any} = {} -> {str:any} {
    """Labels and annotations that follow from what this stack composes.

    Returns {labels, annotations}. Asserts the combinations that could only be
    wrong: a store list without the Vault issuer that creates its login, or
    without the eso auth whose mount the stores AppSet assumes.

    appArgocd carries the per-platform secret facts derived from the
    AppSecretProfiles (appSecretArgocd); like the stores they exist only while
    the Platform does.
    """
    _cluster = spec?.clusterName or ""
    _plat = spec?.platform or {}
    _platOn = spec.platformEnabled if "platformEnabled" in spec else True
    _vi = _plat?.vaultIssuer or {}
    _viOn = _platOn and (_vi?.enabled or False)

    # With the Platform off there is no Vault issuer, so there are no stores to
    # derive — and nothing to complain about. `platformEnabled: false` is phase 1
    # of every teardown: asserting here made the whole render fail, Crossplane
    # could no longer remove the Platform, and rancher-join-test6's teardown
    # stopped dead (0.15.2).
    _stores = (spec?.secretStores or []) if _platOn else []
    _cs = _plat?.clusterSecrets or {}
    _csOn = _platOn and (_cs?.enabled or False)
    _obsStore = "observability" in _stores

    # Where the stores read, when that is not the issuer's Vault (LabDA: the
    # OpenBao). The stores AppSet reads this annotation first and falls back to
    # clusterbook.stuttgart-things.com/vault-server.
    _esoAddr = ((env?.vault or {})?.eso or {})?.vaultAddr or ""
    _kvMounts = [_cluster if st == OWN_STORE else st for st in _stores]

    assert len(_stores) == 0 or _viOn, "secretStores needs platform.vaultIssuer.enabled — the stores log in through the Vault Kubernetes auth the Platform creates"

    _register = ((spec?.rancher or {})?.argocd or {})?.register or False

    # rancher-cluster's apiserverAuthentication (stuttgart-things#5016 A3): the
    # kube-apiserver trusts the lab's ZITADEL, so the ZITADEL roles get their
    # ClusterRoleBindings (argocd oidc-rbac-security, opt-in). Without the
    # apiserver half the bindings bind a group no token carries; without the
    # bindings a login authenticates and may do nothing (labul-stack-test2).
    # The AppSet also selects security-platform: "true" -- a profile choice.
    _authnOn = ((spec?.rancher or {})?.apiserverAuthentication or {})?.enabled or False
    {
        labels = {
            # Every platform ApplicationSet puts its Applications into the
            # project named after the cluster, and cluster-projects creates that
            # AppProject only for `auto-project: "true"`. Without it NOTHING
            # deploys — every AppSet reports "references project … which does
            # not exist". A fact of registering, not a profile choice: it was in
            # test5's hand-written list and got lost when rancher-join-test6
            # switched to profiles.
            if _register:
                "auto-project" = "true"
            if _authnOn:
                "security-platform/oidc-rbac" = "true"
            if _viOn:
                # The Platform owns the Vault issuer; the AppSet's own would
                # need annotations nothing sets and collide by name.
                "network-platform/cert-manager-vault-pki" = "false"
            if _stores:
                "security-platform/external-secrets-stores" = "true"
            if _csOn and _obsStore:
                "observability-platform.stuttgart-things.com/secrets-config" = "true"
        } | ((appArgocd?.labels or {}) if _platOn else {})
        annotations = {
            if _viOn and _vi?.vaultAddr:
                "clusterbook.stuttgart-things.com/vault-server" = _vi.vaultAddr
            if _viOn:
                "clusterbook.stuttgart-things.com/wildcard-issuer-name" = _vi?.issuerName or "vault-pki-k8s"
            if _stores:
                "external-secrets.stuttgart-things.com/kv-mounts" = ",".join(_kvMounts)
            if _stores and _esoAddr:
                "external-secrets.stuttgart-things.com/vault-server" = _esoAddr
            if _csOn and _obsStore:
                "observability-platform.stuttgart-things.com/secret-store" = "vault-observability"
                # The webhook token is the omni-pitcher's, shared by every
                # cluster — never the cluster's own entry.
                "observability-platform.stuttgart-things.com/alert-webhook-secret-key" = SHARED_WEBHOOK_ENTRY
            if _csOn and _obsStore and _cs?.path and _cs.path != _cluster:
                "observability-platform.stuttgart-things.com/secret-key" = _cs.path
            # spec.oidc.argocd (#5016 A4): the stack composes the client, so it
            # also turns the login on. An order's own annotation still wins.
            if _platOn and "argocd" in oidcApps(spec) and oidcIssuer(env):
                "cicd-platform.stuttgart-things.com/argocd-oidc-issuer" = oidcIssuer(env)
        } | ((appArgocd?.annotations or {}) if _platOn else {})
    }
}

argocdBlock = lambda spec: {str:any}, appArgocd: {str:any} = {}, env: {str:any} = {} -> {str:any} {
    """spec.rancher.argocd with profiles and derived facts merged under the
    caller's own labels and annotations.

    Asserts that every COMPONENT a profile switches on (`<platform>/<x>: "true"`)
    has its platform umbrella on in the result. The ApplicationSets select on
    both, so a component without its umbrella deploys nothing and says nothing:
    tabletennis turns on storage-platform/cloudnative-pg, which only works next
    to a storage profile.
    """
    _a = (spec?.rancher or {})?.argocd or {}
    _d = derivedArgocd(spec, appArgocd, env)

    # mergeLastWins, NOT `|`. A dict union cannot OVERRIDE a key: KCL treats two
    # different values for the same attribute as a conflict and fails the whole
    # evaluation ("conflicting values on the attribute ..."). The precedence
    # documented above therefore held only for keys no lower layer had set --
    # and the case that matters is exactly a key a profile DOES set: an order
    # asking for storage-platform/nfs-csi-install: "true" could not have it,
    # because storage-openebs sets it to "false" on purpose.
    #
    # Same fix and same reasoning as the profile layer in mergeLastWins above.
    _pairsL = [[k, v] for k, v in profileLabels(spec)]
    _derivedL = [[k, v] for k, v in _d.labels]
    _ownL = [[k, v] for k, v in (_a?.labels or {})]
    _labels = mergeLastWins(_pairsL + _derivedL + _ownL)
    _pairsA = [[k, v] for k, v in profileAnnotations(spec)]
    _derivedA = [[k, v] for k, v in _d.annotations]
    _ownA = [[k, v] for k, v in (_a?.annotations or {})]
    _orphans = sorted([k for k, v in profileLabels(spec) if "/" in k and v == "true" and (_labels[k.split("/")[0]] or "") != "true"])
    assert len(_orphans) == 0, "profiles " + ", ".join(spec?.profiles or []) + " switch on " + ", ".join(_orphans) + " without its platform (" + ", ".join(dedup([k.split("/")[0] for k in _orphans])) + ") — add the matching profile, e.g. storage-openebs for storage-platform"
    _a | {
        labels = _labels
        annotations = mergeLastWins(_pairsA + _derivedA + _ownA)
    }
}

# --- who owns kubeconfigs/<cluster> ----------------------------------------
# The upload writes that entry; until now nothing removed it, so a torn-down
# cluster left its kubeconfig in Vault — rancher-join-test3 and -test4 both did.
#
# This Workspace claims the entry by writing custom_metadata and, on destroy,
# DELETEs <mount>/metadata/<cluster>, which removes every version. It never
# touches the secret data: the join play writes that.
#
# The credential is the WRITER approle in terraform.tfvars form. Its policy
# needs create/update on kubeconfigs/metadata/* — added and verified on the
# infra Vault 2026-09-16 (stuttgart-things/stuttgart-things#2990); before that
# the same call was a 403.
_KUBECONFIG_LIFECYCLE_HCL = """terraform {
  required_providers {
    vault = {
      source  = "hashicorp/vault"
      version = "~> 3.25"
    }
  }
}

variable "vault_addr" {
  type = string
}

variable "metadata_path" {
  type = string
}

variable "cluster_name" {
  type = string
}

variable "vault_role_id" {
  type = string
}

variable "vault_secret_id" {
  type      = string
  sensitive = true
}

provider "vault" {
  address          = var.vault_addr
  skip_tls_verify  = true
  skip_child_token = true

  auth_login {
    path = "auth/approle/login"
    parameters = {
      role_id   = var.vault_role_id
      secret_id = var.vault_secret_id
    }
  }
}

# Owns the ENTRY, never its content: the join play writes the kubeconfig into
# <mount>/data/<cluster> and keeps writing new versions. Writing custom_metadata
# is what marks the entry as Crossplane-owned; destroying this resource DELETEs
# the metadata path, and with it every version.
#
# disable_read: a GET on the metadata path returns a different shape than the
# POST takes, so reading it back would diff forever.
resource "vault_generic_endpoint" "kubeconfig_metadata" {
  path                 = var.metadata_path
  disable_read         = true
  ignore_absent_fields = true

  data_json = jsonencode({
    custom_metadata = {
      "managed-by" = "crossplane"
      "cluster"    = var.cluster_name
    }
  })
}
"""

kubeconfigLifecycle = lambda spec: {str:any} -> {str:any} {
    (spec?.kubeconfig or {})?.lifecycle or {}
}

kubeconfigLifecycleEnabled = lambda spec: {str:any} -> bool {
    """Default follows the provisioner: on for rancher, off for the ansible path.

    Not because the ansible path does not leak the same entry — it does — but
    because turning it on there changes the teardown of clusters that already
    exist. An explicit `enabled` wins either way.
    """
    _l = kubeconfigLifecycle(spec)

    _l.enabled if "enabled" in _l else (cat.getDistribution(spec?.distribution or "k3s").provisioner == "rancher")
}

kubeconfigWorkspace = lambda name: str, ns: str, spec: {str:any} -> {str:any} {
    """The Workspace that owns the Vault entry for this cluster's kubeconfig.

    Values travel as Workspace VARS, not baked into the HCL: the module stays a
    constant, and a cluster name never lands inside a quoted HCL literal.
    """
    _cluster = spec?.clusterName or name
    _kc = spec?.kubeconfig or {}
    _l = kubeconfigLifecycle(spec)
    _addr = _l?.vaultAddr or ""
    assert _addr, "kubeconfig.lifecycle needs vaultAddr — the Workspace that owns the kubeconfig entry of " + _cluster + " has to know which Vault that is; set kubeconfig.lifecycle.enabled to false to keep the entry instead"
    _mount = _l?.mount or "kubeconfigs"
    _path = _kc?.vaultPath or _cluster
    {
        apiVersion = "opentofu.m.upbound.io/v1beta1"
        kind = "Workspace"
        metadata = {
            name = "{}-kubeconfig-vault".format(name)
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = "kubeconfig-vault"}
        }
        spec = {
            providerConfigRef = {
                name = _l?.providerConfigName or "in-cluster"
                kind = "ClusterProviderConfig"
            }
            forProvider = {
                source = "Inline"
                module = _KUBECONFIG_LIFECYCLE_HCL
                vars = [
                    {key = "vault_addr", value = _addr}
                    {key = "metadata_path", value = "{}/metadata/{}".format(_mount, _path)}
                    {key = "cluster_name", value = _cluster}
                ]
                varFiles = [{
                    source = "SecretKey"
                    format = "HCL"
                    secretKeyRef = {
                        name = _l?.credentialSecret or "vault-kubeconfig-writer"
                        key = "terraform.tfvars"
                    }
                }]
            }
        }
    }
}

# --- a READ-ONLY kubeconfig for clusterscope (harvester#753) -----------------
# clusterscope on platform reads the lab's clusters through the OpenBao mount
# `clusterscope`, one entry per cluster, property `kubeconfig`. Those entries
# must NEVER be the admin kubeconfigs in `kubeconfigs`: the ClusterSecretStore
# that reads them can be referenced from any namespace on platform
# (crossplane-configurations#454). Until 0.28.0 each entry was seeded by hand
# (harvester clusters/platform/openbao/platform-eso/seed-clusterscope-kubeconfig.sh);
# this Workspace does the same, opt-in, per ClusterStack:
#
#   1. reads the ADMIN kubeconfig from <kubeconfig mount>/<path> -- only to talk
#      to the cluster, it is never written anywhere,
#   2. creates ServiceAccount, ClusterRole, ClusterRoleBinding and a token
#      Secret `clusterscope-reader` in kube-system -- the seed script's rules,
#      get/list/watch only, NO Secrets, no writes,
#   3. writes a kubeconfig with that token + the cluster CA to
#      <reader mount>/<entry> with custom_metadata managed-by/cluster.
#
# Destroying it deletes the RBAC (and with it the token) and every version of
# the entry. The token lives in the Workspace's TF state only: no outputs, so
# nothing reaches the Workspace's status or the XR's.
#
# NO `${` ANYWHERE IN THIS STRING: KCL interpolates it inside string literals.
# The kubeconfig is built with yamlencode instead of a heredoc for that reason
# (and because yamlencode quotes for us).
_CLUSTERSCOPE_READER_HCL = """terraform {
  required_providers {
    vault = {
      source  = "hashicorp/vault"
      version = "~> 3.25"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.38"
    }
  }
}

variable "vault_addr" {
  type = string
}

variable "admin_mount" {
  type = string
}

variable "admin_path" {
  type = string
}

variable "reader_mount" {
  type = string
}

variable "reader_path" {
  type = string
}

variable "cluster_name" {
  type = string
}

# Empty = the admin kubeconfig's server, as the seed script defaults it.
variable "server" {
  type    = string
  default = ""
}

variable "vault_role_id" {
  type = string
}

variable "vault_secret_id" {
  type      = string
  sensitive = true
}

provider "vault" {
  address          = var.vault_addr
  skip_tls_verify  = true
  skip_child_token = true

  auth_login {
    path = "auth/approle/login"
    parameters = {
      role_id   = var.vault_role_id
      secret_id = var.vault_secret_id
    }
  }
}

# The admin kubeconfig, only to create the RBAC below. Sensitive throughout.
data "vault_kv_secret_v2" "admin" {
  mount = var.admin_mount
  name  = var.admin_path
}

locals {
  admin = yamldecode(data.vault_kv_secret_v2.admin.data["kubeconfig"])
  # The current context, as `kubectl config view --minify` picks it; the first
  # entry when the kubeconfig names none.
  admin_ctx = try(
    [for c in local.admin.contexts : c.context if c.name == local.admin["current-context"]][0],
    local.admin.contexts[0].context
  )
  admin_cluster = try(
    [for c in local.admin.clusters : c.cluster if c.name == local.admin_ctx.cluster][0],
    local.admin.clusters[0].cluster
  )
  admin_user = try(
    [for u in local.admin.users : u.user if u.name == local.admin_ctx.user][0],
    local.admin.users[0].user
  )
  admin_insecure = try(tobool(local.admin_cluster["insecure-skip-tls-verify"]), false)

  server = var.server != "" ? var.server : local.admin_cluster.server

  labels = {
    "app.kubernetes.io/name"    = "clusterscope-reader"
    "app.kubernetes.io/part-of" = "clusterscope"
  }
}

# k3s/rke2 admin kubeconfigs carry a client certificate, Rancher-generated ones
# a token; whichever is absent stays null.
provider "kubernetes" {
  host                   = local.admin_cluster.server
  insecure               = local.admin_insecure
  cluster_ca_certificate = local.admin_insecure ? null : try(base64decode(local.admin_cluster["certificate-authority-data"]), null)
  client_certificate     = try(base64decode(local.admin_user["client-certificate-data"]), null)
  client_key             = try(base64decode(local.admin_user["client-key-data"]), null)
  token                  = try(local.admin_user.token, null)
}

resource "kubernetes_service_account_v1" "reader" {
  metadata {
    name      = "clusterscope-reader"
    namespace = "kube-system"
    labels    = local.labels
  }
}

# EXACTLY what clusterscope reads (its own ClusterRole, clusterscope
# kcl/clusterrole.k, plus ClusterStacks for the order view) -- kept identical to
# seed-clusterscope-kubeconfig.sh. No Secrets, no writes.
resource "kubernetes_cluster_role_v1" "reader" {
  metadata {
    name   = "clusterscope-reader"
    labels = local.labels
  }

  rule {
    api_groups = [""]
    resources  = ["nodes", "namespaces", "pods", "configmaps"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["apps"]
    resources  = ["deployments", "replicasets", "statefulsets", "daemonsets"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["kustomize.toolkit.fluxcd.io"]
    resources  = ["kustomizations"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["source.toolkit.fluxcd.io"]
    resources  = ["gitrepositories", "ocirepositories", "helmrepositories", "helmcharts"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["helm.toolkit.fluxcd.io"]
    resources  = ["helmreleases"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["fluxcd.controlplane.io"]
    resources  = ["fluxinstances"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["gateway.networking.k8s.io"]
    resources  = ["gateways", "httproutes"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["argoproj.io"]
    resources  = ["applications", "applicationsets", "appprojects"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["config.stuttgart-things.com"]
    resources  = ["clusterstacks"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "reader" {
  metadata {
    name   = "clusterscope-reader"
    labels = local.labels
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.reader.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.reader.metadata[0].name
    namespace = kubernetes_service_account_v1.reader.metadata[0].namespace
  }
}

# Long-lived token, filled by the token controller. Deleting it (or destroying
# this Workspace) revokes it.
resource "kubernetes_secret_v1" "token" {
  metadata {
    name      = "clusterscope-reader-token"
    namespace = "kube-system"
    labels    = local.labels
    annotations = {
      "kubernetes.io/service-account.name" = kubernetes_service_account_v1.reader.metadata[0].name
    }
  }
  type                           = "kubernetes.io/service-account-token"
  wait_for_service_account_token = true
}

# kubernetes_secret_v1 hands data back DECODED, hence the base64encode for the
# CA. User name and context follow the seed script.
locals {
  reader_kubeconfig = yamlencode({
    apiVersion = "v1"
    kind       = "Config"
    clusters = [{
      name = var.cluster_name
      cluster = {
        server                       = local.server
        "certificate-authority-data" = base64encode(kubernetes_secret_v1.token.data["ca.crt"])
      }
    }]
    users = [{
      name = "clusterscope-reader"
      user = { token = kubernetes_secret_v1.token.data["token"] }
    }]
    contexts = [{
      name    = var.cluster_name
      context = { cluster = var.cluster_name, user = "clusterscope-reader" }
    }]
    "current-context" = var.cluster_name
  })
}

# delete_all_versions: destroy removes the metadata path, i.e. the whole entry,
# not just the latest version.
resource "vault_kv_secret_v2" "reader" {
  mount               = var.reader_mount
  name                = var.reader_path
  delete_all_versions = true
  data_json           = jsonencode({ kubeconfig = local.reader_kubeconfig })

  custom_metadata {
    data = {
      "managed-by" = "crossplane"
      "cluster"    = var.cluster_name
    }
  }

  depends_on = [kubernetes_cluster_role_binding_v1.reader]
}
"""

clusterscopeReader = lambda spec: {str:any} -> {str:any} {
    (spec?.clusterscope or {})?.reader or {}
}

clusterscopeReaderEnabled = lambda spec: {str:any} -> bool {
    """Default OFF. Explicit opt-in per order.

    Unlike kubeconfig.lifecycle there is no per-provisioner default: this
    creates RBAC ON the built cluster and a credential platform hands out, and
    neither is something an existing stack should start doing after a module
    bump.
    """
    clusterscopeReader(spec)?.enabled or False
}

clusterscopeReaderWorkspace = lambda name: str, ns: str, spec: {str:any} -> {str:any} {
    """The Workspace that writes a READ-ONLY kubeconfig to <mount>/<entry>.

    Values travel as Workspace vars, as on kubeconfigWorkspace: the module stays
    a constant and no name lands inside a quoted HCL literal.
    """
    _cluster = spec?.clusterName or name
    _kc = spec?.kubeconfig or {}
    _lc = kubeconfigLifecycle(spec)
    _r = clusterscopeReader(spec)

    # Same Vault as the kubeconfig lifecycle unless stated: the reader reads the
    # admin kubeconfig from there, and the lab keeps both mounts on one OpenBao.
    _addr = _r?.vaultAddr or _lc?.vaultAddr or ""
    assert _addr, "clusterscope.reader needs vaultAddr (or kubeconfig.lifecycle.vaultAddr) — the Workspace that writes the read-only kubeconfig of " + _cluster + " has to know which Vault holds kubeconfigs/ and clusterscope/"
    {
        apiVersion = "opentofu.m.upbound.io/v1beta1"
        kind = "Workspace"
        metadata = {
            name = "{}-clusterscope-reader".format(name)
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = "clusterscope-reader"}
        }
        spec = {
            providerConfigRef = {
                name = _r?.providerConfigName or _lc?.providerConfigName or "in-cluster"
                kind = "ClusterProviderConfig"
            }
            forProvider = {
                source = "Inline"
                module = _CLUSTERSCOPE_READER_HCL
                vars = [
                    {key = "vault_addr", value = _addr}
                    # The admin kubeconfig: where the upload wrote it and
                    # ClusterAccess reads it from.
                    {key = "admin_mount", value = _lc?.mount or "kubeconfigs"}
                    {key = "admin_path", value = _kc?.vaultPath or _cluster}
                    {key = "reader_mount", value = _r?.mount or "clusterscope"}
                    {key = "reader_path", value = _r?.entry or _cluster}
                    {key = "cluster_name", value = _cluster}
                    {key = "server", value = _r?.server or ""}
                ]
                # The kubeconfig-writer AppRole: it already reads
                # kubeconfigs/data/+, and machinery-fleet adds the
                # write-clusterscope-kubeconfigs policy to it (harvester#753).
                varFiles = [{
                    source = "SecretKey"
                    format = "HCL"
                    secretKeyRef = {
                        name = _r?.credentialSecret or "vault-kubeconfig-writer"
                        key = "terraform.tfvars"
                    }
                }]
            }
        }
    }
}

# vaultSecretName says WHERE THE UPLOAD WRITES, providerConfigRef says WHERE THE
# READ COMES FROM. They must mean the same Vault, and until 0.9.0 nothing enforced
# that: the defaults `vault` and `vault-kubeconfigs` agreed by accident, but the
# moment someone set vaultSecretName to vault-infra -- which the ArgoCD path
# requires, because the ClusterSecretStore reads the infra Vault -- the pair came
# apart and the RemoteCluster looked for the kubeconfig in the other Vault:
#
#   cannot read kubeconfig from Vault: secret not found: at kubeconfigs/data/<c>
#
# Nothing above it reports an error. The ClusterStack stays Ready=True, because
# without a ready ClusterAccess the Platform branch is not emitted at all and
# there is nothing left to wait for. Measured on argoplatform-test2, 2026-08-19:
# 40 minutes to find. See crossplane-configurations#336.
#
# So the read side is DERIVED from the upload side by default. An explicit
# providerConfigRef still wins -- it is the escape hatch for a Vault pair this
# map does not know -- but it is no longer required to state the obvious.
kubeconfigVaultPairs: {str:str} = {
    "vault" = "vault-kubeconfigs"
    "vault-infra" = "vault-kubeconfigs-infra"
    # The rancher join uploads with the WRITER approle; reading the entry back
    # still goes through the infra vault's read config. Without this pair the
    # fallback below would send the RemoteCluster to the wrong Vault, and the
    # only symptom is "secret not found" on a path that exists.
    "vault-infra-kubeconfig-writer" = "vault-kubeconfigs-infra"
    # LabDA, 2026-08-20. Eigener Vault (vault-vsphere.tiab.labda.sva.de), NICHT
    # einer der beiden LabUL-Vaults: LabUL-vSphere wird abgeschaltet, und ein
    # LabDA-Cluster soll seinen kubeconfig nicht dort ablegen. Der Eintrag hier
    # ist das, was den Aufrufer davon befreit, kubeconfig.providerConfigRef von
    # Hand zu setzen -- und genau dieses Handsetzen ist in #336 schiefgegangen.
    "vault-labda" = "vault-kubeconfigs-labda"
}

kubeconfigReadRef = lambda kc: {str:} -> str {
    """The ClusterProviderConfig the ClusterAccess reads the kubeconfig through.

    Explicit wins; otherwise derived from vaultSecretName. An unknown
    vaultSecretName falls back to the historical default rather than failing --
    the XRD rejects the two combinations we know to be wrong, and guessing past
    that would break setups this map has never seen.
    """
    _upload = kc?.vaultSecretName or "vault"
    kc?.providerConfigRef or kubeconfigVaultPairs[_upload] or "vault-kubeconfigs"
}

# --- the two downstream XRs ------------------------------------------------
clusterAccess = lambda name: str, ns: str, spec: {str:any} -> {str:any} {
    _cluster = spec?.clusterName or name
    _kc = spec?.kubeconfig or {}
    {
        apiVersion = "config.stuttgart-things.com/v1alpha1"
        kind = "ClusterAccess"
        metadata = {
            name = "{}-access".format(name)
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = "access"}
        }
        spec = {
            clusterName = _cluster
            source = {
                type = "vault"
                path = _kc?.vaultPath or _cluster
                key = "kubeconfig"
            }
            secretNamespace = _kc?.secretNamespace or "crossplane-system"
            kubeconfigProviderConfigRef = kubeconfigReadRef(_kc)
        }
    }
}

# The Platform child. clusterName and cni.enabled are supplied HERE, not by the
# user: cni.enabled follows from the distribution's CNI ownership, and setting it
# by hand is how a cluster ends up with two CNIs (a k3s role installs cilium
# itself; a kind cluster is deliberately built without one).
# --- Vault token policies: derived, never passed through, in rancher mode -----
# A Kubernetes-auth role in Vault has no allowed_policies: whoever may write
# auth/<mount>/role/* may attach ANY existing policy, including ones they do not
# hold. Passing `tokenPolicies` from the order to the Platform therefore let
# whoever orders a ClusterStack bind, say, a kubeconfigs reader to a
# ServiceAccount on a cluster they control — cluster-admin on every cluster in
# the fleet (crossplane-configurations#454, addendum to point 5).
#
# In rancher mode the order names STORES, never policies:
#   - the cert-manager auth gets the environment's PKI policies;
#   - the eso auth is derived as a whole from spec.secretStores — its shape is a
#     convention the stores ApplicationSet hard-codes (<cluster>-eso, role eso,
#     external-secrets/eso) — with the policies the environment maps each store
#     to;
#   - a hand-written tokenPolicies, or a hand-written eso entry, fails the
#     render instead of being silently dropped.
#
# The mapping is an ENVIRONMENT value, not a catalog fact: policy names differ per
# Vault (LabUL read-observability-clusters, LabDA read-cicd). It comes from the
# EnvironmentConfig labelled cluster.stuttgart-things.com/environment=<spec.environmentConfig>,
# under `vault`. EnvironmentConfigs are cluster-scoped — only an admin changes it.
#
# The ansible path is untouched: seed-labda-1 passes tokenPolicies today, and
# closing it there is a migration of its own.
ESO_SERVICE_ACCOUNT = "eso"
ESO_NAMESPACE = "external-secrets"

isRancherProvisioner = lambda spec: {str:any} -> bool {
    cat.getDistribution(spec?.distribution or "k3s").provisioner == "rancher"
}

rancherVaultIssuer = lambda spec: {str:any}, env: {str:any} -> {str:any} {
    """The vaultIssuer a rancher-mode Platform gets: tokenPolicies derived from the
    environment and spec.secretStores, never taken from the order."""
    _vi = (spec?.platform or {})?.vaultIssuer or {}
    _ve = env?.vault or {}
    _envName = spec?.environmentConfig or "(unset)"
    _auths = _vi?.additionalAuths or []
    _handTp = [a?.name or "?" for a in _auths if "tokenPolicies" in a]
    _handEso = [a for a in _auths if a?.name == ESO_AUTH_NAME]
    _stores = spec?.secretStores or []
    _storeMap = _ve?.secretStores or {}
    _unknown = [st for st in _stores if st not in _storeMap and st != OWN_STORE]
    _cmPolicies = _ve?.certManagerPolicies or []
    # The eso auth's own Vault, when it is not the issuer's (LabDA: OpenBao).
    _esoEnv = _ve?.eso or {}
    _own = OWN_STORE in _stores

    assert "tokenPolicies" not in _vi, "platform.vaultIssuer.tokenPolicies is derived in rancher mode — remove it; the cert-manager auth gets vault.certManagerPolicies from the EnvironmentConfig for environment '" + _envName + "'"
    assert len(_handTp) == 0, "tokenPolicies on platform.vaultIssuer.additionalAuths (" + ", ".join(_handTp) + ") are not accepted in rancher mode — a Vault role may be given any existing policy, so the order must not choose them"
    assert len(_handEso) == 0, "the '" + ESO_AUTH_NAME + "' auth is derived from spec.secretStores in rancher mode — remove it from platform.vaultIssuer.additionalAuths"
    assert not (_vi?.enabled or False) or len(_cmPolicies) > 0, "no vault.certManagerPolicies in the EnvironmentConfig for environment '" + _envName + "' (label cluster.stuttgart-things.com/environment) — the cert-manager auth would get a role without policies"
    assert len(_unknown) == 0, "secretStores " + ", ".join(_unknown) + " have no policy in the EnvironmentConfig for environment '" + _envName + "' (vault.secretStores) — a store whose role cannot read reports Valid while every ExternalSecret fails with a 400"
    assert not _own or (_esoEnv?.ownMount or False), "secretStores '" + OWN_STORE + "' needs vault.eso.ownMount in the EnvironmentConfig for environment '" + _envName + "' — only an environment that keeps one KV mount per cluster has an own store"
    assert not _esoEnv?.mountProviderConfigName or (_esoEnv?.ownMount or False), "vault.eso.mountProviderConfigName without vault.eso.ownMount in the EnvironmentConfig for environment '" + _envName + "' — it only names who creates the own mounts"
    assert not _esoEnv?.providerConfigName or bool(_esoEnv?.vaultAddr), "vault.eso.providerConfigName without vault.eso.vaultAddr in the EnvironmentConfig for environment '" + _envName + "' — the stores need the address they log in to"

    # `{cluster}` in a mapped policy name is this cluster's name (0.34.0,
    # stuttgart-things#5615): one mapping gives every cluster its own policy,
    # e.g. minio-buckets: [minio-buckets-cluster-{cluster}] reads only
    # minio-buckets/clusters/<cluster>/*. The policy must exist in Vault -- a
    # role with a missing policy simply reads nothing. platformChild passes
    # the resolved name (clusterName or metadata.name, 0.34.1): an order that
    # leaves clusterName to metadata.name, like apps-dev, failed the assert.
    _cluster = spec?.clusterName or ""
    _templated = [p for st in _stores if st != OWN_STORE for p in _storeMap[st] if "{cluster}" in p]
    assert _cluster or len(_templated) == 0, "vault.secretStores uses {cluster} in the EnvironmentConfig for environment '" + _envName + "', but the order has no clusterName"
    _flat = [p.replace("{cluster}", _cluster) for st in _stores if st != OWN_STORE for p in _storeMap[st]]
    _esoPolicies = [p for i, p in _flat if p not in _flat[:i:]]
    _rest = {k: v for k, v in _vi if k not in ["tokenPolicies", "additionalAuths"]}
    _rest | {
        if _vi?.enabled or False:
            tokenPolicies = _cmPolicies
        additionalAuths = _auths + ([{
            name = ESO_AUTH_NAME
            boundServiceAccountNames = [ESO_SERVICE_ACCOUNT]
            boundServiceAccountNamespaces = [ESO_NAMESPACE]
            createServiceAccounts = True
            tokenPolicies = _esoPolicies
            if _esoEnv?.providerConfigName:
                vaultProviderConfigRef = _esoEnv.providerConfigName
                vaultAddr = _esoEnv.vaultAddr
            if _own:
                ownKvMount = True
                # The mount and its policy only, through a provider config of
                # their own (LabUL: vault-cluster-eso, #5016 A2). The auth stays
                # where it is -- local on the issuer's Vault, or on
                # providerConfigName's -- so adding mount rights moves no
                # existing order's auth into a new VaultK8sAuth.
                if _esoEnv?.mountProviderConfigName:
                    ownKvProviderConfigRef = _esoEnv.mountProviderConfigName
        }] if _stores else [])
    } if _vi else {}
}

# --- app secrets: AppSecretProfiles -> VaultSecretSets, stores, gates (#464) --
# A profile in the catalog names the AppSecretProfiles its workloads read
# (`appSecrets`). The stack fetches exactly those — cluster-scoped, so only an
# admin or the app's owner writes one — and derives from them:
#
#   - one VaultSecretSet per app that OWNS entries: <mount>/<cluster><suffix>
#     with the generate / literal keys, or an override (secretKeyRef, vaultRef)
#     where the order adopts an existing value. Deleted with every version when
#     the stack goes. `shared` and `from` keys are never written: their
#     consumers read the shared `_` entry or the owning app's entry directly;
#   - the stores: every real mount a consumer reads, added to spec.secretStores,
#     so the eso policies and the kv-mounts annotation follow;
#   - per app platform the `…/secret-store` annotation and `…/secrets-config`
#     gate — only where ONE store serves everything the platform reads, since
#     the ApplicationSets take a single store name.
#
# Every Vault fact comes from the environment (`vault.mounts`, `vault.shared`,
# `vault.writer`, `vault.reservedEntries`), never from the order or a profile.
# And every inconsistency is a render error: a missing profile, an unmapped
# mount, a `from` naming an app the order does not have. Failing the render is
# also what keeps a transient gap from deleting live secrets — a failed function
# changes nothing, whereas a VaultSecretSet that is simply not emitted gets
# deleted, generated passwords and all.
APP_SECRET_PROFILE_API_VERSION = "secrets.stuttgart-things.com/v1alpha1"
APP_SECRET_PROFILE_KIND = "AppSecretProfile"
VAULT_SECRET_SET_API_VERSION = "vault.stuttgart-things.com/v1alpha1"

dedup = lambda xs: [str] -> [str] {
    [x for i, x in xs if x not in xs[:i:]]
}

appSecretRequirementName = lambda app: str -> str {
    "app-secret-profile-" + app
}

appSecretNames = lambda spec: {str:any} -> [str] {
    """The AppSecretProfile names the order's profiles need, in profile order.
    Rancher mode only, like the rest of the derived Vault wiring."""
    dedup([n for p in (spec?.profiles or []) for n in cat.getProfile(p).appSecrets]) if isRancherProvisioner(spec) else []
}

appSecretRequirements = lambda names: [str] -> {str:any} {
    """function-kcl's ExtraResources item: fetch each profile by name."""
    {
        apiVersion = "meta.krm.kcl.dev/v1alpha1"
        kind = "ExtraResources"
        requirements = {appSecretRequirementName(n): {
            apiVersion = APP_SECRET_PROFILE_API_VERSION
            kind = APP_SECRET_PROFILE_KIND
            matchName = n
        } for n in names}
    }
}

appSecretsResolved = lambda names: [str], extra: {str:any} -> bool {
    """True once Crossplane answered every requirement — found or not. Before
    that (the first function call of a reconcile) nothing may be derived: that
    response is discarded anyway, and asserting on it would fail every render."""
    all n in names {
        appSecretRequirementName(n) in (extra or {})
    }
}

appSecretProfiles = lambda names: [str], extra: {str:any} -> {str:any} {
    """name -> AppSecretProfile spec, for the profiles that exist."""
    {n: ((extra or {})[appSecretRequirementName(n)][0]?.Resource?.spec or {}) for n in names if (extra or {})[appSecretRequirementName(n)]}
}

# Unset `overridable` follows the source: a generated value may be replaced by
# an existing one, a literal is a fact of the app, a shared key is never written.
keyOverridable = lambda k: {str:any} -> bool {
    k.overridable if "overridable" in k else ("generate" in k)
}

keySource = lambda k: {str:any} -> str {
    "generate" if "generate" in k else ("literal" if "literal" in k else "shared")
}

overrideId = lambda app: str, suffix: str, key: str -> str {
    app + "|" + suffix + "|" + key
}

appSecretPlan = lambda cluster: str, spec: {str:any}, env: {str:any}, names: [str], profiles: {str:any} -> {str:any} {
    """Validate the fetched profiles against the order and the environment and
    return {sets, stores, platforms}:

    sets      — [{app, mount, secrets}] for the VaultSecretSets, apps with
                nothing to write left out;
    stores    — real mounts consumers read, in profile order;
    platforms — umbrella label -> {stores, sources}, the union over every
                catalog profile with appSecrets under that umbrella (kargo,
                harbor, zot, workflows all share cicd-platform); sources are
                the owners (app or shared name) with mount and entry.
    """
    _ve = env?.vault or {}
    _envName = spec?.environmentConfig or "(unset)"
    _where = " in the EnvironmentConfig for environment '" + _envName + "'"
    _mounts = _ve?.mounts or {}
    _shared = _ve?.shared or {}
    _reserved = _ve?.reservedEntries or {}
    _writer = (_ve?.writer or {})?.providerConfigName or ""
    _missing = [n for n in names if n not in profiles]
    assert len(_missing) == 0, "AppSecretProfile " + ", ".join(_missing) + " not found — listed by the catalog profiles " + ", ".join(spec?.profiles or []) + "; apply the declaration (crossplane-configurations vault/app-secret-profile/examples/profiles) before ordering"

    # Logical -> real mount of every app that owns entries.
    _unmapped = [n for n in names if profiles[n]?.entries and profiles[n]?.mount not in _mounts]
    assert len(_unmapped) == 0, "no vault.mounts entry for the mount of " + ", ".join(_unmapped) + _where
    _realMount = {n: _mounts[profiles[n].mount] for n in names if profiles[n]?.entries}

    _sharedNames = dedup([k.shared for n in names for e in (profiles[n]?.entries or []) for _kn, k in e.keys if "shared" in k])
    _unknownShared = [s for s in _sharedNames if s not in _shared]
    assert len(_unknownShared) == 0, "shared " + ", ".join(_unknownShared) + " has no vault.shared entry" + _where

    # `from` must name an app of this order, an entry it owns and a key in it.
    _reads = [[n, rk, r.from] for n in names for rk, r in (profiles[n]?.reads or {})]
    _badApp = [x[0] + "." + x[1] + " -> " + x[2].app for x in _reads if x[2].app not in names]
    assert len(_badApp) == 0, "reads from an app this order does not have: " + ", ".join(_badApp) + " — add a profile whose appSecrets contain it"
    _entryOf = lambda app: str, suffix: str -> {str:any} {
        _es = [e for e in (profiles[app]?.entries or []) if (e?.suffix or "") == suffix]
        _es[0] if _es else {}
    }
    _badKey = [x[0] + "." + x[1] + " -> " + x[2].app + (x[2]?.suffix or "") + "/" + x[2].key for x in _reads if x[2].key not in (_entryOf(x[2].app, x[2]?.suffix or "")?.keys or {})]
    assert len(_badKey) == 0, "reads a key its source does not declare: " + ", ".join(_badKey)

    # Overrides: only keys the declaration allows, one source each.
    _ovs = spec?.secretOverrides or []
    _badOv = [(o?.app or "?") + (o?.suffix or "") + "/" + (o?.key or "?") for o in _ovs if (o?.app or "") not in names or (o?.key or "") not in (_entryOf(o.app, o?.suffix or "")?.keys or {}) or not keyOverridable(_entryOf(o.app, o?.suffix or "").keys[o.key])]
    assert len(_badOv) == 0, "secretOverrides for keys that do not exist or are not overridable: " + ", ".join(_badOv)
    _badSrc = [o.app + (o?.suffix or "") + "/" + o.key for o in _ovs if ("vaultRef" in o) == ("secretKeyRef" in o)]
    assert len(_badSrc) == 0, "secretOverrides need exactly one of vaultRef or secretKeyRef: " + ", ".join(_badSrc)
    _ovIds = [overrideId(o.app, o?.suffix or "", o.key) for o in _ovs]
    _dupOv = [i for j, i in _ovIds if i in _ovIds[:j:]]
    assert len(_dupOv) == 0, "secretOverrides names a key twice: " + ", ".join(_dupOv)
    _ovById = {overrideId(o.app, o?.suffix or "", o.key): o for o in _ovs}

    _dataItem = lambda app: str, suffix: str, kn: str, k: {str:any} -> {str:any} {
        _id = overrideId(app, suffix, kn)
        _o = _ovById[_id] if _id in _ovById else {}
        _gen = k?.generate or {}
        {
            key = kn
            if "secretKeyRef" in _o:
                secretKeyRef = {name = _o.secretKeyRef.name, key = _o.secretKeyRef.key}
            elif "vaultRef" in _o:
                vaultRef = _o.vaultRef
            elif "generate" in k:
                generate = {length = _gen?.length or 32, charset = _gen?.charset or "alphanumeric"}
            else:
                value = k.literal
        }
    }
    _sets = [{
        app = n
        mount = _realMount[n]
        secrets = [{
            path = cluster + (e?.suffix or "")
            deleteAllVersions = True
            data = [_dataItem(n, e?.suffix or "", kn, e.keys[kn]) for kn in sorted(e.keys) if keySource(e.keys[kn]) != "shared"]
        } for e in profiles[n].entries if any _kn, k in e.keys {
            keySource(k) != "shared"
        }]
    } for n in names if profiles[n]?.entries]
    _written = [s for s in _sets if s.secrets]
    assert len(_written) == 0 or _writer, "no vault.writer.providerConfigName" + _where + " — the VaultSecretSets for " + ", ".join([s.app for s in _written]) + " need the provider-vault ClusterProviderConfig of the cluster-secrets writer"

    # A cluster named like another cluster's suffixed entry would share it:
    # cluster `a-scoreboard` owns schmetterpause/a-scoreboard, which is cluster
    # `a`'s scoreboard entry. And entries still used by hand-seeded fleets are
    # reserved per environment until they migrate.
    _suffixes = dedup([e.suffix for n in names for e in (profiles[n]?.entries or []) if e?.suffix])
    _clash = [sf for sf in _suffixes if cluster.endswith(sf)]
    assert len(_clash) == 0, "cluster name '" + cluster + "' ends with the entry suffix " + ", ".join(_clash) + " — its own entry would be another cluster's"
    _taken = [s.mount + "/" + x.path for s in _written for x in s.secrets if x.path in (_reserved[s.mount] or [])]
    assert len(_taken) == 0, "entries " + ", ".join(_taken) + " are reserved" + _where + " (vault.reservedEntries) — a cluster by this name would overwrite a live entry; pick another clusterName"

    # What each app's consumers read: its own mount when it writes, the shared
    # entry's mount per shared key, the source app's mount (or its shared) per
    # read.
    _keyMount = lambda app: str, suffix: str, kn: str -> str {
        _k = _entryOf(app, suffix).keys[kn]
        _shared[_k.shared].mount if "shared" in _k else _realMount[app]
    }
    _readsOf = lambda n: str -> [str] {
        dedup(([_realMount[n]] if [s for s in _written if s.app == n] else []) + [_shared[k.shared].mount for e in (profiles[n]?.entries or []) for _kn, k in e.keys if "shared" in k] + [_keyMount(r.from.app, r.from?.suffix or "", r.from.key) for _rk, r in (profiles[n]?.reads or {})])
    }

    # Where each app's values LIVE, per owner: an app whose entry it writes or
    # reads, or a shared name. The charts address a value by its owner — the
    # light-catcher reads "homerun2's entry", schmetterpause's backup reads the
    # shared "object-store-backup" — so the facts are published per owner, not
    # per consumer (#464 step 6).
    _sourceKey = lambda app: str, suffix: str, kn: str -> str {
        _k = _entryOf(app, suffix).keys[kn]
        "shared:" + _k.shared if "shared" in _k else "app:" + app
    }
    _sourcesOf = lambda n: str -> [str] {
        dedup((["app:" + n] if [s for s in _written if s.app == n] else []) + ["shared:" + k.shared for e in (profiles[n]?.entries or []) for _kn, k in e.keys if "shared" in k] + [_sourceKey(r.from.app, r.from?.suffix or "", r.from.key) for _rk, r in (profiles[n]?.reads or {})])
    }

    # An app's own entry is <cluster><suffix> of its MAIN entry: the one
    # without a suffix (homerun2, schmetterpause, kargo), or -- when every entry
    # carries one, as on the shared cicd mount (zot -> -zot, harbor -> -harbor,
    # dapr-workflows -> -dapr-workflows) -- its first. Without this the
    # <app>-secret-key annotation named <cluster>, an entry nobody writes.
    _mainSuffix = lambda app: str -> str {
        _sfx = [e?.suffix or "" for e in (profiles[app]?.entries or [])]
        "" if (not _sfx or "" in _sfx) else _sfx[0]
    }
    _source = lambda key: str -> {str:str} {
        _kind = key.split(":")[0]
        _nm = key[len(_kind) + 1::]
        {kind = "app", name = _nm, mount = _realMount[_nm], entry = cluster + _mainSuffix(_nm)} if _kind == "app" else {kind = "shared", name = _nm, mount = _shared[_nm].mount, entry = _shared[_nm].entry}
    }

    # Grouped by umbrella: several profiles with appSecrets can share one
    # (kargo, harbor, zot, workflows are all cicd-platform). Keyed per profile,
    # the later one replaced the earlier and e.g. kargo-secret-store/-key
    # vanished next to harbor; the umbrella reads the union of its profiles.
    _umbrellaOf = lambda p: str -> str {
        [k for k, v in cat.getProfile(p).labels if k.endswith("-platform") and "/" not in k and v == "true"][0]
    }
    _appsByUmbrella = {_umbrellaOf(p): [a for q in (spec?.profiles or []) if cat.getProfile(q).appSecrets and _umbrellaOf(q) == _umbrellaOf(p) for a in cat.getProfile(q).appSecrets] for p in (spec?.profiles or []) if cat.getProfile(p).appSecrets}
    _platforms = {u: {
        stores = dedup([m for a in _apps for m in _readsOf(a)])
        sources = [_source(x) for x in dedup([x for a in _apps for x in _sourcesOf(a)])]
    } for u, _apps in _appsByUmbrella}
    {
        sets = [s | {providerConfigName = _writer} for s in _written]
        stores = dedup([m for n in names for m in _readsOf(n)])
        platforms = _platforms
    }
}

EMPTY_APP_SECRET_PLAN = {sets = [], stores = [], platforms = {}}

appSecretArgocd = lambda plan: {str:any} -> {str:any} {
    """The per-platform secret facts for the ApplicationSets.

    For every owner a platform reads from:
      <platform>.stuttgart-things.com/<app>-secret-store          vault-<mount>
      <platform>.stuttgart-things.com/<app>-secret-key            <cluster>
      <platform>.stuttgart-things.com/shared-<name>-secret-store  vault-<mount>
      <platform>.stuttgart-things.com/shared-<name>-secret-key    the `_` entry
    plus the gate <platform>.stuttgart-things.com/secrets-config, because every
    one of them is derived from a resolved profile. A platform served by ONE
    store also keeps the single <platform>.stuttgart-things.com/secret-store the
    existing homerun2 ApplicationSet reads."""
    _single = {u: p.stores[0] for u, p in plan.platforms if len(p.stores) == 1}
    _pairs = [[u + ".stuttgart-things.com/" + ("shared-" if src.kind == "shared" else "") + src.name + "-secret-" + part, ("vault-" + src.mount) if part == "store" else src.entry] for u, p in plan.platforms for src in p.sources for part in ["store", "key"]]
    {
        labels = {u + ".stuttgart-things.com/secrets-config": "true" for u in plan.platforms}
        annotations = {u + ".stuttgart-things.com/secret-store": "vault-" + m for u, m in _single} | {x[0]: x[1] for x in _pairs}
    }
}

vaultSecretSetChild = lambda name: str, ns: str, set: {str:any} -> {str:any} {
    {
        apiVersion = VAULT_SECRET_SET_API_VERSION
        kind = "VaultSecretSet"
        metadata = {
            name = "{}-secrets-{}".format(name, set.app)
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = "app-secrets-" + set.app}
        }
        spec = {
            providerConfigRef = {name = set.providerConfigName, kind = "ClusterProviderConfig"}
            # The mount exists (seeded by Terraform); a VaultSecretSet that
            # created it would orphan it on delete by design, and creating a
            # mount on a path in use fails.
            mount = {path = set.mount, create = False}
            secrets = set.secrets
        }
    }
}

platformChild = lambda name: str, ns: str, spec: {str:any}, apiEndpoint: str, env: {str:any} = {} -> {str:any} {
    _cluster = spec?.clusterName or name
    # `enabled` is no longer filtered here — it lives on spec.platformEnabled.
    _passthrough = {k: v for k, v in (spec?.platform or {}) if k not in ["clusterName", "cni", "vaultIssuer"]}
    _userCni = (spec?.platform or {})?.cni or {}

    _cniEnabled = cat.platformCniEnabled(spec?.distribution or "k3s")

    # Cluster-shape facts from the catalog (API server address, gateway API,
    # l2/externalIPs, hubble) UNDER the caller's own cni block, so one key can
    # be overridden without restating the set. Empty for distributions that
    # install their own CNI.
    _cniDefaults = cat.getDistribution(spec?.distribution or "k3s").cniDefaults

    # vaultIssuer.kubernetesHost is the API server address Vault's Kubernetes
    # auth mount is configured with. Every Platform in the fleet states it by
    # hand today (`https://10.31.102.108:6443`), which is a copied node IP: it
    # goes stale the moment the machine is rebuilt, and nothing notices until an
    # issuer stops working.
    #
    # ClusterAccess DISCOVERS it from the running cluster, so derive it — but
    # only when the user did not set it, because an explicit value may
    # deliberately differ (a VIP or a load balancer in front of the API).
    #
    # NOTE this does not make the endpoint highly available: it is still one
    # node's address. It removes the hand-copied-value failure, not the SPOF.
    # See crossplane-configurations#171.
    _userVault = rancherVaultIssuer(spec | {clusterName = _cluster}, env) if isRancherProvisioner(spec) else ((spec?.platform or {})?.vaultIssuer or {})
    _wantVault = _userVault?.enabled or False
    _hasHost = (_userVault?.kubernetesHost or "") != ""
    _deriveHost = _wantVault and not _hasHost and apiEndpoint != ""
    _vaultDerived = {k: v for k, v in _userVault if k != "kubernetesHost"} | {kubernetesHost = apiEndpoint}
    _vaultPassthrough = {vaultIssuer = _userVault} if _userVault else {}
    _vaultBlock = {vaultIssuer = _vaultDerived} if _deriveHost else _vaultPassthrough

    {
        apiVersion = "config.stuttgart-things.com/v1alpha1"
        kind = "Platform"
        metadata = {
            name = "{}-platform".format(name)
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = "platform"}
        }
        spec = _passthrough | _vaultBlock | {
            clusterName = _cluster
            cni = _cniDefaults | _userCni | {enabled = _cniEnabled}
        }
    }
}

# A ManagementPlane child, for a cluster that is meant to BUILD clusters rather
# than run workloads. Same passthrough shape as platformChild: whatever the user
# puts under spec.managementPlane reaches the child verbatim, and this
# Composition supplies only clusterName — which it knows and the user should not
# have to repeat.
#
# NOT filtered for `enabled`: that lives on spec.managementPlaneEnabled, a
# sibling, for the same reason platformEnabled is one. A preserve-unknown-fields
# block that also declares known properties makes schema converters emit
# additionalProperties:false and reject every passthrough key.
managementPlaneChild = lambda name: str, ns: str, spec: {str:any} -> {str:any} {
    _cluster = spec?.clusterName or name
    _passthrough = {k: v for k, v in (spec?.managementPlane or {}) if k != "clusterName"}
    {
        apiVersion = "config.stuttgart-things.com/v1alpha1"
        kind = "ManagementPlane"
        metadata = {
            name = "{}-management-plane".format(name)
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = "management-plane"}
        }
        spec = _passthrough | {
            clusterName = _cluster
        }
    }
}

# --- teardown ordering -----------------------------------------------------

# The one place a composed kind is mapped to its API group. BOTH sides of a
# Usage read it, which is the point: the group used to be an allowlist on `of`
# ("these three kinds are resources.*, everything else is config.*") and a bare
# hardcode on `by`. Either one is wrong by DEFAULT for a kind nobody remembered
# to add -- and wrong here is silent. The Usage is admitted, goes Ready, and
# points at a group/kind pair that does not exist, so it protects nothing;
# teardown then runs straight through, unordered, with no error to notice.
#
# A missing entry is now a KCL error at render time instead.
groupOf = {
    "NativeProxmoxVM" = "resources.stuttgart-things.com/v1alpha1"
    "NativeVsphereVM" = "resources.stuttgart-things.com/v1alpha1"
    "HarvesterVM" = "resources.stuttgart-things.com/v1alpha1"
    "ClusterStack" = "config.stuttgart-things.com/v1alpha1"
    "ClusterAccess" = "config.stuttgart-things.com/v1alpha1"
    "Platform" = "config.stuttgart-things.com/v1alpha1"
    "ManagementPlane" = "config.stuttgart-things.com/v1alpha1"
    "RancherCluster" = "resources.stuttgart-things.com/v1alpha1"
    "Workspace" = "opentofu.m.upbound.io/v1beta1"
    "Object" = "kubernetes.m.crossplane.io/v1alpha1"
}

# Ties the two maps together, so a fourth provider cannot be half-added: the
# module fails to compile until its kind has a group.
assert all _p, _k in vmKindOf {
    _k in groupOf
}, "every kind in vmKindOf needs a groupOf entry, else its Usage guards nothing"

apiVersionOf = lambda kind: str -> str {
    assert kind in groupOf, "no API group known for kind {} -- add it to groupOf".format(kind)
    groupOf[kind]
}

# `of` is what must die LAST, `by` is the user. replayDeletion re-issues the
# delete on the protected resource once the user is gone — without it a
# `kubectl delete` is swallowed and has to be issued twice.
#
# Usage orders DELETION ONLY, never creation: build order stays the ready gates.
#
# `label` identifies the Usage WITHIN the composition and must stay stable;
# `prefix` (the cluster name) is what makes the emitted OBJECT unique in the
# namespace. They were the same string until 0.7.0, and that was a real defect:
# every ClusterStack in a namespace emitted `access-uses-vm`, `platform-uses-vm`
# and so on under those exact names, so the FIRST one to be created owned them
# and every later one failed to apply with
#
#   Usage.protection.crossplane.io "access-uses-vm" is invalid:
#   metadata.ownerReferences: Invalid value: [... ClusterStack "<the-first-one>"]
#
# — Kubernetes refuses a second controller owner. The later ClusterStack then
# sits at Synced=False forever, while its own status.ready still reports true,
# so it reads as finished. Observed on kind3 with three stacks: the 4-day-old
# one held all four names, a 26-hour-old one had been unsynced that whole time
# unnoticed, and a third could not be built at all.
usage = lambda ofKind: str, ofName: str, byKind: str, byName: str, label: str, replay: bool, prefix: str -> {str:any} {
    {
        apiVersion = "protection.crossplane.io/v1beta1"
        kind = "Usage"
        metadata = {
            name = "{}-{}".format(prefix, label)
            annotations = {"krm.kcl.dev/composition-resource-name" = label}
        }
        spec = {
            replayDeletion = replay
            of = {
                apiVersion = apiVersionOf(ofKind)
                kind = ofKind
                resourceRef.name = ofName
            }
            by = {
                apiVersion = apiVersionOf(byKind)
                kind = byKind
                resourceRef.name = byName
            }
        }
    }
}

platformDomain = lambda plat: {str:} -> str {
    """The cluster's DNS domain, read off an observed Platform child.

    Discovered two levels down: the ipReservation child asks clusterbook, which
    returns a `*.` wildcard when createDNS is set; platform reduces it to the
    usable name and republishes it as components.ipReservation.domain. This only
    lifts it into the stack's own share, for the same reason apiEndpoint is
    lifted — state it once where it is discovered, read it everywhere else.

    Returns "" when ipReservation is off, has no DNS, or the Platform has not
    reported yet. Callers omit the field rather than publishing an empty string:
    a blank domain substituted into a Gateway hostname or a certificate is worse
    than an absent one, because it renders as a valid-looking empty value.
    """
    ((plat?.status?.components or {})?.ipReservation or {})?.domain or ""
}

# --- OIDC clients in ZITADEL (stuttgart-things#5016 A4) ----------------------
# A login for an app the stack installs, composed as a ZitadelOidcClient
# (crossplane-configurations zitadel/zitadel-oidc-client): one ZITADEL app per
# component, client ID + secret written to the entry the component's
# ApplicationSet already reads.
#
# Opt-in per order (spec.oidc.<app>.enabled), default OFF: a live cluster whose
# client was ordered by hand (apps-dev on machinery-dev) would otherwise get a
# SECOND app with new credentials after a module bump.
#
# Everything lab-specific comes from the environment's `oidc` block, never the
# order -- which ZITADEL, whose machine key, which project, where the tofu state
# goes, and the DNS zone the redirect URIs live in:
#
#   oidc:
#     zitadel: {domain: zitadel.example, credentialsSecretName: zitadel-terraform,
#               orgId: "123..."}   # optional, see below
#     stateProviderConfigName: s3        # opentofu ClusterProviderConfig
#     clusterDomain: sthings-vsphere.labul.sva.de   # https://<host>.<cluster>.<clusterDomain>
#     projects: {argocd: argocd}         # ZITADEL project per app (must exist)
#
# The Vault writer is the app secrets' one (vault.writer.providerConfigName),
# and mount + entry are the app's own entry from its AppSecretProfile plus
# `-oidc` -- the name the ApplicationSet derives (argocd: <argocd-secret-key>-oidc).
# So an OIDC client needs its app's profile: no profile, no entry to sit next to,
# and the render fails rather than write a credential nothing reads.
#
# zitadel.orgId (0.33.0, zitadel-oidc-client >= v0.3.0): the org by ID, so the
# module does no org lookup by name. That lookup lists orgs at INSTANCE level;
# a narrow machine user with only org roles (LabUL's oidc-clients-machinery-labul,
# ORG_OWNER_VIEWER + PROJECT_OWNER) gets PermissionDenied (AUTH-5mWD2, first
# seen on labul-stack-test3). Unset: the Configuration's orgName default.
OIDC_APPS = {
    argocd = {
        host = "argocd"
        callback = "/auth/callback"
        logout = "/"
        # Where appSecretPlan files the app's own entry.
        umbrella = "cicd-platform"
        secretApp = "argocd"
        # Turns OIDC on in appset-argo-cd (stuttgart-things/argocd).
        issuerAnnotation = "cicd-platform.stuttgart-things.com/argocd-oidc-issuer"
    }
}

oidcApps = lambda spec: {str:any} -> [str] {
    """The apps the order asks a ZITADEL client for, in OIDC_APPS order."""
    _o = spec?.oidc or {}
    [a for a in OIDC_APPS if a in _o and (_o[a] or {})?.enabled]
}

oidcEnv = lambda env: {str:any} -> {str:any} {
    """The environment's `oidc` block, validated. Every key is required: a
    missing one would compose a client that cannot log in, cannot keep its
    state, or redirects to a host that does not exist."""
    _o = env?.oidc or {}
    _z = _o?.zitadel or {}
    assert _o, "spec.oidc needs an `oidc` block in the EnvironmentConfig (spec.environmentConfig) — which ZITADEL, whose machine key and which project are lab facts, not the order's"
    assert _z?.domain, "EnvironmentConfig oidc.zitadel.domain is missing"
    assert _z?.credentialsSecretName, "EnvironmentConfig oidc.zitadel.credentialsSecretName is missing — the Secret with the ZITADEL machine key, in the stack's namespace"
    assert _o?.stateProviderConfigName, "EnvironmentConfig oidc.stateProviderConfigName is missing — the opentofu ClusterProviderConfig that keeps the client's state (S3, crossplane-configurations#482)"
    assert _o?.clusterDomain, "EnvironmentConfig oidc.clusterDomain is missing — the DNS zone of https://<app>.<cluster>.<clusterDomain>"
    _o
}

oidcIssuer = lambda env: {str:any} -> str {
    """https://<zitadel domain>, or "" without an oidc block."""
    _d = ((env?.oidc or {})?.zitadel or {})?.domain or ""
    ("https://" + _d) if _d else ""
}

oidcClientName = lambda name: str, app: str -> str {
    "{}-oidc-{}".format(name, app)
}

oidcClientChild = lambda name: str, ns: str, cluster: str, app: str, env: {str:any}, plan: {str:any} -> {str:any} {
    """The ZitadelOidcClient for one app of this stack."""
    _o = oidcEnv(env)
    _z = _o.zitadel
    _a = OIDC_APPS[app]
    _projects = _o?.projects or {}
    _proj = _projects[app] if app in _projects else ""
    assert _proj, "EnvironmentConfig oidc.projects." + app + " is missing — the ZITADEL project the " + app + " client of " + cluster + " belongs to (it must exist, with its roles)"
    _writer = ((env?.vault or {})?.writer or {})?.providerConfigName or ""
    assert _writer, "spec.oidc." + app + " needs vault.writer.providerConfigName in the EnvironmentConfig — the credential that writes the client's ID and secret"
    _platforms = plan?.platforms or {}
    _umb = _platforms[_a.umbrella] if _a.umbrella in _platforms else {}
    _srcs = [s for s in (_umb?.sources or []) if s?.kind == "app" and s?.name == _a.secretApp]
    assert _srcs, "spec.oidc." + app + " needs the profile " + _a.secretApp + " — its AppSecretProfile names the entry the client's ID and secret sit next to (<entry>-oidc)"
    _src = _srcs[0]
    _base = "https://{}.{}.{}".format(_a.host, cluster, _o.clusterDomain)
    {
        apiVersion = "zitadel.stuttgart-things.com/v1alpha1"
        kind = "ZitadelOidcClient"
        metadata = {
            name = oidcClientName(name, app)
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = "oidc-" + app}
        }
        spec = {
            providerConfigRef = {name = _o.stateProviderConfigName}
            zitadel = {
                domain = _z.domain
                credentialsSecretRef = {name = _z.credentialsSecretName, key = _z?.credentialsSecretKey or "terraform.tfvars"}
                if _z?.orgId:
                    orgId = str(_z.orgId)
            }
            project = _proj
            app = {
                name = "{}-{}".format(app, cluster)
                redirectUris = [_base + _a.callback]
                postLogoutRedirectUris = [_base + _a.logout]
            }
            vault = {
                providerConfigRef = {name = _writer}
                mount = _src.mount
                path = _src.entry + "-oidc"
            }
            # The client belongs to the stack: deleting the stack (or switching
            # spec.oidc.<app> off) removes the ZITADEL app and the Vault entry,
            # like the generated app secrets. A hand-ordered client keeps the
            # Configuration's default (true) instead.
            releaseOnDelete = False
        }
    }
}

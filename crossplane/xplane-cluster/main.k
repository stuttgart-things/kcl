"""
ClusterStack — one XR for VM -> distribution -> access -> platform.

This file does the wiring: read observed state, decide which stages are open,
call logic.k to build the children, and patch the status.

STICKY GATES. Not emitting a composed resource is what makes Crossplane DELETE
it, so every gate here is `(the previous stage succeeded) OR (this child already
exists)`. Without the second clause a VM blip — bpg and VMware Tools both read
the address from the guest agent, so a momentarily empty value is normal —
would delete an AnsibleRun and its recreation would re-run the play against a
live machine. That failure was real (crossplane-configurations#163); the
AnsibleRun children are re-emitted VERBATIM from _ocds for the same reason: a
rebuilt spec would rewrite the inventory from a now-empty IP, and the wrapped
PipelineRun has no Update policy so it would never reach Tekton anyway.

Gating on SUCCEEDED, not Ready: an AnsibleRun whose PipelineRun failed still
reports Ready once its Object is applied, and unblocking the next stage on that
would run a kubeconfig upload against a cluster that was never installed.
"""

import .logic as l
import xplane_cluster_catalog as cat

_params = option("params") or {}

# Underscore-prefixed so `kcl run` does not echo them as part of the document —
# function-kcl only reads `items`, but a bare top-level name is output too.
# All optional-chained so `kcl test` (which evaluates this file with no params)
# does not blow up before reaching the tests in logic_test.k.
_oxr = _params?.oxr or {}
_ocds = _params?.ocds or {}

# EnvironmentConfig selected by spec.environmentConfig (label
# cluster.stuttgart-things.com/environment). Rancher mode reads the Vault policy
# mapping from `vault` there; an empty context is fine everywhere else.
_env = (_params?.ctx or {})["apiextensions.crossplane.io/environment"] or {}

_meta = _oxr?.metadata or {}
_name = _meta?.name or "cluster"
_ns = _meta?.namespace or "crossplane-system"
_spec = _oxr?.spec or {}
_cluster = _spec?.clusterName or _name

# AppSecretProfiles the order's profiles need (#464), fetched as extra
# resources. Until Crossplane has answered the requirement nothing is derived —
# that first call's output is discarded. Once answered, the plan validates
# everything and fails the render on any gap rather than composing less.
_extra = _params?.extraResources or {}
_appNames = l.appSecretNames(_spec)
_appResolved = l.appSecretsResolved(_appNames, _extra)
_appPlan = l.appSecretPlan(_cluster, _spec, _env, _appNames, l.appSecretProfiles(_appNames, _extra)) if (_appNames and _appResolved) else l.EMPTY_APP_SECRET_PLAN
_appArgocd = l.appSecretArgocd(_appPlan)

# The order's own stores plus every mount an app reads, so the eso policies and
# the kv-mounts annotation follow from the profiles.
_specEff = _spec | ({secretStores = l.dedup((_spec?.secretStores or []) + _appPlan.stores)} if _appPlan.stores else {})

# Fails loudly with the list of known names rather than silently building a
# default — an unknown size or distribution is a typo, not an intent.
#
# 0.27.0: `size` is ONE node and `spec.nodes` the count (catalog 0.12.0).
# _size is the catalog's shape -- per-node cpu/memory/disk with masters = the
# node count -- so everything below reads it exactly as it read the old
# multi-node sizes, and `medium-mem` + `nodes: 3` renders what `app-ha` did.
_size = l.orderShape(_spec)
_dist = cat.getDistribution(_spec?.distribution or "k3s")
_supported = cat.assertShapeSupported(_spec?.distribution or "k3s", _spec?.size or "medium", l.orderNodes(_spec))

# ... and that the entry matches the server the RANCHER environment provisions.
# The entry is picked here, the server is picked by the RancherCluster's own
# EnvironmentConfig, and machineGlobalConfig keys belong to the server — where
# an unknown key is IGNORED rather than refused. rancher-rke2 against a k3s
# environment therefore leaves flannel and traefik running: cilium cannot create
# cilium_vxlan, no pod reaches a ClusterIP, and the cluster never registers,
# after ten minutes that look healthy (stuttgart-things/kcl#282, measured twice
# on schmetterpause-rehearsal1).
#
# `distro` reaches this context because bootstrap/cluster loads the rancher
# EnvironmentConfig as a second selector (crossplane-configurations#491). Empty
# — an older Configuration, an offline render, the ansible path — is "not known
# here" and passes, so this cannot fail a render that used to work.
_distroOk = cat.assertServerDistro(_spec?.distribution or "k3s", str(_env?.distro or ""))

# Multi-node (0.26.0): the catalog says the distribution CAN take nodes > 1;
# this says the order's shape can -- custom nodes, no harvester, no static IP.
_multiOk = l.assertMultiNode(_spec, _size)

# WHO creates the cluster. On the rancher path Rancher does, and the play this
# module runs is a JOIN — so the distribution and kubeconfig stages are replaced
# by a single join stage, and the VM waits for Rancher's registration command
# instead of starting the moment it is provisioned.
_isRancher = _dist.provisioner == "rancher"

# WHO builds the machine on that path (0.22.0). A machine pool is Rancher's own:
# Harvester is registered in Rancher as a cloud, so Rancher creates, boots and
# joins the node. This stack then composes no VM and no join stage. It reserves
# the node's address in clusterbook first, hands it to the VM as a static
# network config, and fetches the node's admin kubeconfig from there -- the
# same upload stage the ansible path runs. Everything after that is unchanged:
# ClusterAccess talks to node:6443, the Platform installs cilium.
_machinePool = l.isMachinePool(_spec)

# A SIBLING of spec.platform, not a key inside it: `platform` is a verbatim
# passthrough of the Platform XRD's spec, and a preserve-unknown-fields block
# that also declares known properties makes schema converters emit
# additionalProperties:false and reject every passthrough key.
_platformEnabled = _spec?.platformEnabled if "platformEnabled" in _spec else True

# Default OFF, unlike platformEnabled. Most ClusterStacks build WORKLOAD
# clusters; a control plane is the exception, and installing Crossplane plus the
# fleet's twenty packages on a machine that did not ask for it is not a default
# anyone wants to discover.
_mgmtEnabled = _spec?.managementPlaneEnabled if "managementPlaneEnabled" in _spec else False

# Default OFF too (0.28.0, harvester#753): a read-only kubeconfig for clusterscope
# means RBAC ON the built cluster and a credential platform hands out. Neither
# should start appearing on existing stacks because the module was bumped.
_csReaderEnabled = l.clusterscopeReaderEnabled(_spec)

# Default OFF as well (#5016 A4): a ZITADEL client per app the order asks for
# (spec.oidc.<app>.enabled). Rancher mode only -- the client's entry is the
# app's own from its AppSecretProfile, and only that path derives those.
_oidcApps = l.oidcApps(_spec)
assert not _oidcApps or _isRancher, "spec.oidc needs a rancher distribution — the client's Vault entry is derived from the app's AppSecretProfile, which only the rancher path resolves"

# --- observed children -----------------------------------------------------
_byKind = lambda kind: str -> [any] {
    [v.Resource for _, v in _ocds if v?.Resource?.kind == kind]
}
_byName = lambda name: str -> [any] {
    [v.Resource for _, v in _ocds if v?.Resource?.metadata?.name == name]
}

_provider = _spec?.provider or "proxmox"

# From logic.k, not restated here: the same map is what groupOf is checked
# against, so the kind this resolves to always has an API group for its Usage.
_vmKind = l.vmKind(_provider)
_vmObs = _byKind(_vmKind)
_vm = _vmObs[0] if _vmObs else {}
_vmShare = _vm?.status?.share or {}
_vmIPs = _vmShare?.ip or []
_vmIP = _vmIPs[0] if _vmIPs else ""
_vmConds = _vm?.status?.conditions or []
_vmReady = len([c for c in _vmConds if c?.type == "Ready" and c?.status == "True"]) > 0

# Published by proxmoxvm/vspherevm since the sticky-gate release: the base-OS
# PipelineRun's own verdict, not merely the AnsibleRun XR's readiness.
_baseosOk = (_vmShare?.ansibleSucceeded or "") == "True"

# Who owns kubeconfigs/<cluster> in Vault. Emitted from the start, like the
# RancherCluster: it claims the entry before anything writes into it, and its
# destroy is what removes the entry when the stack goes.
_kcVaultOpen = l.kubeconfigLifecycleEnabled(_spec)
_kcVaultObs = _byName("{}-kubeconfig-vault".format(_name))
_kcVaultReady = len([1 for c in ((_kcVaultObs[0] if _kcVaultObs else {})?.status?.conditions or []) if c?.type == "Ready" and c?.status == "True"]) > 0

_rancherObs = _byName("{}-rancher".format(_name))
_rancher = _rancherObs[0] if _rancherObs else {}
_rancherReady = len([c for c in (_rancher?.status?.conditions or []) if c?.type == "Ready" and c?.status == "True"]) > 0

# Machine pool only: the node address reserved in clusterbook. Emitted from the
# start; the RancherCluster waits for it. Once the RancherCluster exists, the
# address it was built with (its annotation) is the one that counts -- a
# reservation that is momentarily unreadable must not rewrite the node's network
# config.
_nodeResObs = _byName("{}-node-ip".format(_name))
_nodeIPReserved = l.observedNodeIP(_nodeResObs[0] if _nodeResObs else {})
_nodeIP = ((_rancher?.metadata?.annotations or {})[l.NODE_IP_ANNOTATION] or _nodeIPReserved) if _machinePool else ""

# What the VM waits for: the Secret RancherCluster publishes with the node
# registration command. Empty until Rancher has minted the token.
_nodeCommandSecret = _rancher?.status?.nodeCommandSecret or ""

_joinObs = _byName("{}-join".format(_name))
_joinRun = _joinObs[0] if _joinObs else {}
_joinOk = (_joinRun?.status?.succeeded or "") == "True"

_distObs = _byName("{}-distribution".format(_name))
_distRun = _distObs[0] if _distObs else {}
_distOk = (_distRun?.status?.succeeded or "") == "True"

_kcObs = _byName("{}-kubeconfig".format(_name))
_kcRun = _kcObs[0] if _kcObs else {}
_kcOk = (_kcRun?.status?.succeeded or "") == "True"

_accessObs = _byKind("ClusterAccess")
_access = _accessObs[0] if _accessObs else {}
_accessReady = _access?.status?.ready or False
_accessShare = _access?.status?.share or {}

_mgmtObs = _byKind("ManagementPlane")
_mgmt = _mgmtObs[0] if _mgmtObs else {}
_mgmtReady = len([c for c in (_mgmt?.status?.conditions or []) if c?.type == "Ready" and c?.status == "True"]) > 0

_vssReady = lambda n: str -> bool {
    len([c for r in _byName(n) for c in (r?.status?.conditions or []) if c?.type == "Ready" and c?.status == "True"]) > 0
}

_csReaderObs = _byName("{}-clusterscope-reader".format(_name))
_oidcReady = lambda app: str -> bool {
    len([1 for r in _byName(l.oidcClientName(_name, app)) for c in (r?.status?.conditions or []) if c?.type == "Ready" and c?.status == "True"]) > 0
}
_csReaderReady = len([1 for c in ((_csReaderObs[0] if _csReaderObs else {})?.status?.conditions or []) if c?.type == "Ready" and c?.status == "True"]) > 0

_platObs = _byKind("Platform")
_plat = _platObs[0] if _platObs else {}
_platReady = len([c for c in (_plat?.status?.conditions or []) if c?.type == "Ready" and c?.status == "True"]) > 0

# The cluster's DNS domain, discovered by the ipReservation child two levels
# down and republished by platform as components.ipReservation.domain (already
# reduced from clusterbook's `*.` wildcard). Lifted here for the same reason
# apiEndpoint is: state it once where it is discovered, read it everywhere else.
# Empty whenever ipReservation is off or has no DNS — the field is then omitted
# from share rather than published blank.
_platDomain = l.platformDomain(_plat)

# --- gates -----------------------------------------------------------------
# The VM is unconditional on the ansible path. On the rancher path it waits for
# the registration command: a node that boots before Rancher published one has
# nothing to join, and the join play would fail on an empty env var rather than
# retry.
_vmOpen = (not _machinePool) and ((not _isRancher) or _nodeCommandSecret != "" or len(_vmObs) > 0)

_distOpen = (not _isRancher) and ((_vmReady and _vmIP != "" and _baseosOk) or len(_distObs) > 0)

# On a machine pool the upload stage is the one after Rancher: it fetches the
# node's admin kubeconfig from the reserved address. Opened once the
# RancherCluster exists -- the stage retries until the node answers (below).
_kcOpen = ((not _isRancher) and _distOk and _vmIP != "") or (_machinePool and _nodeIP != "" and len(_rancherObs) > 0) or len(_kcObs) > 0
_rancherOpen = _isRancher and ((not _machinePool) or _nodeIP != "" or len(_rancherObs) > 0)

# The join replaces both of the above — it registers the node AND uploads the
# kubeconfig, so ClusterAccess waits for this one instead.
_joinOpen = _isRancher and (not _machinePool) and ((_vmReady and _vmIP != "" and _baseosOk) or len(_joinObs) > 0)

_accessOpen = ((_joinOk if (_isRancher and not _machinePool) else _kcOk)) or len(_accessObs) > 0
_platOpen = _platformEnabled and (_accessReady or len(_platObs) > 0)

# Gated on ClusterAccess, the same as the Platform child and for the same
# reason: both need only the ClusterProviderConfigs, and neither needs the
# other. They install in parallel — Crossplane and Flux do not contend.
_mgmtOpen = _mgmtEnabled and (_accessReady or len(_mgmtObs) > 0)

# The clusterscope reader needs what the Platform needs: an admin kubeconfig in
# Vault that actually reaches the API server. ClusterAccess Ready is the proof
# of both. Sticky like the rest -- and switching it OFF (enabled: false) is how
# the Workspace, its RBAC and its Vault entry go away again.
_csReaderOpen = _csReaderEnabled and (_accessReady or len(_csReaderObs) > 0)

# Verbatim re-emission for the ansible children (see the module docstring).
_reemit = lambda prev: any, stage: str -> {str:any} {
    {
        # Defaulted, not read blindly: an observed resource missing apiVersion
        # would otherwise emit a resource without one, which Crossplane accepts
        # into desired state and then cannot apply.
        apiVersion = prev?.apiVersion or "resources.stuttgart-things.com/v1alpha1"
        kind = prev?.kind or "AnsibleRun"
        metadata = {
            name = prev?.metadata?.name or "{}-{}".format(_name, stage)
            namespace = prev?.metadata?.namespace or _ns
            annotations = {"krm.kcl.dev/composition-resource-name" = stage}
        }
        spec = prev?.spec or {}
    }
}

# Verbatim re-emission is a FLAP guard, not a freeze: it applies only while the
# live IP is missing, which is the exact condition that would corrupt a rebuilt
# inventory. With the IP present the spec is rebuilt normally, so a genuine fix
# (a corrected vaultSecretName, a catalog change) can still land — the derived
# names are stable, so nothing re-runs until runID is bumped. Freezing
# unconditionally, as this did first, made a broken stage unfixable without
# deleting the child.
#
# SECOND reason to re-emit, unrelated to flapping: a FINISHED PipelineRun is
# immutable. provider-kubernetes rejects any spec change on it with
#
#     Once the PipelineRun is complete, no updates are allowed: spec
#
# and keeps rejecting it every reconcile. Because the rebuild above is driven by
# the VM's IP and not by the stage, ANY edit to spec.ansible rewrote EVERY
# stage's spec — including stages that finished hours ago — so a change aimed at
# an open stage parked a closed one in a permanent ReconcileError. The rebuild
# could never have delivered the fix anyway: the write is refused.
#
# So a finished stage is sealed. That is not the freeze the comment above warns
# about, because the documented lever still works: bumping spec.runIDs.<stage>
# changes pipelineRunName AND crossplaneObjectName, so the repair arrives as a
# NEW Object instead of an update to a sealed one — which is why the seal is
# lifted the moment the derived name stops matching what is observed.
# The kubeconfig stage's own retry on a machine pool (logic.KUBECONFIG_MAX_ATTEMPTS):
# a FAILED run under the cap gets a successor under a new name, exactly what a
# hand-bumped runIDs.kubeconfig does. The attempt is read back off the observed
# run's name, so no counter has to be kept anywhere.
_kcAttempt = l.attemptOf(_kcRun?.spec?.pipelineRunName or "")
_kcFailed = (_kcRun?.status?.succeeded or "") == "False"
_kcNext = (_kcAttempt + 1) if (_machinePool and _kcFailed and _kcAttempt < l.KUBECONFIG_MAX_ATTEMPTS) else _kcAttempt
_specKc = l.withAttempt(_spec, "kubeconfig", _kcNext) if _machinePool else _spec
_kcIP = _nodeIP if _machinePool else _vmIP

_desiredRunName = lambda stage: str -> str {
    _rid = l.runIDFor(_specKc if stage == "kubeconfig" else _spec, stage)
    _suffix = "-{}".format(_rid) if _rid else ""
    "{}-{}{}".format(_name, stage, _suffix)
}
_sealed = lambda run: {str:any}, stage: str -> bool {
    _done = (run?.status?.succeeded or "") in ["True", "False"]
    _done and (run?.spec?.pipelineRunName or "") == _desiredRunName(stage)
}

_distChild = _reemit(_distRun, "distribution") if (len(_distObs) > 0 and (_vmIP == "" or _sealed(_distRun, "distribution"))) else l.withApiserverAuthn(l.distributionRun(_name, _ns, _spec, _vmIP), _spec, _env)
_kcChild = _reemit(_kcRun, "kubeconfig") if (len(_kcObs) > 0 and (_kcIP == "" or _sealed(_kcRun, "kubeconfig"))) else l.kubeconfigRun(_name, _ns, _specKc, _kcIP)
_joinChild = _reemit(_joinRun, "join") if (len(_joinObs) > 0 and (_vmIP == "" or _sealed(_joinRun, "join"))) else l.joinRun(_name, _ns, _spec, _vmIP, _nodeCommandSecret)

# --- nodes 2..N (0.26.0, rancher custom-node path only) ---------------------
# Empty for every single-node order, which is what keeps those renders
# byte-identical: nothing below emits, and the gates fold to their old values.
_nodeCount = l.nodeCount(_spec, _size)
_extraIdx = l.extraNodeIndices(_nodeCount)
_extraObs = {str(i): (_byName(l.extraNodeName(_name, i)) or [{}])[0] for i in _extraIdx}
_extraOk = lambda i: int -> bool {
    ((_extraObs[str(i)]?.status?.share or {})?.ansibleSucceeded or "") == "True"
}
_extraIP = lambda i: int -> str {
    _ips = (_extraObs[str(i)]?.status?.share or {})?.ip or []
    _ips[0] if _ips else ""
}
_extraSeen = len([1 for i in _extraIdx if _extraObs[str(i)]]) > 0

# After node 1 JOINED (succeeded, the same gate ClusterAccess uses), sticky like
# every other gate: once one extra node exists, all of them keep being emitted.
_extraOpen = len(_extraIdx) > 0 and (_joinOk or _extraSeen)

# The registration Secret an extra node reads. RancherCluster publishes it; the
# join run and the first extra VM carry the same name. Read from all three so a
# RancherCluster whose status blips cannot rebuild a not-yet-booted node
# without it.
_extraEnvSecret = _nodeCommandSecret or (_joinRun?.spec?.extraEnvSecretName or "") or ((((_extraObs[str(_extraIdx[0])] if _extraIdx else {})?.spec or {})?.ansible or {})?.extraEnvSecretName or "")

_extraJoined = len([1 for i in _extraIdx if _extraOk(i)])

# The aggregate gate: the stack is ready only when every node joined. No
# "proceed with what came up" -- a cluster smaller than its size would look
# finished (crossplane-configurations#170, point 2); status.stages.nodes names
# the node that is missing instead.
_nodesDone = _extraJoined == len(_extraIdx)

# WHAT "the machine" is for the guards below: the VM this stack built, or -- on
# a machine pool -- the RancherCluster, whose machine pool IS the node. Same
# reasoning, different owner: everything applied through the cluster must go
# before the thing that deletes its node.
_machKind = "RancherCluster" if _machinePool else _vmKind
_machName = "{}-rancher".format(_name) if _machinePool else "{}-vm".format(_name)
_machLabel = "rancher" if _machinePool else "vm"

# --- teardown ordering -----------------------------------------------------
# Only the pairs that matter. Usage is not transitive, so a full mesh would be
# noise; these three are the ones whose absence strands a finalizer:
#   - VM must outlive the Platform, else every Platform Object hangs against a
#     dead API server.
#   - ClusterAccess must outlive the Platform, else the ClusterProviderConfigs
#     its Objects reference are gone before they can be finalized.
#   - the VM must outlive ClusterAccess, so the Vault read ends before the
#     machine does.
# The AnsibleRuns need no protection: they only create PipelineRuns on the
# management cluster, and those disappearing blocks nobody.
#
# THOSE THREE CANNOT ORDER THE TEARDOWN OF THEIR OWN PARENT, and that is not a
# bug in them. They are composed children of this XR, so deleting the
# ClusterStack removes them in the SAME parallel sweep as the resources they
# protect, and a Usage whose own object is gone blocks nothing. A live run tore
# the tree down in about three seconds and stranded four resources — a wedged
# flux-instance Object, a flux-operator Release that was never deleted at all,
# and both ClusterProviderConfigs.
#
# The fourth entry below is what fixes that, and it escapes the sweep for one
# reason: it protects the COMPOSITE ITSELF, so the webhook rejects the DELETE at
# ADMISSION — before Crossplane starts deleting anything. Verified on
# u26-rke2-1, 2026-08-12:
#
#   kubectl delete clusterstack u26-rke2-1 --dry-run=server
#   Error: admission webhook "nousages.protection.crossplane.io" denied the
#   request: This resource is in-use by 1 usage(s) ... by resource Platform/...
#
# It does not automate the two-phase teardown; it makes the one-phase teardown
# IMPOSSIBLE instead of silently lossy. `platformEnabled: false` removes both
# the Platform child and this guard, and the delete then goes through.
#
# GATED ON _platOpen, i.e. it exists exactly when the Platform child exists.
# Emitting it unconditionally would make a ClusterStack undeletable, since the
# only thing that clears it is the child going away.
#
# replayDeletion = FALSE here, unlike the three above, and deliberately. Replay
# re-issues a blocked delete once the blocker is gone — convenient when the
# protected thing is a child, dangerous when it is the whole stack: an abandoned
# `kubectl delete` leaves a blocked-delete marker, and a later, unrelated
# `platformEnabled: false` would then tear down the entire cluster by surprise.
#
# COMMAS ARE LOAD-BEARING: without them KCL parses `[a]` followed by a line
# starting with `[` as a SUBSCRIPT, silently dropping entries instead of failing.
_usageGroups = [
    [l.usage(_machKind, _machName, "Platform", "{}-platform".format(_name), "platform-uses-" + _machLabel, True, _name)] if _platOpen else []
    [l.usage("ClusterAccess", "{}-access".format(_name), "Platform", "{}-platform".format(_name), "platform-uses-access", True, _name)] if (_platOpen and _accessOpen) else []
    [l.usage(_machKind, _machName, "ClusterAccess", "{}-access".format(_name), "access-uses-" + _machLabel, True, _name)] if _accessOpen else []
    # Machine pool: the node's address goes back to clusterbook only once the
    # VM holding it is gone -- else the next reservation hands out an address
    # that is still in use.
    [l.usage("Object", "{}-node-ip".format(_name), "RancherCluster", "{}-rancher".format(_name), "rancher-uses-node-ip", True, _name)] if (_machinePool and _rancherOpen) else []
    [l.usage("ClusterStack", _name, "Platform", "{}-platform".format(_name), "stack-uses-platform", False, _name)] if _platOpen else []
    # The RancherCluster applies Objects THROUGH the cluster its own node runs:
    # the bootstrap namespace, the Argo CD service account, the vault reviewer.
    # If the machine goes first those finalizers hang against a dead API server
    # — the same shape as platform-uses-vm, and the reason #430 took manual
    # patching to clear.
    [l.usage(_vmKind, "{}-vm".format(_name), "RancherCluster", "{}-rancher".format(_name), "rancher-uses-vm", True, _name)] if (_isRancher and _vmOpen) else []
    # ClusterAccess READS kubeconfigs/<cluster>; the Workspace owns the entry and
    # deletes it on destroy. Without this the entry can go first, and the
    # RemoteCluster then fails on a path that existed a second ago.
    [l.usage("Workspace", "{}-kubeconfig-vault".format(_name), "ClusterAccess", "{}-access".format(_name), "access-uses-kubeconfig-vault", True, _name)] if (_kcVaultOpen and _accessOpen) else []
    # The ManagementPlane needs the same three guards as the Platform, and for
    # the same reasons: it applies everything it owns THROUGH the VM and the
    # ClusterAccess, so losing either first leaves its Objects hanging against a
    # cluster that is gone.
    [l.usage(_machKind, _machName, "ManagementPlane", "{}-management-plane".format(_name), "mgmt-uses-" + _machLabel, True, _name)] if _mgmtOpen else []
    [l.usage("ClusterAccess", "{}-access".format(_name), "ManagementPlane", "{}-management-plane".format(_name), "mgmt-uses-access", True, _name)] if (_mgmtOpen and _accessOpen) else []
    [l.usage("ClusterStack", _name, "ManagementPlane", "{}-management-plane".format(_name), "stack-uses-mgmt", False, _name)] if _mgmtOpen else []
    # Nodes 2..N get node 1's guards, for node 1's reasons and one more: they
    # are etcd members. Two of three gone and node 1's API server loses quorum,
    # so everything still applied through it -- Platform, ManagementPlane, the
    # RancherCluster's Objects -- hangs exactly as if node 1 itself were gone.
    # Appended, so node 1's labels and the order above stay as they were.
    [l.usage(_vmKind, l.extraNodeName(_name, i), "RancherCluster", "{}-rancher".format(_name), "rancher-uses-vm-{}".format(i), True, _name) for i in _extraIdx] if _extraOpen else []
    [l.usage(_vmKind, l.extraNodeName(_name, i), "ClusterAccess", "{}-access".format(_name), "access-uses-vm-{}".format(i), True, _name) for i in _extraIdx] if (_extraOpen and _accessOpen) else []
    [l.usage(_vmKind, l.extraNodeName(_name, i), "Platform", "{}-platform".format(_name), "platform-uses-vm-{}".format(i), True, _name) for i in _extraIdx] if (_extraOpen and _platOpen) else []
    [l.usage(_vmKind, l.extraNodeName(_name, i), "ManagementPlane", "{}-management-plane".format(_name), "mgmt-uses-vm-{}".format(i), True, _name) for i in _extraIdx] if (_extraOpen and _mgmtOpen) else []
    # The clusterscope reader Workspace destroys RBAC THROUGH the cluster and
    # reads the admin kubeconfig to do it: the machine, the ClusterAccess and
    # the kubeconfig entry's owner all have to outlive it, or its destroy fails
    # against a dead API server / a deleted entry and the Workspace hangs on its
    # finalizer. And, as for the Platform and the ManagementPlane, a guard on the
    # stack itself: the three edges above cannot order a one-phase delete of the
    # ClusterStack, so that delete is refused while the Workspace exists.
    # Teardown phase 1 sets clusterscope.reader.enabled: false next to
    # platformEnabled: false.
    [l.usage(_machKind, _machName, "Workspace", "{}-clusterscope-reader".format(_name), "csreader-uses-" + _machLabel, True, _name)] if _csReaderOpen else []
    [l.usage("ClusterAccess", "{}-access".format(_name), "Workspace", "{}-clusterscope-reader".format(_name), "csreader-uses-access", True, _name)] if (_csReaderOpen and _accessOpen) else []
    [l.usage("Workspace", "{}-kubeconfig-vault".format(_name), "Workspace", "{}-clusterscope-reader".format(_name), "csreader-uses-kubeconfig-vault", True, _name)] if (_csReaderOpen and _kcVaultOpen) else []
    [l.usage("ClusterStack", _name, "Workspace", "{}-clusterscope-reader".format(_name), "stack-uses-csreader", False, _name)] if _csReaderOpen else []
    [l.usage(_vmKind, l.extraNodeName(_name, i), "Workspace", "{}-clusterscope-reader".format(_name), "csreader-uses-vm-{}".format(i), True, _name) for i in _extraIdx] if (_extraOpen and _csReaderOpen) else []
]
_usages = sum(_usageGroups, [])

# --- status ----------------------------------------------------------------

# The one field to look at when a build is stuck.
# A disabled component is DONE, not pending — otherwise a stack that only wants
# a reachable machine would never report ready.
_platDone = _platReady or (not _platformEnabled and _accessReady)
_mgmtDone = _mgmtReady or not _mgmtEnabled

_stage = "ready" if (_platDone and _mgmtDone and _nodesDone) else ("nodes" if (_platDone and _mgmtDone) else ("platform" if (_platOpen and not _platDone) else ("management-plane" if _mgmtOpen else ("access" if _accessOpen else ("join" if _joinOpen else ("kubeconfig" if _kcOpen else ("distribution" if _distOpen else ("baseos" if (_vmReady and _vmIP != "") else ("vm" if _vmOpen else ("node-ip" if (_machinePool and _nodeIP == "") else "rancher"))))))))))

_dxr = _params?.dxr or {}
_dxrPatched = _dxr | {
    status = (_dxr?.status or {}) | {
        ready = (_platReady if _platformEnabled else _accessReady) and _nodesDone
        stage = _stage
        share = {
            clusterName = _cluster
            cniOwnership = _dist.cniOwnership
            if _kcIP:
                ip = _kcIP
            if _accessShare?.apiEndpoint:
                apiEndpoint = _accessShare.apiEndpoint
            if _accessShare?.clusterType:
                clusterType = _accessShare.clusterType
            if _accessShare?.serverVersion:
                serverVersion = _accessShare.serverVersion
            if _platDomain:
                domain = _platDomain
        }
        stages = {
            vm = {ready = _vmReady, ip = _vmIP}
            baseos = {succeeded = _baseosOk}
            distribution = {succeeded = _distOk, emitted = _distOpen}
            kubeconfig = {succeeded = _kcOk, emitted = _kcOpen}
            if _machinePool:
                rancher = {infrastructure = l.rancherInfrastructure(_spec), ready = _rancherReady, emitted = _rancherOpen}
                nodeIP = {ip = _nodeIP, emitted = True}
                kubeconfigAttempts = {attempt = _kcNext, max = l.KUBECONFIG_MAX_ATTEMPTS}
            elif _isRancher:
                rancher = {nodeCommandSecret = _nodeCommandSecret, emitted = True}
                join = {succeeded = _joinOk, emitted = _joinOpen}
                if _extraIdx:
                    # Node 1 counts as joined with its join stage. `pending`
                    # names who the aggregate gate is waiting for.
                    nodes = {
                        total = _nodeCount
                        ready = (1 if _joinOk else 0) + _extraJoined
                        emitted = _extraOpen
                        pending = ([] if _joinOk else ["{}-vm".format(_name)]) + [l.extraNodeName(_name, i) for i in _extraIdx if not _extraOk(i)]
                        members = [{name = "{}-vm".format(_name), ip = _vmIP, joined = _joinOk}] + [{name = l.extraNodeName(_name, i), ip = _extraIP(i), joined = _extraOk(i)} for i in _extraIdx]
                    }
            if _kcVaultOpen:
                kubeconfigVault = {ready = _kcVaultReady, emitted = True}
            access = {ready = _accessReady, emitted = _accessOpen}
            platform = {ready = _platReady, emitted = _platOpen}
            managementPlane = {ready = _mgmtReady, emitted = _mgmtOpen}
            # Only when asked for, so a stack without it keeps its status as is.
            if _csReaderEnabled:
                clusterscopeReader = {ready = _csReaderReady, emitted = _csReaderOpen}
            if _oidcApps:
                oidc = {a: {ready = _oidcReady(a), emitted = _appResolved} for a in _oidcApps}
            if _appNames:
                appSecrets = {
                    profiles = _appNames
                    resolved = _appResolved
                    sets = ["{}-secrets-{}".format(_name, s.app) for s in _appPlan.sets]
                    ready = len([1 for s in _appPlan.sets if _vssReady("{}-secrets-{}".format(_name, s.app))]) == len(_appPlan.sets)
                }
        }
    }
}

# --- items -----------------------------------------------------------------
# Single-expression concatenation, not `+=` accumulation — the mutable pattern
# double-emitted groups in bootstrap/cilium.
_groups = [
    [l.kubeconfigWorkspace(_name, _ns, _spec)] if _kcVaultOpen else []
    [l.appSecretRequirements(_appNames)] if _appNames else []
    [l.nodeReservation(_name, _ns, _spec, _env)] if _machinePool else []
    [l.rancherChild(_name, _ns, _specEff, _appArgocd, _size, _nodeIP, _env)] if _rancherOpen else []
    [l.vmChild(_name, _ns, _spec, _size)] if _vmOpen else []
    [_distChild] if _distOpen else []
    [_kcChild] if _kcOpen else []
    [_joinChild] if _joinOpen else []
    [l.extraNodeChild(_name, _ns, _spec, _size, i, _extraEnvSecret) for i in _extraIdx] if _extraOpen else []
    [l.clusterAccess(_name, _ns, _spec)] if _accessOpen else []
    [l.platformChild(_name, _ns, _specEff, _accessShare?.apiEndpoint or "", _env)] if _platOpen else []
    # Tied to the stack, not the Platform: `platformEnabled: false` (phase 1 of
    # a teardown) must not delete the generated values a rebuild would reuse.
    [l.vaultSecretSetChild(_name, _ns, s) for s in _appPlan.sets]
    [l.managementPlaneChild(_name, _ns, _spec)] if _mgmtOpen else []
    [l.clusterscopeReaderWorkspace(_name, _ns, _spec)] if _csReaderOpen else []
    # Needs nothing the stack builds -- ZITADEL, the state bucket and Vault are
    # lab services -- so no gate beyond the resolved app plan its entry comes
    # from, and no Usage: nothing it deletes through is composed here. Tied to
    # the stack like the app secrets: platformEnabled: false keeps the login.
    [l.oidcClientChild(_name, _ns, _cluster, a, _env, _appPlan) for a in _oidcApps] if (_oidcApps and _appResolved) else []
    _usages
    [_dxrPatched]
]
items = sum(_groups, [])

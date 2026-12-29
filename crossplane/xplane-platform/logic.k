"""
Pure logic for the platform Configuration — no option("params"), so every rule
here is unit-testable with `kcl test`. main.k is the thin render entry point.

The reason this module exists: stuttgart-things/flux publishes ONE OCI ARTIFACT
PER APP, so a Flux source name and an app are the same fact. Enabling an app
therefore has to produce BOTH an OCIRepository source (on the FluxInit child)
and a Kustomization entry (on the FluxApps child). Keeping those two in sync by
hand is the error this module removes.
"""

import json
import xplane_flux_catalog as cat
import xplane_flux_catalog.schema as cs

resolveShared = lambda spec: {str:} -> {str:} {
    """The shared cluster contract, resolved once and handed to every component.

    clusterName derives {clusterName}-helm / {clusterName}-kubernetes — the names
    provider-kubeconfig's RemoteCluster creates. Explicit refs always win.
    Unresolved fields are OMITTED, never emitted as "", so a consumer can test
    `if shared.clusterType` and trust it.
    """
    _cn = spec?.clusterName or ""
    {
        if _cn:
            clusterName = _cn
        helmProviderConfigRef = spec?.helmProviderConfigRef or ("{}-helm".format(_cn) if _cn else "")
        kubernetesProviderConfigRef = spec?.kubernetesProviderConfigRef or ("{}-kubernetes".format(_cn) if _cn else "")
        observeProviderConfigRef = spec?.observeProviderConfigRef or "in-cluster"
        namespace = spec?.namespace or "flux-system"
    }
}

isEnabled = lambda block: {str:} -> bool {
    """`or True` would swallow an explicit false, so test for the key."""
    block.enabled if "enabled" in block else True
}

compEnabled = lambda comp: any, override: {str:} -> bool {
    """A component's enablement. Catalog `optional` components are opt-in: they
    are not deployed unless the XR names them, because they ship variables the
    base app does not need (cert-manager's selfsigned issuer wants a domain)."""
    override.enabled if "enabled" in override else not comp.optional
}

enabledApps = lambda spec: {str:} -> {str:} {
    """spec.apps entries that are enabled. Map, not list, so overrides merge."""
    {k: v for k, v in (spec?.apps or {}) if isEnabled(v or {})}
}

fluxInitEnabled = lambda spec: {str:} -> bool {
    isEnabled(spec?.fluxInit or {})
}

cniEnabled = lambda spec: {str:} -> bool {
    """Opt-IN, unlike every other component.

    Most clusters already have a CNI and installing a second one breaks them, so
    the default has to be off — the inverse of fluxInit. Only clusters built
    deliberately blank (this fleet's ansible-provisioned kind clusters) enable it.
    """
    (spec?.cni or {})?.enabled or False
}

ciliumEnabled = lambda spec: {str:} -> bool {
    """Opt-IN. The cilium Configuration adds Cilium LoadBalancer + Gateway on top
    of the CNI (a superset of `cni`). Off by default — only clusters that want an
    advertised LB VIP / Gateway enable it. In the platform it defaults to
    install.enabled=false (the CNI is `cni`'s job or already on the cluster); it
    only layers the LB/Gateway services, so it is gated on the network being up."""
    (spec?.cilium or {})?.enabled or False
}

ipReservationEnabled = lambda spec: {str:} -> bool {
    """Opt-IN. Composes an XIPReservation (ip-reservation Configuration) that
    reserves a clusterbook IP for this cluster. Off by default. When both this and
    cilium (dynamic LB) are enabled, cilium's reservationRef auto-wires to this
    child so the reserved IP becomes the LB pool block."""
    (spec?.ipReservation or {})?.enabled or False
}

clusterDomain = lambda fqdn: str -> str {
    """The reservation's wildcard FQDN reduced to the name a consumer can use.

    clusterbook publishes `*.u26-rke2-1.sthings-vsphere.labul.sva.de` when
    createDNS is set — a wildcard record, so the leading `*.` is part of the DNS
    name, not of the domain. Everything downstream wants the remainder:
    CILIUM_GATEWAY_DOMAIN, a Gateway listener hostname, a certificate's common
    name. Stripping it once here is the point of publishing the value at all —
    the alternative is every consumer doing the same string surgery, which is
    the repetition this status field exists to remove.

    Anything that is not a wildcard is passed through untouched: an explicit
    `spec.ip` reservation carries no DNS name, and a future non-wildcard record
    would already be the usable form.
    """
    fqdn[2::] if fqdn.startswith("*.") else fqdn
}

vaultIssuerEnabled = lambda spec: {str:} -> bool {
    """Opt-IN. Provisions the TOKENLESS cert-manager -> Vault-PKI path: a Vault
    Kubernetes-auth mount (VaultK8sAuth), the CA bundle on the target
    (VaultPkiSecret), and the k8s-auth ClusterIssuer + TokenRequest RBAC. The
    cert-manager CONTROLLER itself comes via FluxApps (apps.cert-manager); this
    only wires the tokenless issuer on top. Prereqs (per cluster, on the mgmt
    cluster, in the Platform namespace): an AppRole tfvars secret + a reviewer
    backendConfig secret (target CA + reviewer JWT) + a source CA secret."""
    (spec?.vaultIssuer or {})?.enabled or False
}

nativeVaultAuth = lambda spec: {str:} -> bool {
    """Does the vaultIssuer drive Vault through provider-vault instead of OpenTofu?

    `opentofu` (the default) composes bootstrap/vault-auth: one Workspace per
    auth, whose tfstate is a Secret on the management cluster - state a rebuilt
    cluster cannot bring back, which is why a fresh apply then fails with
    "path is already in use". `provider-vault` composes vault/vault-k8s-auth:
    native managed resources, no state, and `adoption` to take over what the
    Workspace created (crossplane-configurations#482).

    A switch rather than a swap: during the migration the same Vault objects
    have two owners, and neither side may delete while the other holds them."""
    ((spec?.vaultIssuer or {})?.authProvider or "opentofu") == "provider-vault"
}

# --- an auth on ANOTHER Vault ----------------------------------------------
# LabDA runs two: cert-manager signs from the PKI Vault, while External Secrets
# reads from an OpenBao (crossplane-configurations#508 point 6). A VaultK8sAuth
# drives exactly one Vault through one provider config, so an additionalAuth
# that names a different `vaultProviderConfigRef` gets a VaultK8sAuth of its
# own -- one per foreign provider config. provider-vault only: the OpenTofu path
# carries one AppRole Secret for every auth and cannot aim two of them apart.
issuerVaultPc = lambda spec: {str:} -> str {
    (spec?.vaultIssuer or {})?.vaultProviderConfigRef or "vault"
}

isForeignAuth = lambda spec: {str:}, a: {str:} -> bool {
    bool(a?.vaultProviderConfigRef) and a.vaultProviderConfigRef != issuerVaultPc(spec)
}

localAuths = lambda spec: {str:} -> [{str:}] {
    [a for a in ((spec?.vaultIssuer or {})?.additionalAuths or []) if not isForeignAuth(spec, a)]
}

foreignAuths = lambda spec: {str:} -> {str:[{str:}]} {
    """Foreign auths grouped by provider config, in first-seen order."""
    _all = [a for a in ((spec?.vaultIssuer or {})?.additionalAuths or []) if isForeignAuth(spec, a)]
    _pcs = [p for i, p in [a.vaultProviderConfigRef for a in _all] if p not in [a.vaultProviderConfigRef for a in _all][:i:]]
    {p: [a for a in _all if a.vaultProviderConfigRef == p] for p in _pcs}
}

foreignVaultAuthKey = lambda name: str, pc: str -> str {
    "{}-vault-auth-{}".format(name, pc)
}

# --- the cluster's OWN KV mount ----------------------------------------------
# LabDA gives every cluster one KV v2 mount named after it, read whole by its
# External Secrets (`labda-dev-a/data/backstage`). vault/vault-k8s-auth builds
# policies from SUBTREES of a mount (`own`, `_shared`) and cannot grant a whole
# one, so `ownKvMount: true` composes the mount and its read policy here.
#
# Only the mount NAMED AFTER THE CLUSTER, never a chosen one: a whole-mount read
# of an arbitrary name is how a cluster reads another's secrets. The policy is
# xp-<cluster>-<auth>-own, inside the xp-* prefix both Vault AppRoles may write.
#
# The mount is created and never deleted -- no `Delete` in its management
# policies -- so a teardown keeps the secrets, like the LabDA build pipeline.
# The policy has a full lifecycle: without the role that names it, it is dead.
ownKvPolicyName = lambda cluster: str, a: {str:} -> str {
    "xp-{}-{}-own".format(cluster, a?.name or "extra")
}

ownKvResources = lambda name: str, ns: str, cluster: str, pc: str, a: {str:} -> [{str:any}] {
    _auth = a?.name or "extra"
    _mountKey = "{}-kv-{}".format(name, _auth)
    _policyKey = "{}-kv-{}-policy".format(name, _auth)
    _pcRef = {name = pc, kind = "ClusterProviderConfig"}
    [
        {
            apiVersion = "vault.vault.m.upbound.io/v1alpha1"
            kind = "Mount"
            metadata = {
                name = _mountKey
                namespace = ns
                annotations = {
                    "krm.kcl.dev/composition-resource-name" = _mountKey
                    # The path IS the identity: an existing mount is adopted
                    # instead of colliding with "path is already in use".
                    "crossplane.io/external-name" = cluster
                }
            }
            spec = {
                managementPolicies = ["Observe", "Create", "Update", "LateInitialize"]
                providerConfigRef = _pcRef
                forProvider = {
                    path = cluster
                    $type = "kv"
                    options = {version = "2"}
                    description = "KV v2 of cluster {} -- read by its External Secrets".format(cluster)
                }
            }
        }
        {
            apiVersion = "vault.vault.m.upbound.io/v1alpha1"
            kind = "Policy"
            metadata = {
                name = _policyKey
                namespace = ns
                annotations = {
                    "krm.kcl.dev/composition-resource-name" = _policyKey
                    "crossplane.io/external-name" = ownKvPolicyName(cluster, a)
                }
            }
            spec = {
                providerConfigRef = _pcRef
                forProvider = {
                    name = ownKvPolicyName(cluster, a)
                    policy = "path \"{0}/data/*\" {{ capabilities = [\"read\"] }}\npath \"{0}/metadata/*\" {{ capabilities = [\"read\", \"list\"] }}\n".format(cluster)
                }
            }
        }
    ]
}

# Who creates the own mount and its policy: `ownKvProviderConfigRef` when set
# (LabUL: a CPC that may create mounts, while the auth stays on the issuer's
# AppRole -- stuttgart-things#5016 A2), else the auth's own provider config,
# else the issuer's.
ownKvProviderConfig = lambda a: {str:}, issuerPc: str -> str {
    a?.ownKvProviderConfigRef or a?.vaultProviderConfigRef or issuerPc
}

authProblems = lambda spec: {str:}, cluster: str -> [str] {
    """What an additionalAuth may not ask for. Empty when fine."""
    _native = nativeVaultAuth(spec)
    ["additionalAuth {}: vaultProviderConfigRef {} differs from the issuer's but authProvider is not provider-vault — the OpenTofu path drives every auth with one AppRole".format(a?.name, a.vaultProviderConfigRef) for a in ((spec?.vaultIssuer or {})?.additionalAuths or []) if isForeignAuth(spec, a) and not _native] + ["additionalAuth {}: on another Vault ({}) but no vaultAddr — the VaultK8sAuth publishes it as the address its consumers log in to".format(a?.name, a.vaultProviderConfigRef) for a in ((spec?.vaultIssuer or {})?.additionalAuths or []) if isForeignAuth(spec, a) and not a?.vaultAddr] + ["additionalAuth {}: ownKvMount needs authProvider provider-vault — the mount and its policy are provider-vault resources".format(a?.name) for a in ((spec?.vaultIssuer or {})?.additionalAuths or []) if a?.ownKvMount and not _native] + ["additionalAuth {}: ownKvMount needs a cluster name to name the mount after".format(a?.name) for a in ((spec?.vaultIssuer or {})?.additionalAuths or []) if a?.ownKvMount and not cluster] + ["additionalAuth {}: ownKvProviderConfigRef without ownKvMount -- it only names who creates the own mount".format(a?.name) for a in ((spec?.vaultIssuer or {})?.additionalAuths or []) if a?.ownKvProviderConfigRef and not a?.ownKvMount]
}

vaultAuthApiVersion = lambda spec: {str:} -> str {
    """API group of the VaultK8sAuth child - the two packages share the kind."""
    "vault.stuttgart-things.com/v1alpha1" if nativeVaultAuth(spec) else "config.stuttgart-things.com/v1alpha1"
}

certManagerReady = lambda ocds: {str:}, key: str -> bool {
    """Is cert-manager's webhook SERVING on the target?

    Reads the webhook Service's Endpoints. An address appears there only once the
    backing pod passes its readiness probe AND the Service selects it — i.e. only
    once a request would actually reach the webhook. Deliberately not the CRD
    (creating a ClusterIssuer goes through the validating webhook, so a present
    CRD with a webhook that is not serving fails the apply the same way) and
    deliberately not the Deployment's readyReplicas, which says a pod is ready but
    nothing about Service routing.

    Endpoints also has no required properties, so the Observe child can embed a
    bare metadata-only manifest. A Deployment cannot: `kubeconform -strict`
    rejects one without `spec`, which is exactly how the first attempt at this
    gate failed the Configuration's verify job (embedded-INVALID on xr-max).

    Absent from ocds -> False. That is the state on the very first reconcile,
    before the Observe child exists at all, and it must read as "not ready"
    rather than as an error.
    """
    _subsets = (ocds[key].Resource?.status?.atProvider?.manifest?.subsets or []) if key in ocds else []
    len([s for s in _subsets if len(s?.addresses or []) > 0]) > 0
}

_hasCondition = lambda ocds: {str:}, key: str, t: str -> bool {
    _conds = (ocds[key].Resource?.status?.conditions or []) if key in ocds else []
    len([c for c in _conds if c?.type == t and c?.status == "True"]) > 0
}

_reviewerSecretsInUse = lambda ocds: {str:}, authKeys: [str] -> [str] {
    _auths = [ocds[k].Resource?.spec?.k8sAuths or [] for k in authKeys if k in ocds]
    [a.backendConfig.secretName for auths in _auths for a in auths if a?.backendConfig?.secretName]
}

reviewerPlan = lambda ocds: {str:}, name: str, authKeys: [str] -> {str:} {
    """Which reviewer Secret the VaultK8sAuths read, and what stays meanwhile.

    `<name>-reviewer-read` is the Object that writes `<name>-reviewer-conn` as its
    connection Secret. `<name>-reviewer-secret` is the Object up to 0.27.0, which
    carried the token in its spec and wrote the Secret `<name>-reviewer`.

    Ready alone does not prove that the Secret exists: provider-kubernetes sets it
    before it reads the connection details. A failed read clears Synced.

    One-way once a VaultK8sAuth reads the new Secret: a failed read must not take
    the reviewer off a mount that works. The old Object stays until no VaultK8sAuth
    names its Secret any more.
    """
    _readKey = "{}-reviewer-read".format(name)
    _oldKey = "{}-reviewer-secret".format(name)
    _new = "{}-reviewer-conn".format(name)
    _oldSecret = "{}-reviewer".format(name)
    _inUse = _reviewerSecretsInUse(ocds, authKeys)
    _written = _new in _inUse or (_hasCondition(ocds, _readKey, "Ready") and _hasCondition(ocds, _readKey, "Synced"))
    _old = _oldKey in ocds
    {
        available = _written or _old
        secret = _new if _written or not _old else _oldSecret
        keepOld = _old and (not _written or _oldSecret in _inUse)
    }
}

gateOpen = lambda ready: bool, exists: bool -> bool {
    """Should a gated child be emitted?

    `ready` is the gate (e.g. the CNI is up). `exists` says the child is already
    in ocds, and makes the gate ONE-WAY on purpose: not emitting a child that
    exists means Crossplane deletes it, so a gate that could re-close would tear
    Flux down the moment the CNI Release blipped not-Ready during a chart
    upgrade. The gate is about install ordering, not about continuously
    enforcing a dependency.
    """
    ready or exists
}

depApp = lambda owner: str, dep: str -> str {
    """Owning app of a dependsOn reference. "cert-manager:install" is
    cross-artifact; a bare name is a sibling in the same app."""
    dep.split(":")[0] if ":" in dep else owner
}

depComponent = lambda dep: str -> str {
    dep.split(":")[1] if ":" in dep else dep
}

depName = lambda owner: str, dep: str -> str {
    """The emitted Kustomization name — globally unique, since app names are."""
    depApp(owner, dep) + "-" + depComponent(dep)
}

appSources = lambda spec: {str:} -> [{str:}] {
    """OCIRepository sources for the FluxInit child — one per enabled app.

    The source is named after the app, which is what lets appEntries() reference
    it without the user restating the name.
    """
    [{
        name = _n
        kind = "OCIRepository"
        url = cat.get(_n).artifact
        ref = (_a?.version or cat.get(_n).defaultVersion)
    } for _n, _a in enabledApps(spec)]
}

# One step of a dotted path: read `seg` out of `cur`, where seg may carry a
# `[N]` index. Undefined for anything absent, which is what makes the whole walk
# collapse to "" rather than to a partial value.
_step = lambda cur, seg: str -> any {
    _isIdx = seg.endswith("]") and "[" in seg
    _field = seg.split("[")[0] if _isIdx else seg
    _next = cur[_field] if (typeof(cur) == "dict" and _field in cur) else Undefined
    _i = int(seg.split("[")[1].replace("]", "")) if _isIdx else 0
    (_next[_i] if (typeof(_next) == "list" and len(_next) > _i) else Undefined) if _isIdx else _next
}

resolveSource = lambda discovered: {str:}, path: str -> str {
    """Read one catalog `substitutionSources` path out of the discovered facts.

    Walks a dotted path of up to four segments, each of which may carry a `[N]`
    index — `ipReservation.domain`, `ipReservation.ipAddresses[0]`,
    `vaultIssuer.auths.eso.mountPath`.

    Four rather than unbounded, and dotted rather than a query language, for the
    reason the two-segment version gave: a general path language would need its
    own error semantics, and the failure it would introduce — an unresolvable
    path silently yielding "" — is the very one requiredSubstitutions exists to
    prevent. The bound keeps this a lookup. It grew from two to four when the
    Vault mount a cluster created became discoverable, which is genuinely nested
    (crossplane-configurations#260); raise it again only for a real path, never
    in advance.

    Returns "" for anything absent, so callers can treat "" as "not discovered",
    and a path deeper than four reads as absent rather than as a truncated
    prefix — the one outcome that would be worse than not resolving at all.
    """
    _seg = path.split(".")
    _v1 = _step(discovered, _seg[0]) if len(_seg) > 0 else Undefined
    _v2 = _step(_v1, _seg[1]) if len(_seg) > 1 else _v1
    _v3 = _step(_v2, _seg[2]) if len(_seg) > 2 else _v2
    _val = _step(_v3, _seg[3]) if len(_seg) > 3 else _v3
    _tooDeep = len(_seg) > 4
    "" if (_tooDeep or _val == Undefined or _val == None or typeof(_val) == "dict" or typeof(_val) == "list") else str(_val)
}

discoveredSubstitutions = lambda comp: cs.Component, discovered: {str:} -> {str:str} {
    """The subset of a component's substitutionSources that actually resolves.

    Only non-empty results are kept: an entry resolving to nothing must leave the
    variable UNSET so requiredSubstitutions rejects it by name, rather than
    substituting a blank that Flux would deploy without complaint.
    """
    {k: resolveSource(discovered, v) for k, v in (comp?.substitutionSources or {}) if resolveSource(discovered, v) != ""}
}

appEntries = lambda spec: {str:}, discovered: {str:} = {} -> [{str:}] {
    """FluxApps `apps[]` entries — one per enabled component of each enabled app.

    An app is not necessarily one Kustomization (dapr ships control-plane +
    template-execution), so components are expanded here and dependsOn is
    rewritten to the emitted '{app}-{component}' names.

    A component still WAITING for a discoverable value is held back rather than
    emitted blank — see componentIsPending. It is held back alone: its siblings
    keep deploying, which is what lets external-secrets install the operator on
    the reconcile before its ClusterSecretStore learns the auth mount path.
    """
    sum([[{
        name = "{}-{}".format(_n, _c.name)
        path = _c.path
        sourceRef = {kind = "OCIRepository", name = _n}
        if _c.dependsOn:
            dependsOn = [{name = depName(_n, _d)} for _d in _c.dependsOn]
        if (((_a?.components or {})[_c.name] or {})?.timeout or _c.timeout):
            timeout = ((_a?.components or {})[_c.name] or {})?.timeout or _c.timeout
        if discoveredSubstitutions(_c, discovered) | (_a?.substitute or {}) | (((_a?.components or {})[_c.name] or {})?.substitute or {}):
            # Discovered values go UNDERNEATH: an explicit value in the XR always
            # wins, so a cluster can still break out of what the platform found.
            substitute = discoveredSubstitutions(_c, discovered) | (_a?.substitute or {}) | (((_a?.components or {})[_c.name] or {})?.substitute or {})
        if ((_a?.components or {})[_c.name] or {})?.substituteFrom:
            substituteFrom = ((_a?.components or {})[_c.name] or {}).substituteFrom
        if (((_a?.components or {})[_c.name] or {})?.targetNamespace or _a?.targetNamespace):
            targetNamespace = ((_a?.components or {})[_c.name] or {})?.targetNamespace or _a?.targetNamespace
    } for _c in cat.get(_n).components if compEnabled(_c, (_a?.components or {})[_c.name] or {}) and not componentIsPending(_a, _c, discovered)] for _n, _a in enabledApps(spec)], [])
}

_compOverride = lambda app: {str:}, name: str -> {str:} {
    (app?.components or {})[name] or {}
}

_compSupplied = lambda app: {str:}, cname: str, comp: cs.Component, discovered: {str:} -> {str:} {
    """Everything that supplies a value to one component, discovered included.

    A value the platform can discover counts as supplied — that is the point of
    substitutionSources. Only RESOLVABLE ones count; an entry that reads nothing
    is still missing."""
    discoveredSubstitutions(comp, discovered) | (app?.substitute or {}) | (_compOverride(app, cname)?.substitute or {})
}

_checkedComps = lambda name: str, app: {str:} -> [cs.Component] {
    """Enabled components worth checking. One carrying substituteFrom is skipped
    — its values come from a ConfigMap/Secret resolved at build time, which
    cannot be checked statically."""
    [c for c in cat.get(name).components if compEnabled(c, _compOverride(app, c.name)) and not _compOverride(app, c.name)?.substituteFrom]
}

# A required variable that nothing supplies is one of two very different things,
# and treating them alike is what made an app impossible to enable
# (crossplane-configurations#277).
#
#   NO source declared    nothing will ever supply it — a typo or missing
#                         config. Fatal: reject at render time, by name.
#   source declared       the platform CAN discover it, just not yet — the
#                         status it reads from is produced by this same
#                         Composition. A transient state, not an error.
#
# The second used to be fatal too, which deadlocked: enabling
# `vaultIssuer.additionalAuths[eso]` and `apps.external-secrets` in one step
# aborted the whole Composition BEFORE it emitted the auth the app was waiting
# for. Nothing converged, and every other component stopped reconciling with it.
_compMissing = lambda app: {str:}, comp: cs.Component, discovered: {str:} -> [str] {
    _sup = _compSupplied(app, comp.name, comp, discovered)
    [v for v in comp.requiredSubstitutions if v not in _sup]
}

_compPending = lambda app: {str:}, comp: cs.Component, discovered: {str:} -> [str] {
    """Missing variables the component knows how to discover — waiting, not broken."""
    [v for v in _compMissing(app, comp, discovered) if v in (comp?.substitutionSources or {})]
}

_compFatal = lambda app: {str:}, comp: cs.Component, discovered: {str:} -> [str] {
    """Missing variables nothing can ever supply."""
    [v for v in _compMissing(app, comp, discovered) if v not in (comp?.substitutionSources or {})]
}

componentIsPending = lambda app: {str:}, comp: cs.Component, discovered: {str:} -> bool {
    """Hold this component back this reconcile: it is waiting on a value the
    platform will produce. Emitting it with the variable unset would deploy
    something that looks configured and is not."""
    len(_compPending(app, comp, discovered)) > 0
}

missingSubstitutions = lambda spec: {str:}, discovered: {str:} = {} -> [str] {
    """Required substitution variables that NOTHING can supply — fatal.

    Flux replaces an undefined variable with an empty string instead of failing,
    so a missing one is a silently broken deploy. Variables the component
    declares a source for are excluded here and reported by
    pendingSubstitutions instead; see the note above _compMissing.
    """
    sum([[n + "-" + c.name + ": " + v for c in _checkedComps(n, a) for v in _compFatal(a, c, discovered)] for n, a in enabledApps(spec)], [])
}

pendingSubstitutions = lambda spec: {str:}, discovered: {str:} = {} -> [str] {
    """Variables a component is WAITING for — discoverable, not yet discovered.

    Published on the status so a held-back component reads as waiting rather
    than as forgotten. Without that, an app enabled on the XR simply would not
    appear, which is the second-worst kind of silence."""
    sum([[n + "-" + c.name + ": " + v for c in _checkedComps(n, a) for v in _compPending(a, c, discovered)] for n, a in enabledApps(spec)], [])
}

_compEnabled = lambda apps: {str:}, appName: str, compName: str -> bool {
    """Is a (possibly cross-app) component enabled in this XR?"""
    _match = [c for c in cat.get(appName).components if c.name == compName]
    len(_match) > 0 and compEnabled(_match[0], ((apps[appName] or {})?.components or {})[compName] or {})
}

appDepProblems = lambda name: str, app: {str:}, apps: {str:} -> [str] {
    """Dependencies of one app that cannot be satisfied by this XR.

    Deliberately rejects rather than auto-enabling the missing app: a toggle that
    silently installs artifacts you did not list gets confusing with transitive
    chains, and it conflicts with disable-prunes. The message names what to add.
    """
    _checked = [c for c in cat.get(name).components if compEnabled(c, _compOverride(app, c.name))]
    _pairs = sum([[{owner = c.name, dep = d} for d in c.dependsOn] for c in _checked], [])
    _noApp = [name + "-" + p.owner + " depends on " + p.dep + ", but app '" + depApp(name, p.dep) + "' is not enabled — add it to spec.apps" for p in _pairs if depApp(name, p.dep) not in apps]
    _offComp = [name + "-" + p.owner + " depends on " + p.dep + ", but component '" + depComponent(p.dep) + "' of app '" + depApp(name, p.dep) + "' is disabled — enable it or drop the dependency" for p in _pairs if depApp(name, p.dep) in apps and not _compEnabled(apps, depApp(name, p.dep), depComponent(p.dep))]
    _noApp + _offComp
}

depProblems = lambda spec: {str:} -> [str] {
    """Every unsatisfiable dependency in this XR, as human-readable messages."""
    _apps = enabledApps(spec)
    sum([appDepProblems(_n, _a, _apps) for _n, _a in _apps], [])
}

validate = lambda spec: {str:}, discovered: {str:} = {} -> bool {
    """Rules that must hold before anything is emitted.

    The fluxInit rule is also a CEL rule on the XRD (which fails at apply time,
    a much better signal); it is repeated here so the module is safe for any
    caller, not only that XRD.
    """
    _apps = enabledApps(spec)
    assert fluxInitEnabled(spec) or len(_apps) == 0, "apps are enabled but fluxInit is disabled — fluxInit creates the Flux sources every app references; enable fluxInit or disable all apps"

    # An unsatisfiable dependency would sit in DependencyNotReady forever; fail at
    # render instead, naming what to add. Covers cross-artifact references
    # ("cert-manager:install") as well as siblings.
    # KCL does NOT interpolate ${} inside assert messages — it prints the
    # placeholder literally — so the messages are concatenated.
    _depProblems = depProblems(spec)
    assert len(_depProblems) == 0, "unsatisfiable dependencies — " + "; ".join(_depProblems)
    _missing = missingSubstitutions(spec, discovered)
    assert len(_missing) == 0, "required substitution variables are not supplied (Flux substitutes empty strings rather than failing, so this would deploy silently broken): " + ", ".join(_missing)
    True
}

wildcardCertEnabled = lambda spec: {str:}, domain: str -> bool {
    """Whether to compose the wildcard Certificate for this cluster.

    Opt-IN, and gated on a domain having been DISCOVERED — a Certificate whose
    only dnsName is "*." is rejected by cert-manager, and one that is silently
    never issued is worse than one that was never composed. The domain arrives
    from the ipReservation child (status.components.ipReservation.domain), so
    this is False until that reports, and stays False when ipReservation is off.

    The Secret it fills is the one a Gateway listener names in certificateRefs:
    cert-manager writes it, the Gateway picks it up and the HTTPS listener goes
    Programmed on its own.
    """
    (((spec?.vaultIssuer or {})?.wildcardCertificate or {})?.enabled or False) and domain != ""
}

# --- Bound ServiceAccounts for the additional Vault auths -------------------
# A Kubernetes-auth role binds a ServiceAccount by name; Vault does not create
# it, and neither did anything else. On homerun2-test1 `external-secrets/eso`
# came from hand-written Terraform, so a cluster built from an XR got a mount
# and a role bound to a ServiceAccount that did not exist — the ClusterSecretStore
# then fails at login with the same shape as the certmanager SA in
# crossplane-configurations#435.
#
# Opt-in per auth, because the cert-manager auth binds the CHART's own
# ServiceAccount and creating a second one there would be wrong. eso is the case
# that needs it: nothing else owns that identity.
boundServiceAccounts = lambda spec: {str:} -> [{str:str}] {
    """Every (namespace, name) pair an additionalAuth asks this module to create.

    Deduplicated and sorted: two auths may legitimately bind the same
    ServiceAccount, and composing it twice is a duplicate resource name rather
    than a second object.
    """
    _auths = [a for a in (((spec?.vaultIssuer or {})?.additionalAuths) or []) if a?.createServiceAccounts]
    _pairs = {"{}/{}".format(_ns, _n): {namespace = _ns, name = _n} for a in _auths for _ns in (a?.boundServiceAccountNamespaces or ["default"]) for _n in (a?.boundServiceAccountNames or ["default"])}
    [_pairs[k] for k in sorted(_pairs)]
}

boundServiceAccountNamespaces = lambda spec: {str:} -> [str] {
    """The namespaces those ServiceAccounts live in, deduplicated and sorted.

    Composed with [Observe, Create]: the namespace usually arrives with the app
    (external-secrets is installed by Argo CD with CreateNamespace=true), and
    adopting it is what keeps this from being a race. Creating it when it is
    missing is what keeps the ServiceAccount from erroring in a retry loop until
    the app shows up.
    """
    sorted({p.namespace: True for p in boundServiceAccounts(spec)})
}

# --- Cluster-owned secrets in Vault ----------------------------------------
# The values that belong to the CLUSTER rather than to an app: the Grafana
# admin, the Alertmanager webhook token. They were seeded by hand, survived no
# teardown and were reconciled by nothing (crossplane-configurations#438,
# decision 5.5).
#
# One mount, deliberately: `observability` is the only one a cluster build may
# seed. The app-owned sets (homerun2, schmetterpause) stay Terraform — a
# credential that can write those is a credential that can rewrite an app's
# database password.
#
# The generated values live in the Workspace's tfstate, which is a Secret on the
# control plane. That is the same exposure VaultK8sAuth already carries for its
# AppRole credentials, and it was accepted as such.
_CLUSTER_SECRETS_HCL = """terraform {
  required_providers {
    vault = {
      source  = "hashicorp/vault"
      version = "~> 3.25"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

variable "vault_addr" {
  type = string
}

variable "mount" {
  type = string
}

variable "entry" {
  type = string
}

# Maps travel as JSON: a Workspace var is a string, so the alternative would be
# one variable per key and a module that is no longer a constant.
variable "generated_keys_json" {
  type = string
}

variable "literal_values_json" {
  type = string
}

variable "vault_role_id" {
  type = string
}

variable "vault_secret_id" {
  type      = string
  sensitive = true
}

locals {
  generated_keys = jsondecode(var.generated_keys_json)
  literal_values = jsondecode(var.literal_values_json)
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

# Alphanumeric on purpose. These values travel through Helm values, a URL query
# and a file an Alertmanager config reads back -- every one of those has its own
# quoting rules, and 32 alphanumeric characters carry more entropy than 16 with
# punctuation anyway.
resource "random_password" "generated" {
  for_each = local.generated_keys

  length  = each.value
  special = false
}

# delete_all_versions is what makes a teardown a real delete: without it the
# destroy leaves the versions behind and the next cluster of the same name
# reads the old password.
resource "vault_kv_secret_v2" "cluster" {
  mount               = var.mount
  name                = var.entry
  delete_all_versions = true

  data_json = jsonencode(merge(
    local.literal_values,
    { for k, r in random_password.generated : k => r.result },
  ))
}
"""

# What kube-prometheus-stack's ExternalSecrets read out of observability/<cluster>:
# grafana-admin-user / grafana-admin-password
# (stuttgart-things/argocd infra/kube-prometheus-stack/secrets). Defaulting to
# exactly that set is what makes `clusterSecrets: {enabled: true}` sufficient —
# anything else and the AppSet's label gate opens onto a half-filled entry.
#
# NOT alertmanager-webhook-token, which 0.23 generated. That token is the
# omni-pitcher's AUTH_TOKEN on platform-sthings and has to be identical on every
# cluster; a random one synced cleanly on rancher-join-test5 and would have sent
# every alert into a 401. It lives once in observability/_omni-pitcher and the
# stack reads it from there (crossplane-configurations#438). Generating it here
# anyway would leave a plausible-looking dead value in every cluster's entry.
CLUSTER_SECRETS_DEFAULT_GENERATE = [{key = "grafana-admin-password", length = 32}]
CLUSTER_SECRETS_DEFAULT_DATA = {"grafana-admin-user" = "admin"}

clusterSecretsEnabled = lambda spec: {str:} -> bool {
    """Opt-IN. Off keeps today's behaviour: the entry is seeded by hand and
    outlives the cluster."""
    (spec?.clusterSecrets or {})?.enabled or False
}

clusterSecretsEntry = lambda spec: {str:}, cluster: str -> str {
    """Entry name under the mount. The cluster name unless overridden — the same
    default the AppSet uses for its remoteKey."""
    (spec?.clusterSecrets or {})?.path or cluster
}

clusterSecretsWorkspace = lambda name: str, ns: str, spec: {str:}, cluster: str -> {str:any} {
    """The Workspace that owns this cluster's own secrets in Vault.

    Values travel as Workspace VARS, never baked into the HCL: the module stays
    a constant, and a cluster name never lands inside a quoted HCL literal.
    """
    _cs = spec?.clusterSecrets or {}
    _addr = _cs?.vaultAddr or ((spec?.vaultIssuer or {})?.vaultAddr or "")
    assert _addr, "clusterSecrets needs vaultAddr — the Workspace that owns the secrets of " + cluster + " has to know which Vault that is (vaultIssuer.vaultAddr is used when it is set)"
    _gen = _cs?.generate or CLUSTER_SECRETS_DEFAULT_GENERATE
    _generated = {g.key: (g?.length or 32) for g in _gen}
    _literals = _cs?.data or CLUSTER_SECRETS_DEFAULT_DATA
    assert len(_generated) + len(_literals) > 0, "clusterSecrets is enabled but neither generate nor data has an entry — an empty KV entry is written and every ExternalSecret reading it fails by key"

    # Computed ONCE, outside the config block: a later entry there sees the keys
    # already set, so a second `.format(name)` inside metadata would read the
    # name that was just assigned and produce `<x>-cluster-secrets-cluster-secrets`.
    _key = "{}-cluster-secrets".format(name)
    {
        apiVersion = "opentofu.m.upbound.io/v1beta1"
        kind = "Workspace"
        metadata = {
            name = _key
            namespace = ns
            annotations = {"krm.kcl.dev/composition-resource-name" = _key}
        }
        spec = {
            providerConfigRef = {
                name = _cs?.providerConfigName or "in-cluster"
                kind = "ClusterProviderConfig"
            }
            forProvider = {
                source = "Inline"
                module = _CLUSTER_SECRETS_HCL
                vars = [
                    {key = "vault_addr", value = _addr}
                    {key = "mount", value = _cs?.mount or "observability"}
                    {key = "entry", value = clusterSecretsEntry(spec, cluster)}
                    {key = "generated_keys_json", value = json.encode(_generated)}
                    {key = "literal_values_json", value = json.encode(_literals)}
                ]
                varFiles = [{
                    source = "SecretKey"
                    format = "HCL"
                    secretKeyRef = {
                        name = _cs?.credentialSecret or "vault-cluster-secrets-writer"
                        key = "terraform.tfvars"
                    }
                }]
            }
        }
    }
}

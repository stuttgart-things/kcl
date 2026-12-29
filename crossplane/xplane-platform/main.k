"""
xplane-platform — function-kcl module for the platform Crossplane Configuration.

Composes one child XR per enabled component of a cluster's platform:
  0. Cni       (cni Configuration)        — cluster networking; opt-in, and the
     other children are gated on it, because a cluster with no CNI has NotReady
     nodes and a Helm install aimed at it times out rather than failing fast
  1. FluxInit  (flux-init Configuration)  — Flux itself, plus one OCIRepository
     source per enabled app
  2. FluxApps  (flux-apps Configuration)  — one Kustomization per enabled
     component of each enabled app

Render and status happen in a single pass: the module emits the child XRs AND
patches the XR status from `ocds`. On the first reconcile `ocds` is empty, so
status.ready starts False and converges as the children become Ready.

All decision logic lives in logic.k so it is unit-testable without Crossplane;
this file only marshals option("params") in and `items` out.
"""

import .logic as l

_params = option("params") or {}
_oxr = _params?.oxr or {}
_ocds = _params?.ocds or {}

_spec = _oxr?.spec or {}
_meta = _oxr?.metadata or {}
_name = _meta?.name or "platform"
_namespace = _meta?.namespace or "default"

_shared = l.resolveShared(_spec)

_fluxEnabled = l.fluxInitEnabled(_spec)
_apps = l.enabledApps(_spec)
_appsEnabled = len(_apps) > 0
_cniEnabled = l.cniEnabled(_spec)
_ciliumEnabled = l.ciliumEnabled(_spec)
_ipResEnabled = l.ipReservationEnabled(_spec)
_vaultIssuerEnabled = l.vaultIssuerEnabled(_spec)

_cniKey = "{}-cni".format(_name)
_fluxKey = "{}-flux-init".format(_name)
_appsKey = "{}-flux-apps".format(_name)
_ciliumKey = "{}-cilium".format(_name)
_ipResKey = "{}-ip-reservation".format(_name)
_vaultAuthKey = "{}-vault-auth".format(_name)
_vaultPkiKey = "{}-vault-pki".format(_name)
_issuerKey = "{}-cluster-issuer".format(_name)
_tokenReqKey = "{}-cert-manager-tokenrequest".format(_name)

# --- Read child status back (needed by the CNI gate below, so defined early) ---
_readStatus = lambda key: str -> {str:} {
    (_ocds[key].Resource?.status or {}) if key in _ocds else {}
}
_isReady = lambda st: {str:} -> bool {
    len([c for c in (st?.conditions or []) if c.type == "Ready" and c.status == "True"]) > 0
}

# --- Facts this Platform discovered, keyed the way the catalog addresses them ---
# The keys ARE the component names, so a catalog `substitutionSources` path reads
# like the status it comes from: "ipReservation.domain" is
# status.components.ipReservation.domain. Same values the status block below
# publishes — built once here so the two cannot drift apart.
#
# Only facts belong here. A value a cluster CHOOSES (which Secret a certificate
# lands in) has no entry and stays the XR's job.
# The Gateway's name. The cilium artifact takes it as
# `${CILIUM_GATEWAY_NAME:-cilium-gateway}`, so it has ALWAYS been configurable
# and never configured — every cluster silently got the default, and every app
# that needed the name had to be told it by hand (GATEWAY_NAME was a required
# substitution on headlamp and machinery).
#
# So the module now SETS it rather than letting the artifact default it, and
# publishes the same value. Setting what we publish is the point: reading the
# artifact's default into a constant here would put the same string in two
# repositories, and the next person to change one would not find the other.
#
# The default stays `cilium-gateway`, deliberately. Deriving it from the cluster
# name would be defensible — but the Gateway lives on the TARGET cluster, one
# per cluster, so it does not collide, and renaming it on an existing cluster
# breaks every HTTPRoute that already references it. Discoverability is the gap;
# a rename is a separate decision.
_gatewayName = ((_spec?.apps or {})?.cilium?.substitute or {})?.CILIUM_GATEWAY_NAME or "cilium-gateway"

_discovered = {
    gateway = {
        name = _gatewayName
    }
    ipReservation = {
        domain = l.clusterDomain(_readStatus(_ipResKey)?.fqdn or "")
        ipAddresses = _readStatus(_ipResKey)?.ipAddresses or []
        zone = _readStatus(_ipResKey)?.zone or ""
    }
    vaultIssuer = {
        # Keyed by auth name, unlike the VaultK8sAuth's own status, which keeps
        # the list it was given. Different layers, different jobs: there the
        # status mirrors what was asked for, here it is ADDRESSED — a catalog
        # entry says `vaultIssuer.auths.eso.mountPath`, and an index would break
        # the moment someone reorders spec.vaultIssuer.additionalAuths.
        # A foreign VaultK8sAuth (another Vault) reports its auths the same
        # way; auth names are unique across all of them.
        auths = {a.name: a for k in [_vaultAuthKey] + [l.foreignVaultAuthKey(_name, pc) for pc in l.foreignAuths(_spec)] for a in ((_readStatus(k)?.share or {})?.auths or []) if a?.name}
    }
}

# Validated against what was discovered: a variable the platform can supply is
# not "missing" just because the XR omitted it — that is the point of
# substitutionSources. One that resolves to nothing still fails, by name.
_valid = l.validate(_spec, _discovered)

# --- Child 0: Cni ---
# Not just another component: until it is Ready the target cluster's nodes are
# NotReady, so nothing schedules — and a Helm install aimed at such a cluster
# does not fail fast, it times out and retries. So the other children are held
# until this one reports ready.
_cniSpec = _spec?.cni or {}
_cniStatus = _readStatus(_cniKey)
_cniReady = _isReady(_cniStatus)

_cniXR = {
    apiVersion = "config.stuttgart-things.com/v1alpha1"
    kind = "Cni"
    metadata = {
        name = _cniKey
        namespace = _namespace
        annotations = {"krm.kcl.dev/composition-resource-name" = _cniKey}
    }
    spec = {
        if _shared?.clusterName:
            clusterName = _shared.clusterName
        if _shared.helmProviderConfigRef:
            helmProviderConfigRef = _shared.helmProviderConfigRef
        observeProviderConfigRef = _shared.observeProviderConfigRef
        if _cniSpec?.provider:
            provider = _cniSpec.provider
        # NOT _shared.namespace: that is the Flux namespace. A CNI belongs in
        # kube-system, which the cni Configuration defaults to on its own.
        if _cniSpec?.namespace:
            namespace = _cniSpec.namespace
        if _cniSpec?.chart:
            chart = _cniSpec.chart
        if _cniSpec?.cilium:
            cilium = _cniSpec.cilium
        # Forwarded like cilium and values. Dropping it is silent and bad in a
        # specific way: cilium starts WITHOUT the Gateway API CRDs, enables no
        # Gateway controller, and installing them later changes nothing until
        # the operator and agents restart.
        if _cniSpec?.gatewayAPI:
            gatewayAPI = _cniSpec.gatewayAPI
        if _cniSpec?.values:
            values = _cniSpec.values
    }
}

# One-way gate: once a child exists, keep emitting it even if the CNI blips
# not-Ready during a chart upgrade — otherwise Crossplane would delete it.
_networkReady = _cniReady if _cniEnabled else True

# --- Child 1: FluxInit ---
# Sources are the union of what the XR declared and what enabling an app
# implies. The app-derived ones are what make `apps: {dapr: {}}` sufficient.
_fluxSpec = _spec?.fluxInit or {}
_declaredSources = ((_fluxSpec?.instance or {})?.sources or [])
_allSources = _declaredSources + l.appSources(_spec)

_fluxInitXR = {
    apiVersion = "config.stuttgart-things.com/v1alpha1"
    kind = "FluxInit"
    metadata = {
        name = _fluxKey
        namespace = _namespace
        annotations = {"krm.kcl.dev/composition-resource-name" = _fluxKey}
    }
    spec = {
        if _shared?.clusterName:
            clusterName = _shared.clusterName
        if _shared.helmProviderConfigRef:
            helmProviderConfigRef = _shared.helmProviderConfigRef
        if _shared.kubernetesProviderConfigRef:
            kubernetesProviderConfigRef = _shared.kubernetesProviderConfigRef
        observeProviderConfigRef = _shared.observeProviderConfigRef
        namespace = _shared.namespace
        if _fluxSpec?.operatorChart:
            operatorChart = _fluxSpec.operatorChart
        if (_fluxSpec?.instance or _allSources):
            instance = (_fluxSpec?.instance or {}) | ({sources = _allSources} if _allSources else {})
        if _fluxSpec?.kustomize:
            kustomize = _fluxSpec.kustomize
        if _fluxSpec?.sops:
            sops = _fluxSpec.sops
    }
}

# --- Child 2: FluxApps ---
# Only the kubernetes ref is projected: flux-apps takes no clusterName and no
# helm ref, so the shared contract is applied per component, not forwarded whole.
_fluxAppsXR = {
    apiVersion = "config.stuttgart-things.com/v1alpha1"
    kind = "FluxApps"
    metadata = {
        name = _appsKey
        namespace = _namespace
        annotations = {"krm.kcl.dev/composition-resource-name" = _appsKey}
    }
    spec = {
        kubernetesProviderConfigRef = _shared.kubernetesProviderConfigRef
        namespace = _shared.namespace
        apps = l.appEntries(_spec, _discovered)
    }
}

# --- Child 3: XIPReservation ---
# Reserves a clusterbook IP on the MANAGEMENT cluster (independent of the target
# CNI, so not network-gated). When cilium's dynamic LB is also enabled its
# reservationRef auto-wires to this child.
_ipResSpec = _spec?.ipReservation or {}
_ipReservationXR = {
    apiVersion = "resources.stuttgart-things.com/v1alpha1"
    kind = "XIPReservation"
    metadata = {
        name = _ipResKey
        namespace = _namespace
        annotations = {"krm.kcl.dev/composition-resource-name" = _ipResKey}
    }
    spec = {
        if _shared?.clusterName:
            clusterName = _shared.clusterName
        if _ipResSpec?.count:
            count = _ipResSpec.count
        if _ipResSpec?.ip:
            ip = _ipResSpec.ip
        if "createDNS" in _ipResSpec:
            createDNS = _ipResSpec.createDNS
        if _ipResSpec?.clusterbookProviderConfigRef:
            clusterbookProviderConfigRef = _ipResSpec.clusterbookProviderConfigRef
        # the XIPReservation observes the RemoteCluster in-cluster on the mgmt cluster
        kubernetesProviderConfigRef = _shared.observeProviderConfigRef
    }
}

# --- Child 4: Cilium (LoadBalancer + Gateway) ---
# Superset services on top of the CNI: LB pool + L2 announcement + Gateway.
# Defaults install.enabled=false (the CNI is `cni`'s job / already present) — it
# only layers the services, so it is gated on the network being up. When dynamic
# LB is requested and no reservationRef is set, auto-wire it to the ipReservation
# child so the reserved IP becomes the pool block.
_ciliumSpec = _spec?.cilium or {}
_ciliumInstall = _ciliumSpec?.install or {enabled = False}
_ciliumLB = _ciliumSpec?.loadBalancer or {}
_wantAutoRef = _ipResEnabled and (_ciliumLB?.ipMode or "static") == "dynamic" and not _ciliumLB?.reservationRef
_ciliumLBOut = _ciliumLB | ({reservationRef = _ipResKey} if _wantAutoRef else {})
_ciliumXR = {
    apiVersion = "config.stuttgart-things.com/v1alpha1"
    kind = "Cilium"
    metadata = {
        name = _ciliumKey
        namespace = _namespace
        annotations = {"krm.kcl.dev/composition-resource-name" = _ciliumKey}
    }
    spec = {
        if _shared?.clusterName:
            clusterName = _shared.clusterName
        if _shared.helmProviderConfigRef:
            helmProviderConfigRef = _shared.helmProviderConfigRef
        if _shared.kubernetesProviderConfigRef:
            kubernetesProviderConfigRef = _shared.kubernetesProviderConfigRef
        install = _ciliumInstall
        if _ciliumLBOut:
            loadBalancer = _ciliumLBOut
        if _ciliumSpec?.gateway:
            gateway = _ciliumSpec.gateway
    }
}

# --- Vault-issuer children (tokenless cert-manager -> Vault-PKI) ---
# 5 resources: VaultK8sAuth (Vault mount, opentofu Workspace via AppRole),
# VaultPkiSecret (CA bundle -> target cert-manager ns), and three
# provider-kubernetes Objects on the target (k8s-auth ClusterIssuer +
# TokenRequest Role/RoleBinding). cert-manager's CONTROLLER comes via
# apps.cert-manager (FluxApps); this only wires the tokenless issuer.
# Prereqs on the mgmt cluster in _namespace: the AppRole tfvars secret, the
# reviewer backendConfig secret, and the source CA secret.
_viSpec = _spec?.vaultIssuer or {}
_viAuthName = _viSpec?.authName or "certmanager"
_viCmNs = _viSpec?.certManagerNamespace or "cert-manager"
_viPkiMount = _viSpec?.pkiMount or "pki"
_viIssuerName = _viSpec?.issuerName or "vault-pki-k8s"
_viCaSecret = _viSpec?.caSecretName or "vault-pki-ca"
_viTargetRef = _shared.kubernetesProviderConfigRef
_viCmWebhookName = _viSpec?.certManagerWebhookName or "cert-manager-webhook"

# --- Reviewer JWT provisioning (auto) ---
# Vault's k8s-auth mount needs a token_reviewer_jwt from the TARGET (an
# auth-delegator SA), which the VaultK8sAuth reads from a secret on the MGMT
# cluster. autoReviewer provisions the whole chain: an auth-delegator SA +
# long-lived token Secret on the target, and an Object that reads ca.crt + token
# into its connection Secret on the mgmt cluster. An explicit reviewerSecret
# skips it. The token never passes through this module, so provider-kubernetes
# may run with --sanitize-secrets.
_viReviewerReadKey = "{}-reviewer-read".format(_name)
_viReviewerMgmtSecret = "{}-reviewer-conn".format(_name)
_viAutoReviewer = _viSpec.autoReviewer if "autoReviewer" in _viSpec else (not _viSpec?.reviewerSecret)

# Up to 0.27.0: an Object that carried the token in its spec. Only kept while a
# running cluster moves off its Secret.
_viReviewerOldKey = "{}-reviewer-secret".format(_name)
_viReviewer = l.reviewerPlan(_ocds, _viReviewerReadKey, _viReviewerMgmtSecret, _viReviewerOldKey, "{}-reviewer".format(_name), [_vaultAuthKey] + [l.foreignVaultAuthKey(_name, pc) for pc, _ in l.foreignAuths(_spec)])

# The reviewer secret the VaultK8sAuth reads, and whether it is available yet.
_viEffReviewerSecret = _viReviewer.secret if _viAutoReviewer else (_viSpec?.reviewerSecret or "")
_viReviewerAvailable = _viReviewer.available if _viAutoReviewer else (_viSpec?.reviewerSecret != None)

# Which VaultK8sAuth drives Vault. `opentofu` (default) is bootstrap/vault-auth:
# one OpenTofu Workspace per auth, whose tfstate is a Secret on the management
# cluster. `provider-vault` is vault/vault-k8s-auth: native managed resources,
# NO state at all, and `adoption` to take over what the Workspace created.
#
# Why it is a switch and not a swap: during a migration the same Vault objects
# have two owners, and the old side may not run `tofu destroy` while the new
# one holds them. Per cluster, one at a time (crossplane-configurations#482).
_viNativeAuth = l.nativeVaultAuth(_spec)

# provider-vault carries address, credentials and skip_tls_verify on the
# ClusterProviderConfig, so the three OpenTofu-only fields below fall away.
_viVaultPcRef = _viSpec?.vaultProviderConfigRef or "vault"

# The reviewer Secret must sit in the XR's OWN namespace for the native path -
# provider-vault takes the JWT as a local secret reference, and reading one from
# another namespace would let any namespace that may create this XR aim Vault at
# a token it cannot read. That is already the case here: the reviewer Secret is
# created in _namespace, which is where this child lands.
_viBackendConfig = lambda -> {str:} {
    {secretName = _viEffReviewerSecret} if _viNativeAuth else {secretName = _viEffReviewerSecret, secretNamespace = _namespace}
}

# Further auths beside cert-manager's -- external-secrets is the reason this
# exists: it needs its own mount and role, bound to its own ServiceAccount, with
# its own policies. Reusing cert-manager's would hand a secrets reader the right
# to issue certificates. The same entry on the issuer's Vault or on another one.
_viAuthEntry = lambda a: {str:} -> {str:} {
    _tp = (a?.tokenPolicies or []) + ([l.ownKvPolicyName(_shared?.clusterName or "", a)] if a?.ownKvMount else [])
    {
        name = a?.name or "extra"
        boundServiceAccountNames = a?.boundServiceAccountNames or ["default"]
        boundServiceAccountNamespaces = a?.boundServiceAccountNamespaces or ["default"]
        if _tp:
            tokenPolicies = _tp
        if a?.policies:
            policies = a.policies
        if _viReviewerAvailable:
            backendConfig = _viBackendConfig()
    }
}

_vaultK8sAuthXR = {
    apiVersion = l.vaultAuthApiVersion(_spec)
    kind = "VaultK8sAuth"
    metadata = {name = _vaultAuthKey, namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = _vaultAuthKey}}
    spec = {
        if _shared?.clusterName:
            clusterName = _shared.clusterName
        vaultAddr = _viSpec?.vaultAddr or ""
        if _viSpec?.kubernetesHost:
            kubernetesHost = _viSpec.kubernetesHost
        if _viNativeAuth:
            providerConfigRef = {name = _viVaultPcRef, kind = "ClusterProviderConfig"}
            if _viSpec?.adoption:
                adoption = _viSpec.adoption
        else:
            skipTlsVerify = _viSpec.skipTlsVerify if "skipTlsVerify" in _viSpec else True
            vaultTokenSecret = _viSpec?.approleSecret or "vault-approle"
            providerConfigName = _viSpec?.opentofuProviderConfigRef or "in-cluster"
            providerConfigKind = "ClusterProviderConfig"
        k8sAuths = [{
            name = _viAuthName
            tokenPolicies = _viSpec?.tokenPolicies or ["pki-issue"]
            boundServiceAccountNames = ["cert-manager"]
            boundServiceAccountNamespaces = [_viCmNs]
            # Config the mount only once a reviewer secret exists (auto or
            # explicit); until then the Workspace just creates the mount+role and
            # adds the backend_config on a later reconcile.
            if _viReviewerAvailable:
                backendConfig = _viBackendConfig()
        }] + [_viAuthEntry(a) for a in l.localAuths(_spec)]
    }
}

# An additionalAuth on ANOTHER Vault (a different vaultProviderConfigRef) gets a
# VaultK8sAuth of its own, one per provider config -- see l.foreignAuths. Same
# cluster, same reviewer: only the Vault differs.
_viForeign = l.foreignAuths(_spec)
_foreignVaultAuthXRs = [{
    apiVersion = l.vaultAuthApiVersion(_spec)
    kind = "VaultK8sAuth"
    metadata = {name = l.foreignVaultAuthKey(_name, pc), namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = l.foreignVaultAuthKey(_name, pc)}}
    spec = {
        if _shared?.clusterName:
            clusterName = _shared.clusterName
        vaultAddr = auths[0].vaultAddr
        if _viSpec?.kubernetesHost:
            kubernetesHost = _viSpec.kubernetesHost
        providerConfigRef = {name = pc, kind = "ClusterProviderConfig"}
        k8sAuths = [_viAuthEntry(a) for a in auths]
    }
} for pc, auths in _viForeign]

# The cluster's own KV mount + its read policy, for every auth that asks.
_viOwnKv = [r for a in (_viSpec?.additionalAuths or []) if a?.ownKvMount for r in l.ownKvResources(_name, _namespace, _shared?.clusterName or "", l.ownKvProviderConfig(a, _viVaultPcRef), a)]
_viOwnKvKeys = [r.metadata.name for r in _viOwnKv]
_authProblems = l.authProblems(_spec, _shared?.clusterName or "") if _vaultIssuerEnabled else []
assert len(_authProblems) == 0, "vaultIssuer.additionalAuths — " + "; ".join(_authProblems)

_vaultPkiSecretXR = {
    apiVersion = "config.stuttgart-things.com/v1alpha1"
    kind = "VaultPkiSecret"
    metadata = {name = _vaultPkiKey, namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = _vaultPkiKey}}
    spec = {
        providerConfigRef = _viTargetRef
        providerConfigKind = "ClusterProviderConfig"
        namespace = _viCmNs
        caSecretName = _viCaSecret
        caBundleSecretRef = {name = _viSpec?.caSourceSecret or "vault-pki-source-ca", namespace = _namespace}
    }
}

_issuerObj = {
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = _issuerKey, namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = _issuerKey}}
    spec = {
        forProvider.manifest = {
            apiVersion = "cert-manager.io/v1"
            kind = "ClusterIssuer"
            metadata.name = _viIssuerName
            spec.vault = {
                server = _viSpec?.vaultAddr or ""
                path = "{}/sign/{}".format(_viPkiMount, _viSpec?.pkiRole or "")
                caBundleSecretRef = {name = _viCaSecret, key = "ca.crt"}
                auth.kubernetes = {
                    mountPath = "/v1/auth/{}-{}".format(_shared?.clusterName or "", _viAuthName)
                    role = _viAuthName
                    serviceAccountRef.name = "cert-manager"
                }
            }
        }
        providerConfigRef = {name = _viTargetRef, kind = "ClusterProviderConfig"}
    }
}

_tokenReqRoleObj = {
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = "{}-role".format(_tokenReqKey), namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = "{}-role".format(_tokenReqKey)}}
    spec = {
        forProvider.manifest = {
            apiVersion = "rbac.authorization.k8s.io/v1"
            kind = "Role"
            metadata = {name = "cert-manager-tokenrequest", namespace = _viCmNs}
            rules = [{apiGroups = [""], resources = ["serviceaccounts/token"], resourceNames = ["cert-manager"], verbs = ["create"]}]
        }
        providerConfigRef = {name = _viTargetRef, kind = "ClusterProviderConfig"}
    }
}

_tokenReqBindingObj = {
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = "{}-binding".format(_tokenReqKey), namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = "{}-binding".format(_tokenReqKey)}}
    spec = {
        forProvider.manifest = {
            apiVersion = "rbac.authorization.k8s.io/v1"
            kind = "RoleBinding"
            metadata = {name = "cert-manager-tokenrequest", namespace = _viCmNs}
            roleRef = {apiGroup = "rbac.authorization.k8s.io", kind = "Role", name = "cert-manager-tokenrequest"}
            subjects = [{kind = "ServiceAccount", name = "cert-manager", namespace = _viCmNs}]
        }
        providerConfigRef = {name = _viTargetRef, kind = "ClusterProviderConfig"}
    }
}

# --- cert-manager gate -------------------------------------------------
# The ClusterIssuer, the wildcard Certificate, the CA Secret and the
# TokenRequest RBAC all land on the TARGET and all need cert-manager to be there
# first. On a Flux-driven cluster that is true by the time this runs, because
# apps.cert-manager is a sibling of this branch. On an ARGOCD-driven cluster it
# is not: cert-manager arrives through an ApplicationSet that Crossplane knows
# nothing about, so a one-shot apply composes an issuer whose CRD does not exist
# yet. It converges by retry, but for minutes nobody can tell "waiting for
# ArgoCD" from "broken" — which is exactly the question that costs time during a
# build (stuttgart-things#2505).
#
# The gate observes the ENDPOINTS of cert-manager's webhook Service, not the CRD
# and not the Deployment. Not the CRD, because creating a ClusterIssuer goes
# through the validating webhook and an apply against a webhook that is not
# serving fails the same way. Not the Deployment, for two reasons: readyReplicas
# says a pod is ready but nothing about Service routing, and a bare Deployment
# manifest fails `kubeconform -strict` for want of a `spec` — which is how the
# first version of this gate broke the Configuration's verify job. Endpoints has
# no required properties, so a metadata-only Observe manifest validates.
#
# One-way via l.gateOpen: once a gated child exists, it keeps being emitted. Not
# emitting an existing child is how Crossplane deletes it, and a gate that could
# re-close would tear the issuer down every time cert-manager rolls a new pod.
_viCmObserveKey = "{}-cert-manager-observe".format(_name)
_viCmObserveObj = {
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = _viCmObserveKey, namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = _viCmObserveKey}}
    spec = {
        managementPolicies = ["Observe"]
        forProvider.manifest = {
            apiVersion = "v1"
            kind = "Endpoints"
            metadata = {name = _viCmWebhookName, namespace = _viCmNs}
        }
        providerConfigRef = {name = _viTargetRef, kind = "ClusterProviderConfig"}
    }
}
_viCmReady = l.certManagerReady(_ocds, _viCmObserveKey)

# --- auto-reviewer Objects (only when autoReviewer) ---
_viRevSAObj = {
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = "{}-reviewer-sa".format(_name), namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = "{}-reviewer-sa".format(_name)}}
    spec = {
        forProvider.manifest = {
            apiVersion = "v1"
            kind = "ServiceAccount"
            metadata = {name = "vault-auth-reviewer", namespace = "kube-system"}
        }
        providerConfigRef = {name = _viTargetRef, kind = "ClusterProviderConfig"}
    }
}
_viRevCRBObj = {
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = "{}-reviewer-crb".format(_name), namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = "{}-reviewer-crb".format(_name)}}
    spec = {
        forProvider.manifest = {
            apiVersion = "rbac.authorization.k8s.io/v1"
            kind = "ClusterRoleBinding"
            metadata.name = "vault-auth-reviewer"
            roleRef = {apiGroup = "rbac.authorization.k8s.io", kind = "ClusterRole", name = "system:auth-delegator"}
            subjects = [{kind = "ServiceAccount", name = "vault-auth-reviewer", namespace = "kube-system"}]
        }
        providerConfigRef = {name = _viTargetRef, kind = "ClusterProviderConfig"}
    }
}
_viRevTokenObj = {
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = "{}-reviewer-token".format(_name), namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = "{}-reviewer-token".format(_name)}}
    spec = {
        forProvider.manifest = {
            apiVersion = "v1"
            kind = "Secret"
            metadata = {name = "vault-auth-reviewer-token", namespace = "kube-system", annotations = {"kubernetes.io/service-account.name" = "vault-auth-reviewer"}}
            type = "kubernetes.io/service-account-token"
        }
        providerConfigRef = {name = _viTargetRef, kind = "ClusterProviderConfig"}
    }
}

# Observes the ServiceAccount, not the Secret: what an Object observes stands in
# its status. An Object that manages its target surfaces no connection details,
# hence one of its own.
_viRevReadObj = {
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = _viReviewerReadKey, namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = _viReviewerReadKey}}
    spec = {
        managementPolicies = ["Observe"]
        forProvider.manifest = {
            apiVersion = "v1"
            kind = "ServiceAccount"
            metadata = {name = "vault-auth-reviewer", namespace = "kube-system"}
        }
        writeConnectionSecretToRef.name = _viReviewerMgmtSecret
        connectionDetails = [{
            apiVersion = "v1"
            kind = "Secret"
            name = "vault-auth-reviewer-token"
            namespace = "kube-system"
            fieldPath = d.path
            toConnectionSecretKey = d.key
        } for d in [{path = "data.token", key = "token"}, {path = "data[ca.crt]", key = "ca.crt"}]]
        providerConfigRef = {name = _viTargetRef, kind = "ClusterProviderConfig"}
    }
}

# Unchanged from what the cluster has, until l.reviewerPlan lets it go.
_viRevOldObj = {
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = _viReviewerOldKey, namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = _viReviewerOldKey}}
    spec = {
        forProvider.manifest = _ocds[_viReviewerOldKey].Resource.spec.forProvider.manifest if _viReviewerOldKey in _ocds else {}
        providerConfigRef = {name = "in-cluster", kind = "ClusterProviderConfig"}
    }
}
_viReviewerObjects = ([_viRevSAObj, _viRevCRBObj, _viRevTokenObj, _viRevReadObj] + ([_viRevOldObj] if _viReviewer.keepOld else [])) if _viAutoReviewer else []

# --- Wildcard certificate for the cluster domain (opt-in) ---
# The last hand-made object of the Gateway path: cert-manager issues
# `*.{domain}` through the ClusterIssuer above into the Secret a Gateway
# listener names in certificateRefs. Nothing else composed it, so it survived
# no teardown and was reconciled by nothing.
#
# The domain comes from the ipReservation child, not the XR — the same value
# the cilium substitutions read, so the certificate and the listener hostname
# cannot disagree. Gated on it being discovered: a Certificate whose only
# dnsName is "*." is rejected, and one that never issues is worse than one that
# was never composed.
_viCertSpec = (_viSpec?.wildcardCertificate or {})
_viCertDomain = _discovered.ipReservation.domain
_viCertEnabled = l.wildcardCertEnabled(_spec, _viCertDomain)
_viCertSecret = _viCertSpec?.secretName or "wildcard-tls"
_viCertNs = _viCertSpec?.namespace or "default"
_viCertKey = "{}-wildcard-cert".format(_name)

_viCertObj = {
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = _viCertKey, namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = _viCertKey}}
    spec = {
        forProvider.manifest = {
            apiVersion = "cert-manager.io/v1"
            kind = "Certificate"
            metadata = {name = _viCertSecret, namespace = _viCertNs}
            spec = {
                secretName = _viCertSecret
                commonName = "*.{}".format(_viCertDomain)
                dnsNames = ["*.{}".format(_viCertDomain)]
                # 90 days, renewed at 15 — well inside the PKI role's one-year
                # max_ttl, and short enough that a broken renewal surfaces while
                # the current certificate is still valid.
                duration = "2160h"
                renewBefore = "360h"
                issuerRef = {name = _viIssuerName, kind = "ClusterIssuer", group = "cert-manager.io"}
            }
        }
        providerConfigRef = {name = _viTargetRef, kind = "ClusterProviderConfig"}
    }
}

# --- ServiceAccounts an additionalAuth binds (opt-in per auth) ---
# Vault binds a ServiceAccount by name and creates nothing; on homerun2-test1
# `external-secrets/eso` came from hand-written Terraform, so an XR-built
# cluster got a role bound to an identity that did not exist. The namespace is
# adopted rather than owned ([Observe, Create]): external-secrets usually
# arrives with its Argo CD app, and creating it only when it is missing is what
# keeps the ServiceAccount from erroring in a retry loop until the app shows up.
_viSAPairs = l.boundServiceAccounts(_spec)
_viSANsObjs = [{
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = "{}-auth-ns-{}".format(_name, _ns), namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = "{}-auth-ns-{}".format(_name, _ns)}}
    spec = {
        managementPolicies = ["Observe", "Create"]
        forProvider.manifest = {
            apiVersion = "v1"
            kind = "Namespace"
            metadata.name = _ns
        }
        providerConfigRef = {name = _viTargetRef, kind = "ClusterProviderConfig"}
    }
} for _ns in l.boundServiceAccountNamespaces(_spec)]

_viSAObjs = [{
    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
    kind = "Object"
    metadata = {name = "{}-auth-sa-{}-{}".format(_name, p.namespace, p.name), namespace = _namespace, annotations = {"krm.kcl.dev/composition-resource-name" = "{}-auth-sa-{}-{}".format(_name, p.namespace, p.name)}}
    spec = {
        forProvider.manifest = {
            apiVersion = "v1"
            kind = "ServiceAccount"
            metadata = {name = p.name, namespace = p.namespace}
        }
        providerConfigRef = {name = _viTargetRef, kind = "ClusterProviderConfig"}
    }
} for p in _viSAPairs]

# UNGATED: the Vault side and the reviewer chain. VaultK8sAuth drives Vault
# through OpenTofu and the reviewer SA/token live in kube-system — none of it
# touches cert-manager, and all of it is the slow half. Holding it back would
# serialise two independent waits for no reason.
_viUngated = [_vaultK8sAuthXR, _viCmObserveObj] + _foreignVaultAuthXRs + _viOwnKv + _viReviewerObjects + _viSANsObjs + _viSAObjs

# GATED on cert-manager: everything that lands in its namespace or needs its
# CRDs. VaultPkiSecret writes the CA Secret into _viCmNs, the TokenRequest RBAC
# is a Role/RoleBinding there, and the issuer plus the wildcard Certificate need
# the CRDs and the webhook.
_viGated = [_vaultPkiSecretXR, _issuerObj, _tokenReqRoleObj, _tokenReqBindingObj] + ([_viCertObj] if _viCertEnabled else [])

_vaultIssuerChildren = (_viUngated + (_viGated if l.gateOpen(_viCmReady, _issuerKey in _ocds) else [])) if _vaultIssuerEnabled else []

# --- Child 6: the cluster's own secrets in Vault ---
# Not gated on the target at all: this Workspace talks to Vault from the
# MANAGEMENT cluster, and the entry should exist before the cluster's apps come
# looking for it. Destroying it deletes every version of the entry, which is the
# half that never happened while this was seeded by hand.
_clusterSecretsEnabled = l.clusterSecretsEnabled(_spec)
_clusterSecretsKey = "{}-cluster-secrets".format(_name)
_clusterSecretsXR = l.clusterSecretsWorkspace(_name, _namespace, _spec, _shared?.clusterName or _name) if _clusterSecretsEnabled else {}
_clusterSecretsReady = _isReady(_readStatus(_clusterSecretsKey))

_children = ([_cniXR] if _cniEnabled else []) + ([_ipReservationXR] if _ipResEnabled else []) + ([_fluxInitXR] if (_fluxEnabled and l.gateOpen(_networkReady, _fluxKey in _ocds)) else []) + ([_fluxAppsXR] if (_appsEnabled and l.gateOpen(_networkReady, _appsKey in _ocds)) else []) + ([_ciliumXR] if (_ciliumEnabled and l.gateOpen(_networkReady, _ciliumKey in _ocds)) else []) + _vaultIssuerChildren + ([_clusterSecretsXR] if _clusterSecretsEnabled else [])

_fluxStatus = _readStatus(_fluxKey)
_fluxReady = _isReady(_fluxStatus)
_appsStatus = _readStatus(_appsKey)
_appsReady = _isReady(_appsStatus)
_ciliumStatus = _readStatus(_ciliumKey)
_ciliumReady = _isReady(_ciliumStatus)
_ipResStatus = _readStatus(_ipResKey)
_ipResReady = _isReady(_ipResStatus)

# Every Vault this issuer touches, and the own-KV resources: an auth on the
# OpenBao that is not Ready is a secrets store that cannot log in.
_vaultAuthReady = _isReady(_readStatus(_vaultAuthKey)) and all pc in _viForeign {
    _isReady(_readStatus(l.foreignVaultAuthKey(_name, pc)))
} and all k in _viOwnKvKeys {
    _isReady(_readStatus(k))
}
_vaultPkiReady = _isReady(_readStatus(_vaultPkiKey))
_issuerReady = _isReady(_readStatus(_issuerKey))
_vaultIssuerReady = _vaultAuthReady and _vaultPkiReady and _issuerReady

# clusterType is discovered by the FluxInit child from the RemoteCluster; lifting
# it into shared status keeps later components from re-observing it.
_clusterType = _fluxStatus?.clusterType or ""

_enabledReady = ([_cniReady] if _cniEnabled else []) + ([_ipResReady] if _ipResEnabled else []) + ([_fluxReady] if _fluxEnabled else []) + ([_appsReady] if _appsEnabled else []) + ([_ciliumReady] if _ciliumEnabled else []) + ([_vaultIssuerReady] if _vaultIssuerEnabled else []) + ([_clusterSecretsReady] if _clusterSecretsEnabled else [])
_readyComponents = len([r for r in _enabledReady if r])

# Components held back this reconcile, waiting on a value this same Composition
# still has to produce (see l.pendingSubstitutions). Computed once: the status
# publishes it as both a list and a count, and a condition below reports it —
# three readers of one truth, which must not drift apart.
_pending = l.pendingSubstitutions(_spec, _discovered)

_xrStatus = _oxr | {
    status = {
        shared = _shared | ({clusterType = _clusterType} if _clusterType else {})
        components = {
            cni = {
                enabled = _cniEnabled
                ready = _cniReady
                provider = _cniStatus?.provider or ""
                version = _cniStatus?.version or ""
            }
            fluxInit = {
                enabled = _fluxEnabled
                ready = _fluxReady
                operatorReady = _fluxStatus?.operatorReady or False
                instanceReady = _fluxStatus?.instanceReady or False
                sourcesReady = _fluxStatus?.sourcesReady or False
                sourceCount = _fluxStatus?.sourceCount or 0
            }
            fluxApps = {
                enabled = _appsEnabled
                ready = _appsReady
                appCount = _appsStatus?.appCount or 0
                readyCount = _appsStatus?.readyCount or 0
                # Components held back this reconcile, waiting on a value this
                # same Composition still has to produce (see
                # l.pendingSubstitutions). They are absent from appCount, so
                # without this line an app enabled on the XR would just not
                # appear anywhere — indistinguishable from being ignored.
                # Expected to empty out on its own; one that stays put names the
                # variable and the component that wants it.
                pendingSubstitutions = _pending
                # The same thing as a scalar, purely so a printer column can
                # show it: `jsonPath` cannot count a list, and the count is
                # what belongs in `kubectl get platform`. The list stays for
                # the WHAT, this is the WHETHER.
                pendingCount = len(_pending)
            }
            ipReservation = {
                enabled = _ipResEnabled
                ready = _ipResReady
                ipAddresses = _ipResStatus?.ipAddresses or []
                networkKey = _ipResStatus?.networkKey or ""
                # fqdn/zone verbatim from the child; domain is the wildcard
                # reduced to the usable name (see l.clusterDomain). Kept side by
                # side so a wrong domain can be traced to what clusterbook
                # actually returned rather than guessed at.
                fqdn = _ipResStatus?.fqdn or ""
                zone = _discovered.ipReservation.zone
                domain = _discovered.ipReservation.domain
            }
            cilium = {
                enabled = _ciliumEnabled
                ready = _ciliumReady
                # The Gateway's name, published so nothing has to be told it.
                # Set here rather than defaulted by the artifact — see the note
                # above _gatewayName. Present even when the cilium INSTALL child
                # is disabled (the usual case on rke2, where the CNI comes from
                # the AnsibleRun and only the config app runs): the name belongs
                # to the cluster, not to that child.
                gatewayName = _gatewayName
                loadBalancerReady = _ciliumStatus?.loadBalancerReady or False
                gatewayReady = _ciliumStatus?.gatewayReady or False
                networkKey = _ciliumStatus?.networkKey or ""
            }
            vaultIssuer = {
                enabled = _vaultIssuerEnabled
                ready = _vaultIssuerReady
                authReady = _vaultAuthReady
                caReady = _vaultPkiReady
                issuerReady = _issuerReady
                # The single field that answers "is it broken or is it waiting?".
                # Without it a gated branch and a failed one look identical from
                # the outside: not-ready, no issuer, no CA. On an ArgoCD-driven
                # cluster the wait is normal and can last minutes.
                certManagerReady = _viCmReady
                waitingForCertManager = _vaultIssuerEnabled and not _viCmReady and _issuerKey not in _ocds
                # What Vault actually created, keyed by auth name. This is what
                # lets external-secrets discover its own cluster's mount instead
                # of being told the name by hand — the gap that kept it out of
                # the catalog with substitutionSources.
                auths = _discovered.vaultIssuer.auths
                # Bound ServiceAccounts this Platform creates on the target, as
                # "<namespace>/<name>". Empty is the normal state — only an auth
                # that opts in gets one, and an auth that binds a chart's own
                # ServiceAccount must not.
                serviceAccounts = ["{}/{}".format(p.namespace, p.name) for p in _viSAPairs]
            }
            clusterSecrets = {
                enabled = _clusterSecretsEnabled
                ready = _clusterSecretsReady
                # WHERE, so an ExternalSecret that reads nothing can be checked
                # against what was actually written rather than against what the
                # annotation claims.
                mount = (_spec?.clusterSecrets or {})?.mount or "observability"
                entry = l.clusterSecretsEntry(_spec, _shared?.clusterName or _name) if _clusterSecretsEnabled else ""
            }
        }
        componentCount = len(_enabledReady)
        readyComponents = _readyComponents
        # Vacuously true with nothing enabled — matches what function-auto-ready
        # reports on the Ready condition when there is nothing to wait for.
        ready = _readyComponents == len(_enabledReady)
    }
}

# A held-back component is absent from appCount, so `ready` and `readyCount`
# stay green while something the XR asked for is missing. The status list said
# so already, but nobody reads a status field on a green object — hence a
# condition, which tooling and `kubectl describe` surface without being asked
# (crossplane-configurations#284).
#
# `ready` is deliberately NOT touched. It means "what is there works", and the
# deferral exists so a transient wait does not paint everything red. This
# condition means "not everything is there yet" — a different statement, and
# both are true at once.
_pendingCondition = {
    apiVersion = "meta.krm.kcl.dev/v1alpha1"
    kind = "Conditions"
    conditions = [{
        # Composite, not CompositeAndClaim: v2 XRDs are namespaced and have no
        # claim to propagate to.
        target = "Composite"
        # force = False would leave an existing condition of this type alone;
        # the whole point is that it tracks the current reconcile.
        force = True
        condition = {
            type = "PendingSubstitutions"
            status = "True" if _pending else "False"
            reason = "AwaitingDiscovery" if _pending else "AllSupplied"
            # Names variable AND component, so the message alone is actionable.
            message = "; ".join(_pending) if _pending else "no components are waiting on a discovered value"
        }
    }]
}

items = _children + [_xrStatus, _pendingCondition]

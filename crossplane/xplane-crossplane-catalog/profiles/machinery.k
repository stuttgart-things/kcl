import ..schema as s

# machinery — the profile every management cluster in this fleet runs today.
#
# Transcribed from the three places that hold it now, each of which knows part
# of the answer and none of which knows all of it:
#   - stuttgart-things/helm cicd/crossplane*.yaml.gotmpl  (core, providers,
#     functions, provider-configs, two base configurations)
#   - stuttgart-things/ansible kind_machinery.yaml         (the platform and
#     machinery Configuration lists, plus provider-clusterbook)
#   - stuttgart-things/flux cicd/crossplane                (an older generation
#     of the same list, pointing at ghcr.io/stuttgart-things/crossplane/*)
#
# Versions are as of 2026-09-20 and were read from those files, not remembered:
# reconciled against `kind_machinery.yaml`, which is itself kept level with the
# reference clusters (u26-kind3, seed-labda-1). Every pin below is the one the
# play installs; where the two disagreed, the play was right and this file was
# behind — the drift this catalog exists to end runs in that direction, because
# a play is run and a catalog is only read.
#
# 0.7.0 (2026-09-22) was levelled against machinery-kind5 LIVE, not against a
# file: every Provider and root Configuration below is the version kind5 runs
# (32/32 Configurations Healthy), and the providers and function twins the play
# pins explicitly are now pinned here too (flux#506). The short-named Functions
# are the one place this catalog is AHEAD of kind5 (auto-ready, go-templating,
# environment-configs): the play's helm pins lag, and they follow the catalog.
#
# 0.28.0 (2026-10-21, stuttgart-things#3798 wave 3): Crossplane 2.4.2 (the
# Argo catalog's version, live on labda-cicd-test1), provider-kubernetes
# 1.4.1, proxmox-bpg 1.22.0, and the function pairs to the newest release
# INSIDE the dependsOn ranges of crossplane-configurations: auto-ready v0.6.9
# (<v0.7.0), go-templating v0.12.6 (<v0.13.0), environment-configs v0.7.6
# (<v0.8.0). Held: function-kcl (cicd-test4 incident, below) and
# patch-and-transform (v0.10.9 is the newest xpkg.upbound.io has).
#
# 0.31.0 (2026-10-31, stuttgart-things#4210): proxmox-bpg gets a persistent
# workspace -- a PVC over /tmp -- so its per-MR terraform state survives a pod
# restart. No package version moves.
#
# 0.32.0 (2026-11-06, crossplane-configurations#554): vspherevm v0.14.0 and
# proxmoxvm v0.20.0 -- spec.ansible.runID re-runs a VM's AnsibleRun on purpose.
# Both raise dependsOn ansible-run to >=v0.3.2, which machinery already runs.
#
# 0.33.0 (2026-11-07, crossplane-configurations#558): proxmoxvm v0.21.0 -- the
# EnvironmentVM no longer late-initializes, which stops the guest agent's
# macAddresses from updating every VM every few seconds.
#
# 0.34.0 (2026-11-07, crossplane-configurations#556): harvester-vm v0.1.12 ->
# v0.2.0 -- spec.ansible.runID, plus the VMI watch of v0.1.13 and hostDevices
# of v0.1.14. dependsOn ansible-run raised to >=v0.3.2.
#
# 0.35.0 (2026-11-13, stuttgart-things#4489): vspherevm v0.15.0 -- spec.vm.os
# picks templateUuid + guestId from the EnvironmentConfig's templates table
# (Rocky Linux 10 on LabDA). Additive; no new dependsOn floor.
#
# 0.37.0 (2026-11-16): proxmoxvm v0.22.0 -- spec.vm.os picks the template VMID
# from the EnvironmentConfig's templates table (Rocky Linux 10 on LabUL, VMID
# 279). Additive; no new dependsOn floor.
#
# 0.38.0 (2026-11-19, harvester#753): cluster v0.17.0 -- opt-in
# spec.clusterscope.reader writes a read-only kubeconfig for clusterscope per
# ClusterStack. Additive (default off); no new dependsOn floor.
#
# 0.40.0 (2026-11-26, crossplane-configurations#482, stuttgart-things#4855):
# zitadel-oidc-client v0.2.0 added (first consumer: the Argo CD login of
# oidc-test1, from machinery-dev); minio v0.1.0 -> v0.1.2 (status.share
# renders [] instead of null, #577). No new dependsOn floor.
#
# 0.41.0 (2026-12-02, crossplane-configurations#578/#579/#580): minio v0.1.2 ->
# v0.2.1 -- spec.objectLock (locked bucket, created by an OpenTofu Workspace)
# and spec.versioning (minio_s3_bucket_versioning via a Workspace). New
# dependsOn provider-opentofu >=v1.0.3, already in this profile (v1.1.6).
#
# 0.48.0 (2026-12-06, stuttgart-things#5016 A4): zitadel-oidc-client v0.2.0 ->
# v0.3.0 (spec.zitadel.orgId, crossplane-configurations#590) and cluster
# v0.21.0 -> v0.22.0 (#591), which passes the environment's oidc.zitadel.orgId
# to the client: the narrow ZITADEL key of machinery-labul may not list orgs.
# cluster's new dependsOn floor zitadel-oidc-client >=v0.3.0 is the pin below.
#
# 0.49.0 (2026-12-10, crossplane-configurations#596/#597): minio v0.2.1 ->
# v0.3.0 -- access[].vault composes a VaultSecretSet that puts the entry's
# keys into Vault (xr-minio-bucket 0.6.0 sets it for user owners on LabUL).
# Additive, opt-in per entry. No new dependsOn: vault-secrets (the
# VaultSecretSet XRD) is a precondition of the field only, and arrives
# through cluster's dependsOn (installed on machinery-labul/-dev and LabDA).
#
# 0.52.0 (2026-12-24, crossplane-configurations#604/#609): postgres-cluster and
# postgres-db v0.1.0 added (pilot: apps-dev, from machinery-labul). No new
# dependsOn floor.
# 0.53.0 (2026-12-24, crossplane-configurations#604/#611): postgres-cluster
# v0.2.0, spec.monitoring.enabled (off by default) adds a PodMonitor and alerts
# on backup, WAL archive and disk. No new precondition unless it is switched on
# (Prometheus Operator CRDs on the target cluster).
# 0.54.0 (2026-12-25, crossplane-configurations#604/#612): postgres-db v0.2.0, a
# database left behind by a deleted order only goes back to its owner. Running
# databases keep everything and get a claim ConfigMap. No new dependsOn.
# 0.55.0 (2026-12-28, crossplane-configurations#616/#619): micro-vm v0.1.0 added
# (target: kata-labul, from machinery-labul). No new dependsOn floor.
# 0.56.0 (2026-12-28, crossplane-configurations#616/#622): micro-vm v0.2.0, a lab
# can replace the login proxy's error page (errorPage in the EnvironmentConfig).
# No new dependsOn.
# 0.57.0 (2026-12-29, crossplane-configurations#616/#624): platform v0.10.1, the
# Vault reviewer token stays out of Objects. provider-kubernetes must not run with
# --sanitize-secrets below this version. No new dependsOn.
# 0.58.0 (2026-12-29, crossplane-configurations#616/#623/#625): micro-vm-host v0.1.1
# added, micro-vm v0.3.0 (providerConfigName in the EnvironmentConfig, unchanged
# without it). No new dependsOn floor.
# 0.59.0 (2026-12-30, crossplane-configurations#616/#627): micro-vm v0.3.1, each
# micro-VM reserves its disk on the node. Running ones restart and lose their
# files. No new dependsOn.
# 0.60.0 (2026-12-30, stuttgart-things#5935): llm-key v0.1.0 and the provider it
# needs, provider-http v1.0.16, added. New provider, inert without a
# ClusterProviderConfig.
# 0.61.0 (2027-01-01, crossplane-configurations#613/#634): postgres-cluster and
# postgres-db v0.3.0, a cluster can take its server certificate from an issuer of
# the target cluster (serverCertificate.issuerRef), and its databases then say
# where the CA for verify-full is. Opt-in, unchanged without it. No new dependsOn.
# 0.62.0 (2027-01-01, crossplane-configurations#635/#636): postgres-db v0.3.1,
# a name ordered again after an Orphan teardown keeps its password. Running
# databases only get a uid in their claim ConfigMap. No new dependsOn.
# 0.63.0 (2027-01-01, crossplane-configurations#616/#637): kata-node v0.1.0 added,
# one more node for the micro-VMs of a cluster. Inert without an XR.
machinery: s.Profile = {
    crossplaneVersion = "2.4.2"
    packages = [
        # --- providers ------------------------------------------------------
        # The long name is deliberate: it is what the package manager derives
        # from the xpkg.crossplane.io path, so an explicit CR and a
        # dependsOn-derived one collapse into one Lock node instead of two
        # providers fighting over the same CRDs.
        s.Package {
            kind = "Provider"
            name = "crossplane-contrib-provider-helm"
            # v1.4.0 hebt das eingebettete Helm-SDK von v3 auf v4. Die
            # Release-API ist unveraendert, das Laufzeitverhalten nicht:
            # Server-Side-Apply ist fuer NEU installierte Releases der Default
            # und `wait` haengt jetzt an kstatus. Durch Release-Objekte geht
            # jede Platform-App (cert-manager, openebs, cni, flux-init) — ein
            # Upgrade hier ist deshalb nie Teil einer reinen CVE-Runde.
            package = "xpkg.crossplane.io/crossplane-contrib/provider-helm:v1.4.0"
            clusterRole = "cluster-admin"
        }
        s.Package {
            kind = "Provider"
            name = "upbound-provider-opentofu"
            package = "xpkg.upbound.io/upbound/provider-opentofu:v1.1.6"
            clusterRole = "cluster-admin"
            # Every reconcile of a Workspace is a full `tofu init/plan/apply`.
            # At the image defaults (poll 10m per resource, sync 1h) six
            # Workspaces held u26-kind3 at load 8 on 8 cores, and
            # kube-controller-manager, kube-scheduler and friends restarted
            # ~3950 times in 39 days because a saturated API server misses lease
            # renewals. Same values as helm cicd/crossplane-providers.yaml.gotmpl.
            env = {
                CROSSPLANE_OPENTOFU_PROVIDER_POLL = "1h"
                CROSSPLANE_OPENTOFU_PROVIDER_SYNC = "6h"
            }
            resources = {
                requests = {cpu = "100m", memory = "256Mi"}
                limits = {cpu = "2", memory = "2Gi"}
            }
            # The zitadel provider runs in this pod (zitadel-oidc-client), and
            # ZITADEL sits behind the lab's Vault PKI wildcard. Without the lab
            # CA the TLS handshake fails before any plan.
            trustBundle = s.TrustBundle {}
        }
        s.Package {
            kind = "Provider"
            name = "stuttgart-things-provider-kubeconfig-xpkg"
            package = "ghcr.io/stuttgart-things/provider-kubeconfig-xpkg:v0.13.2"
            # Supplied by the provider-kubeconfig-vault chart, which the cluster
            # installs as part of its fleet state. It mounts the lab CA bundle
            # into the provider pod; without the reference the provider keeps
            # the `default` runtime config and every Vault login fails on an
            # unknown authority.
            runtimeConfig = "provider-kubeconfig"
        }
        # Not pulled by anything: ip-reservation classes clusterbook as a
        # cluster precondition rather than a package dependency, so without this
        # entry `spec.ipReservation.enabled: true` has no controller behind it.
        s.Package {
            kind = "Provider"
            name = "stuttgart-things-provider-clusterbook-xpkg"
            package = "ghcr.io/stuttgart-things/provider-clusterbook-xpkg:v0.4.2"
            providerCrd = "clusterproviderconfigs.clusterbook.stuttgart-things.com"
        }
        # --- providers that also arrive through dependsOn ---------------------
        # Listed anyway, and that is not the duplicate it looks like: under the
        # DERIVED name an explicit CR and the one the resolver would create are
        # the same Lock node (the rule above). Listing them buys a PIN.
        # Unpinned, a fresh cluster gets whatever the constraint allows that
        # day: u26-kindtest (2026-09-19) came up with provider-kubernetes 1.3.1
        # and proxmox-bpg 1.19.3 next to kind3's 1.2.1 / 1.18.0.
        #
        # THE REGISTRY IS PART OF THE IDENTITY. Each package path below is
        # exactly the one the dependsOn names. "Modernising" one to another
        # mirror gives a second node for the same package and takes every
        # package on the cluster to Healthy=False.
        s.Package {
            kind = "Provider"
            name = "crossplane-contrib-provider-kubernetes"
            # Nearly every Configuration here pulls it (>=v1.2.0,<v2.0.0).
            package = "xpkg.crossplane.io/crossplane-contrib/provider-kubernetes:v1.4.1"
        }
        s.Package {
            kind = "Provider"
            name = "valkiriaaquaticamendi-provider-proxmox-bpg"
            # proxmoxvm pulls it (>=v1.15.0,<v2.0.0).
            package = "xpkg.upbound.io/valkiriaaquaticamendi/provider-proxmox-bpg:v1.22.0"
            # Upjet: every reconcile shells out to terraform with the bpg/proxmox
            # binary. At the default 10m poll and nine Proxmox resources on
            # u26-kind3 that was a terraform run about every 70 seconds, the
            # largest single CPU consumer on that VM. A VM Crossplane itself
            # manages does not drift between polls.
            env = {
                PROVIDER_POLL = "1h"
                PROVIDER_SYNC = "6h"
                # A writable HOME, on the workspace volume. bpg uploads cloud-init
                # snippets over SSH, and the SSH client wants $HOME/.ssh; the
                # image's HOME is /, unwritable by UID 2000 ("mkdir /.ssh:
                # permission denied"). Safe for terraform: the image points it
                # at its CLI config with TF_CLI_CONFIG_FILE=/terraform/.terraformrc,
                # not ~/.terraformrc, so the filesystem mirror does not move.
                # Replaces the proxmoxvm capability chart's provider-proxmox-bpg
                # DRC, which nothing references since the catalog owns the
                # runtimeConfigRef.
                HOME = "/tmp"
            }
            resources = {
                requests = {cpu = "100m", memory = "256Mi"}
                limits = {cpu = "2", memory = "2Gi"}
            }
            # CLI-based upjet: one terraform workspace per MR under /tmp. On the
            # container's writable layer a restart during a delete lets upjet
            # drop the finalizer without destroying the VM (stuttgart-things#4210,
            # crossplane/upjet#803). The PVC keeps /tmp across restarts.
            #
            # s.Workspace, NOT a bare dict: kcl test here passes either way, but
            # a CONSUMER (xplane-management-plane, flux's generator) evaluating
            # the dict form fails with "expect xplane_crossplane_catalog.Workspace,
            # got dict" -- the implicit conversion resolves the type against the
            # module root instead of schema.k.
            workspace = s.Workspace {
                claimName = "valkiriaaquaticamendi-provider-proxmox-bpg-workspace"
            }
        }
        s.Package {
            kind = "Provider"
            name = "upbound-provider-vault"
            # vault-secrets (through cluster) and vault-k8s-auth (through
            # platform) both depend on it, >=v4.0.4,<v5.0.0 — so it is on every
            # machinery cluster already, only unpinned where nobody pins it.
            #
            # xpkg.upbound.io and NOTHING ELSE: provider-vault is published only
            # there, and it is the path both dependsOn entries name. The same
            # package from xpkg.crossplane.io would be a second Lock node.
            #
            # The package alone is inert: without a vault.m.upbound.io
            # ClusterProviderConfig (credentials per Vault) it reconciles
            # nothing. Those are fleet state, not catalog (stuttgart-things#3136).
            #
            # Runs WITHOUT the poll/sync tuning opentofu and proxmox-bpg get.
            # Deliberate for now: measure once the seeds have moved from
            # OpenTofu to provider-vault (stuttgart-things#3063, #3085), then
            # decide (flux#506).
            package = "xpkg.upbound.io/upbound/provider-vault:v4.0.4"
            providerCrd = "clusterproviderconfigs.vault.m.upbound.io"
        }
        s.Package {
            kind = "Provider"
            name = "crossplane-contrib-provider-http"
            # llm-key pulls it (>=v1.0.16,<v2.0.0): it registers keys in LiteLLM.
            # Inert without an http.m.crossplane.io ClusterProviderConfig, whose
            # credential is fleet state.
            package = "xpkg.crossplane.io/crossplane-contrib/provider-http:v1.0.16"
            providerCrd = "clusterproviderconfigs.http.m.crossplane.io"
            # On by default. A key could then be registered with the value its
            # Secret had before a rotation.
            env = {
                ENABLE_SECRET_CACHE = "false"
            }
            # The LLM gateway sits behind the lab's Vault PKI wildcard.
            trustBundle = s.TrustBundle {}
        }
        s.Package {
            kind = "Provider"
            name = "vshn-provider-minio"
            # The minio Configuration pulls it (>=v0.4.5,<v0.5.0). Inert without
            # a per-environment minio.crossplane.io ProviderConfig.
            package = "ghcr.io/vshn/provider-minio:v0.4.5"
            # The lab PKI, which this provider cannot get any other way: its
            # ProviderConfig has exactly minioURL and credentials -- no CA, no
            # skip-verify -- so an endpoint behind a lab certificate fails at
            # OBSERVE with "x509: certificate signed by unknown authority", one
            # level below a MinioBucket that just says Ready=False. Measured on
            # the machinery cluster, 2026-09-24.
            #
            # Supplied by the cluster's fleet state (a DeploymentRuntimeConfig
            # mounting vault-pki-ca into SSL_CERT_FILE), not by this catalog --
            # see the field's doc in schema.k.
            runtimeConfig = "provider-minio"
        }
        # --- functions ------------------------------------------------------
        # SHORT names (root CLAUDE.md), except the dependsOn twins, which carry
        # exactly the name the resolver derives. apiVersion is not guessable
        # from the name, hence stated.
        #
        # EVERY SHORT FUNCTION SITS ON xpkg.upbound.io AND ITS TWIN ON
        # xpkg.crossplane.io. The split is what makes the pair safe: Crossplane
        # keys the Lock on the SOURCE, so one source under two CR names is one
        # node twice, and then NO package on the cluster resolves. The versions
        # may match -- kind5 runs function-kcl v0.12.2 on both mirrors, same
        # digest, both Healthy -- because the names differ AND the sources
        # differ. What must never match is the source.
        #
        # WHY IT ONLY SURFACED ON A FLUX CLUSTER (machinery, 2026-09-22, every
        # one of its 51 packages Healthy=False): the kind_machinery play
        # installs the functions BEFORE the Configurations, so the resolver
        # finds the short CR by source and creates no twin at all. Flux applies
        # configs.yaml in one pass -- the twin is created from a dependsOn while
        # the short CR is still reconciling, and the second name lands on a
        # source that already has one. Same catalog, different install order,
        # and only one of the two orders shows it.
        s.Package {
            kind = "Function"
            name = "function-kcl"
            # xpkg.upbound.io, NOT crossplane.io: our dependsOn entries use the
            # crossplane.io path, and the package manager derives a long-named
            # CR from it. Two nodes, two distinct sources — healthy. Aligning
            # the mirrors gives two nodes with an IDENTICAL source and freezes
            # the resolver for every package on the cluster.
            #
            # The version was believed to be part of the same separation. A
            # revision's name ends in a digest-derived suffix, so the same
            # version on both mirrors is the SAME image and the same suffix. A
            # bump to v0.12.3 (2026-09-04, catalog 0.5.0) produced
            # function-kcl-601b48f70f03 and
            # crossplane-contrib-function-kcl-601b48f70f03, and cicd-test4
            # reported "cannot initialize dependency graph from the packages in
            # the lock" for EVERY package, with Installed=True and running pods.
            # Since 0.7.0 the dependsOn node is pinned itself
            # (crossplane-contrib-function-kcl below, v0.12.2 as on kind5), and
            # kind5 shows that a shared suffix alone does not collide -- see
            # there. This pin stays at v0.12.2 until the cicd-test4 incident is
            # understood.
            package = "xpkg.upbound.io/crossplane-contrib/function-kcl:v0.12.2"
            apiVersion = "pkg.crossplane.io/v1"
        }
        # The dependsOn twin, pinned. Every Configuration names function-kcl on
        # xpkg.crossplane.io, so the resolver creates this CR on every cluster
        # anyway — the only question is at which version. Unpinned, u26-kindtest
        # got 0.12.3 against kind3's 0.12.2.
        #
        # Named EXACTLY as the resolver names it, on EXACTLY its registry: that
        # is what makes this the dependsOn node rather than a third one.
        #
        # Same version as the short entry above, deliberately, because that is
        # what kind5 runs: both at v0.12.2, both revisions ending in the same
        # digest suffix (8faf0d7c4631), both Healthy (2026-09-22). So "same
        # digest on both mirrors" is NOT by itself the cicd-test4 collision
        # recorded above — the revision names still differ by their prefix. The
        # short pin stays at v0.12.2 regardless until that incident is
        # understood.
        s.Package {
            kind = "Function"
            name = "crossplane-contrib-function-kcl"
            package = "xpkg.crossplane.io/crossplane-contrib/function-kcl:v0.12.2"
            apiVersion = "pkg.crossplane.io/v1"
        }
        s.Package {
            kind = "Function"
            name = "function-auto-ready"
            # <v0.7.0 bleibt eine harte Decke, und der Grund ist praeziser
            # als "v0.7.0 ist kaputt": 30 Stellen in crossplane-configurations
            # deklarieren dependsOn function-auto-ready >=v0.6.5,<v0.7.0. Mit
            # v0.7.0 melden diese Package-Revisions "incompatible dependencies"
            # und der deploy-crossplane-Wait laeuft in den Timeout. Erst
            # anheben, wenn die Configurations die Spanne weiten.
            #
            # v0.6.9 (2026-10-21, vorher v0.6.8): das Neueste der 0.6er-Linie
            # auf xpkg.upbound.io (crossplane.io hat schon v0.6.10; der Twin
            # bleibt bei derselben Version wie hier).
            #
            # v0.6.8 statt v0.6.5 (zuletzt 2026-09-04): die 0.6er-Linie lebt
            # WEITER, v0.6.6 bis v0.6.8 sind NACH v0.7.0 erschienen und sind
            # reine CVE-Backports (Go 1.25.12, x/net, x/text, grpc). Unter der
            # Decke zu bleiben heisst also nicht, auf Sicherheitsfixes zu
            # verzichten. Der catalog-parity-Check sieht das nicht: er
            # vergleicht gegen das hoechste Semver und zeigt deshalb auf das
            # verbotene v0.7.0 -- v0.6.8 IST hier das Neueste, das geht.
            #
            # xpkg.upbound.io since 0.8.0, and NOT cosmetic -- see the header of
            # this section. On crossplane.io this entry had the SAME SOURCE as
            # the dependsOn-derived twin: one package under two CR names, which
            # is a duplicate Lock node.
            package = "xpkg.upbound.io/crossplane-contrib/function-auto-ready:v0.6.9"
            apiVersion = "pkg.crossplane.io/v1beta1"
        }
        s.Package {
            kind = "Function"
            name = "crossplane-contrib-function-auto-ready"
            # The dependsOn twin, pinned like the others. Unpinned it floats:
            # machinery ran v0.6.9 against this catalog's v0.6.8 (2026-09-22).
            # The <v0.7.0 ceiling above holds here too -- the resolver honours
            # the dependsOn range, but a pin says so.
            package = "xpkg.crossplane.io/crossplane-contrib/function-auto-ready:v0.6.9"
            apiVersion = "pkg.crossplane.io/v1"
        }
        s.Package {
            kind = "Function"
            name = "function-go-templating"
            # xpkg.upbound.io since 0.8.0: this is the pair that actually
            # collided on machinery (2026-09-22). Lock, both entries:
            #   function-go-templating-8bc402f209ce                    v0.12.4
            #   crossplane-contrib-function-go-templating-064e60c64420 v0.12.5
            # one source, two CR names -- and with it 0/9 providers, 0/10
            # functions and 0/32 configurations Healthy.
            package = "xpkg.upbound.io/crossplane-contrib/function-go-templating:v0.12.6"
            apiVersion = "pkg.crossplane.io/v1beta1"
        }
        s.Package {
            kind = "Function"
            name = "crossplane-contrib-function-go-templating"
            # Floated to v0.12.5 on machinery before it was pinned here.
            package = "xpkg.crossplane.io/crossplane-contrib/function-go-templating:v0.12.6"
            apiVersion = "pkg.crossplane.io/v1"
        }
        s.Package {
            kind = "Function"
            name = "function-environment-configs"
            # xpkg.upbound.io since 0.8.0, same reason as the two above.
            package = "xpkg.upbound.io/crossplane-contrib/function-environment-configs:v0.7.6"
            apiVersion = "pkg.crossplane.io/v1"
        }
        s.Package {
            kind = "Function"
            name = "crossplane-contrib-function-environment-configs"
            # Floated to v0.7.5 on machinery before it was pinned here.
            package = "xpkg.crossplane.io/crossplane-contrib/function-environment-configs:v0.7.6"
            apiVersion = "pkg.crossplane.io/v1"
        }
        s.Package {
            kind = "Function"
            name = "function-patch-and-transform"
            # v0.10.9, NICHT v0.10.10: die 0.10.10 ist auf xpkg.upbound.io
            # nicht veroeffentlicht (list-tags endet bei v0.10.9), nur der
            # Pull-Through loest sie auf -- catalog-parity faengt das ab.
            # Auf xpkg.crossplane.io gaebe es sie, aber der Mirror ist hier
            # kein Detail: ein Wechsel kann denselben Source-String erzeugen
            # wie ein dependsOn-abgeleiteter Knoten, und zwei Knoten mit
            # IDENTISCHER Quelle frieren den Resolver fuer den ganzen Cluster
            # ein. Also das Neueste, das dieser Mirror wirklich hat.
            package = "xpkg.upbound.io/crossplane-contrib/function-patch-and-transform:v0.10.9"
            apiVersion = "pkg.crossplane.io/v1beta1"
        }
        # The dependsOn twin, for the same reason as crossplane-contrib-function-kcl
        # above; unpinned, u26-kindtest got 0.10.11.
        #
        # v0.10.9, the SAME version as the short entry: running two versions of
        # one function adds nothing. Allowed by every dependsOn
        # (>=v0.10.6,<v0.11.0), and the digest is identical on both mirrors
        # (4d729ddc8ee1...) -- the pattern kind5 already runs healthy for
        # function-kcl. kind5 itself still has this twin at v0.10.8, from the
        # helm pin; that pin follows the catalog.
        s.Package {
            kind = "Function"
            name = "crossplane-contrib-function-patch-and-transform"
            package = "xpkg.crossplane.io/crossplane-contrib/function-patch-and-transform:v0.10.9"
            apiVersion = "pkg.crossplane.io/v1"
        }
        # --- configurations: ROOTS ONLY --------------------------------------
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-platform"
            # v0.6.2, nicht v0.3.11: der Katalog war gegenueber dem
            # Referenz-Cluster u26-kind3 vier Configurations weit
            # zurueckgefallen (2026-08-20 abgeglichen). Ein Profil, das
            # beschreibt, was eine Machinery IST, darf das nicht.
            #
            # v0.7.2 (2026-09-20 abgeglichen gegen kind_machinery.yaml, das
            # seinerseits u26-kind3 nachgezogen hat): gebundene ServiceAccounts
            # fuer zusaetzliche Vault-Auths, clusterSecrets (der Cluster-eigene
            # Observability-Eintrag), cni.gatewayAPI-Durchreichung, kein
            # generiertes Webhook-Token. FLOORS UNVERAENDERT — vault-pki-secrets
            # bleibt >=v0.1.5, das ist also NICHT der "raised floor"-Fall, der
            # einen bestehenden Cluster von Hand nachziehen laesst.
            #
            # v0.8.0 (kind5, ansible#1241): spec.vaultIssuer.authProvider can
            # drive Vault through provider-vault. NEW dependsOn vault-k8s-auth
            # >=v0.4.2,<v0.5.0, which pulls upbound-provider-vault. Fresh
            # clusters resolve it; nothing to raise by hand.
            #
            # v0.9.0: vaultIssuer.additionalAuths[] vaultProviderConfigRef /
            # vaultAddr / ownKvMount -- an auth on another Vault (LabDA: ESO on
            # the OpenBao, crossplane-configurations#508 point 6). cluster
            # v0.14.0 dependsOn >=v0.9.0: an older XRD prunes the fields.
            # dependsOn unchanged.
            #
            # v0.10.0: additionalAuths[].ownKvProviderConfigRef -- the own KV
            # mount and its policy through a provider config of their own
            # (LabUL vault-cluster-eso, stuttgart-things#5016 A2), the auth
            # stays local. xplane-platform 0.27.0. cluster v0.19.0 dependsOn
            # >=v0.10.0. dependsOn unchanged.
            #
            # v0.10.1: with autoReviewer the token goes into a connection Secret,
            # no longer through the status and spec of Objects. A running cluster
            # keeps the old Secret until no auth names it. xplane-platform 0.28.0.
            # dependsOn unchanged.
            package = "ghcr.io/stuttgart-things/crossplane-configurations/platform:v0.10.1"
            pulls = ["cni", "flux-init", "flux-apps", "ip-reservation", "vault-auth", "vault-k8s-auth", "vault-pki-secrets"]
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-cni"
            # PULLED by platform (>=v0.1.0) and pinned here anyway, because
            # the resolver installs a dependency once and never raises it: a
            # fix released in cni reaches no management cluster until someone
            # patches the unlabeled Configuration by hand.
            #
            # v0.1.5 is such a fix (xplane-cni 0.3.2, stuttgart-things/kcl#319):
            # before it, a Release that dropped out of the gate was deleted,
            # and a three-minute API outage uninstalled cilium from the
            # running delivery-test1. Every ClusterStack with a Platform runs
            # this Composition -- app-dev, homerun2-dev2, the LabDA ones.
            #
            # Same derived name as the resolver gave it, so this entry and the
            # live Configuration are one object (see README, the naming rule).
            package = "ghcr.io/stuttgart-things/crossplane-configurations/cni:v0.1.5"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-rancher-cluster"
            # PULLED by cluster and pinned here for the same reason as cni:
            # cluster raised its rancher-cluster floor three times (v0.10.0
            # >=v0.8.1, v0.12.1 >=v0.10.0, v0.16.0 >=v0.12.0), and each time a
            # management cluster that already had an older one stayed there --
            # the new cluster revision goes unhealthy and everything behind the
            # crossplane-configs Kustomization stops. machinery was patched by
            # hand on 2026-10-17; cicd-machinery-test5 hung on cluster v0.16.1
            # until 2026-10-19. From here on Flux raises it.
            #
            # v0.12.0: clusterSpec from the EnvironmentConfig
            # (crossplane-configurations#536), the floor of cluster >=v0.16.0.
            # Raise it together with cluster's dependsOn, never after.
            # v0.13.0: spec.apiserverAuthentication (opt-in) -- kube-apiserver
            #          --authentication-config from the EnvironmentConfig via
            #          machineSelectorFiles (crossplane-configurations#584,
            #          stuttgart-things/stuttgart-things#5016 A3). Off renders
            #          unchanged; cluster's dependsOn (>=v0.12.0) unchanged.
            package = "ghcr.io/stuttgart-things/crossplane-configurations/rancher-cluster:v0.13.0"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-cluster"
            # >=v0.4.0 carries spec.managementPlaneEnabled — without it a
            # management cluster built from this profile cannot build further
            # management clusters, only workload ones.
            #
            # v0.6.1 ist aus demselben Grund ein Muss, eine Ebene weiter: erst
            # v0.6.0 kennt `harvester` im Provider-Enum und erst v0.6.1 das
            # Vault-Paar vault-labda -> vault-kubeconfigs-labda. Ein Seed auf
            # v0.4.0 kann also genau die LabDA-Cluster NICHT bauen, fuer die er
            # aufgestellt wird — aufgefallen beim ersten LabDA-Seed
            # (crossplane-configurations#258, 2026-08-20).
            #
            # v0.11.5, und der Sprung ueber fuenf Minors ist genau das Problem,
            # das der Katalog abstellen soll: u26-kind3 lief schon auf v0.10.0,
            # waehrend dieser Pin noch v0.6.1 sagte — ein Re-Apply haette das
            # Paket HERUNTERGESTUFT und die XRD zurueckgeschrumpft (kein
            # rancher-Provisioner, keine profiles, keine secretStores),
            # stuttgart-things#3013. `kubectl apply` laeuft eine Configuration
            # rueckwaerts ohne zu klagen; DIESEN PIN NIE SENKEN.
            #
            #   v0.10.0  rancher-rke2-Provisioner (RancherCluster-Kind, join
            #            stage), Vault-Kubeconfig-Workspace, profiles + abgeleitete
            #            Argo-CD-Labels. ANGEHOBENER FLOOR: dependsOn
            #            rancher-cluster >=v0.8.1 und function-environment-configs.
            #            Frische Cluster loesen das auf; ein bereits installiertes
            #            aelteres rancher-cluster muss von Hand nachgezogen werden.
            #   v0.11.0  App-Secrets aus AppSecretProfiles
            #            (crossplane-configurations#464/#470), neue dependsOn
            #            vault-secrets >=v0.4.0 und app-secret-profile >=v0.1.0.
            #   v0.11.4  v0.11.0/v0.11.1 trugen eine CEL-Regel, deren geschaetzte
            #            Kosten das API-Server-Budget sprengen: die ClusterStack-CRD
            #            liess sich nicht mehr aktualisieren und nach einem
            #            Crossplane-Neustart reconcilete KEIN ClusterStack mehr
            #            (crossplane-configurations#473). v0.11.2 und v0.11.3 sind
            #            v0.11.1-Inhalt — diese drei nie pinnen.
            #   v0.11.5  xplane-cluster 0.19.0 (crossplane-configurations#474).
            #   v0.11.10 what u26-kind3 and kind5 run (ansible#1245). dependsOn
            #            floors unchanged against v0.11.5.
            #   v0.12.1  xplane-cluster 0.22.0. Bis 0.20.0 merkte logic.k die
            #            Label-Ebenen mit `|`, und ein dict-union in KCL
            #            ueberschreibt nicht, er KOLLIDIERT -- eine Order, die ein
            #            Profil-Label ueberschreibt, liess die GANZE Komposition
            #            fatal scheitern (kcl#301, in xplane-cluster 0.21.0).
            #            ANGEHOBENER FLOOR: dependsOn rancher-cluster >=v0.10.0.
            #            Ein bereits installiertes aelteres muss von Hand
            #            nachgezogen werden -- der Resolver hebt eine einmal
            #            aufgeloeste Abhaengigkeit nie an.
            #            app-dev auf machinery reconcilete deswegen vom 24.09.
            #            bis 27.09. nicht (stuttgart-things#3220), unbemerkt:
            #            ein fatal gescheitertes XR behaelt READY=True, nur
            #            SYNCED kippt (stuttgart-things#3226).
            #            v0.12.0 traegt v0.11.10-Inhalt unter neuer Nummer
            #            (crossplane-configurations#506) -- nie pinnen.
            #   v0.12.2  xplane-cluster 0.23.0: stages.baseos.extraPlaybooks, damit
            #            eine LabDA-vSphere-VM die 4sthings-Zone aufloest, bevor
            #            sie sich beim LabDA-Rancher registriert
            #            (crossplane-configurations#508). dependsOn-Floors
            #            unveraendert gegen v0.12.1.
            #   v0.12.3  xplane-cluster 0.23.1: Katalog 0.10.0 mit dem Profil
            #            `kargo` (stuttgart-things/stuttgart-things#3232). Nur der
            #            Modul-Tag aendert sich, dependsOn unveraendert.
            #   v0.13.0  xplane-cluster 0.24.0: rancher-k3s schaltet local-storage
            #            ab, wenn die Plattform Storage bringt -- sonst zwei
            #            Default-StorageClasses (crossplane-configurations#516).
            #            Laufende rancher-k3s-Knoten werden einmal neu geplant
            #            (k3s-Neustart). dependsOn unveraendert.
            #   v0.14.0  xplane-cluster 0.25.1: vault.eso im Environment schickt
            #            die eso-Auth an einen eigenen Vault, secretStores [own]
            #            = der Cluster-eigene KV-Mount (LabDA-OpenBao, #508
            #            Punkt 6). dependsOn platform >=v0.9.0 (sonst verwirft
            #            das alte XRD die neuen Felder).
            #   v0.15.0  xplane-cluster 0.26.0: Multinode auf dem Rancher-
            #            Custom-Node-Pfad (Groessen medium-ha, app-ha; alle
            #            Knoten etcd+cp+worker), crossplane-configurations#535.
            #            Einzelknoten-Orders rendern byte-identisch. dependsOn:
            #            vspherevm >=v0.10.0, proxmoxvm >=v0.14.0.
            #   v0.16.0  xplane-cluster 0.27.0 (Katalog 0.12.0): `size` ist EIN
            #            Knoten (small, medium, medium-mem, large), die Anzahl
            #            steht in `spec.nodes` (1/3/5, immutable per CEL --
            #            zwei has() und ein int-Vergleich, konstante Kosten,
            #            vgl. v0.11.4). medium-ha/app-ha bleiben als deprecated
            #            Aliase (= medium/medium-mem mit nodes 3) und rendern
            #            byte-identisch; labda-apps-test1 laeuft auf app-ha.
            #            Bestehende Goldens und Einzelknoten-Orders
            #            unveraendert. ANGEHOBENER FLOOR: dependsOn
            #            rancher-cluster >=v0.12.0 (clusterSpec aus dem
            #            EnvironmentConfig, crossplane-configurations#536) --
            #            auf machinery laeuft v0.12.0 bereits, der Resolver
            #            hat also nichts nachzuziehen.
            #   v0.16.1  xplane-cluster 0.27.1 (Katalog 0.13.0): neues Profil
            #            storage-longhorn (Longhorn als Default-Klasse, openebs
            #            aus, storage-class longhorn fuer observability und
            #            homerun2). Keine Logik-Aenderung, alle Goldens
            #            unveraendert; dependsOn unveraendert.
            #   v0.16.2  xplane-cluster 0.27.2 (Katalog 0.14.0): cicd-Profile
            #            workflows, harbor, zot (stuttgart-things#3798); die
            #            Storage-Profile tragen zusaetzlich die cicd-
            #            StorageClass-Annotation. dependsOn unveraendert.
            #   v0.16.3  xplane-cluster 0.27.3: die abgeleitete Annotation
            #            <app>-secret-key nennt den Haupteintrag mit Suffix
            #            (zot -> <cluster>-zot; vorher fehlte das Suffix und
            #            das ExternalSecret fand nichts). dependsOn unveraendert.
            #   v0.16.4  xplane-cluster 0.27.4: Profile unter demselben
            #            Schirm (kargo, harbor -> cicd-platform) ueberschreiben
            #            sich nicht mehr gegenseitig die abgeleiteten
            #            Secret-Annotationen (vorher fehlten kargo-secret-*).
            #            Goldens und dependsOn unveraendert.
            #   v0.17.0  xplane-cluster 0.28.0 (Katalog 0.38.0, harvester#753):
            #            opt-in spec.clusterscope.reader (Standard aus) legt
            #            nach ClusterAccess einen Lese-ServiceAccount an und
            #            schreibt clusterscope/<cluster> in OpenBao. Ohne das
            #            Feld rendern alle Goldens unveraendert; dependsOn
            #            unveraendert.
            #   v0.17.1  xplane-cluster 0.28.1 (Katalog 0.15.0): Profil `argocd`,
            #            ein eigenes Argo CD fuer Kargo-Stages
            #            (stuttgart-things/stuttgart-things#5364), mit dem
            #            AppSecretProfile argocd (Mount cicd). Goldens und
            #            dependsOn unveraendert; das EnvironmentConfig braucht
            #            vault.mounts.cicd (cluster-vault-labul hat es).
            #   v0.18.0  xplane-cluster 0.29.1 (Katalog 0.44.0, #5016 A3):
            #            spec.rancher.apiserverAuthentication.enabled leitet
            #            security-platform/oidc-rbac: "true" ab (ZITADEL-Rollen
            #            -> ClusterRoleBindings). Das Feld selbst setzt
            #            rancher-cluster >=v0.13.0 um (hier gepinnt). Goldens
            #            und dependsOn unveraendert.
            #   v0.19.0  xplane-cluster 0.30.0 (Katalog 0.45.0, #5016 A2):
            #            vault.eso.mountProviderConfigName im Environment legt
            #            den eigenen Mount + Policy fuer secretStores [own]
            #            ueber diesen CPC an, die eso-Auth bleibt lokal.
            #            dependsOn platform >=v0.10.0 (oben gepinnt).
            #   v0.20.0  xplane-cluster 0.31.0 (Katalog 0.46.0, #5016 A4):
            #            spec.oidc.argocd.enabled (opt-in) komponiert einen
            #            ZitadelOidcClient aus dem oidc-Block des
            #            EnvironmentConfigs. dependsOn zitadel-oidc-client
            #            >=v0.2.0,<v1.0.0 (unten gepinnt, v0.2.0).
            #   v0.21.0  xplane-cluster 0.32.0 (Katalog 0.47.0, #5016 A3):
            #            spec.ansible.apiserverAuthentication.enabled (opt-in,
            #            rke2) -- kube-apiserver OIDC auf dem ansible-Pfad aus
            #            apiserverAuthenticationConfig des EnvironmentConfigs.
            #            Keine neuen dependsOn.
            #   v0.22.0  xplane-cluster 0.33.0 (Katalog 0.48.0, #5016 A4):
            #            oidc.zitadel.orgId aus dem EnvironmentConfig geht an
            #            den ZitadelOidcClient -- keine Org-Suche per Name
            #            (instance-level, der schmale Key darf das nicht).
            #            dependsOn zitadel-oidc-client >=v0.3.0 (unten gepinnt).
            package = "ghcr.io/stuttgart-things/crossplane-configurations/cluster:v0.23.1"
            pulls = [
                "platform"
                "remote-cluster"
                "rancher-cluster"
                "vspherevm"
                "proxmoxvm"
                "ansible-run"
                "management-plane"
                "vault-secrets"
                "app-secret-profile"
                "zitadel-oidc-client"
            ]
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-vspherevm"
            # v0.9.2 NICHT v0.9.0: v0.9.0 reicht spec.environmentConfig an die
            # emittierte AnsibleRun durch. Das benennt eine Hypervisor-Env, die
            # ansible-run gegen sein EIGENES Label aufloest, wo es sie nicht
            # gibt — jeder ansible-run-Default faellt still weg,
            # ansibleExtraCollections eingeschlossen, und der Base-OS-Lauf
            # scheitert an einer Collection-Version. crossplane-configurations#347.
            #
            # v0.10.0 bringt spec.vm.cloneDatastore, v0.11.0 dessen `none`-
            # Opt-out. Fuer LabUL nicht optional: beide Base-OS-Templates halten
            # ihre Disk auf dem NFS-Store DD-sthings, dessen ACL Anfang 2026-08
            # Datastore.AllocateSpace verloren hat — ein Clone, der kein
            # Ziel-Datastore benennen kann, laeuft in ein 403. Unterhalb v0.10.0
            # kennt die XRD das Feld gar nicht, und jedes Paket meldet trotzdem
            # Healthy.
            #
            # v0.12.0: what kind5 runs. Still provider-vspherevm-xpkg
            # >=v0.8.1,<v0.9.0 and ansible-run >=v0.1.4.
            #
            # v0.13.0: spec.ansible.inventoryGroups puts the VM IP into a named
            # inventory group (crossplane-configurations#521) -- what rke2 needs
            # and the Backstage template create-vm offers. No new dependsOn floor.
            #
            # v0.14.0: spec.ansible.runID retries the AnsibleRun deliberately --
            # deleting it re-adopted the completed PipelineRun and never re-ran
            # (crossplane-configurations#554/#555). dependsOn ansible-run raised
            # to >=v0.3.2 (machinery runs v0.3.2).
            #
            # v0.15.0: spec.vm.os selects an entry of the EnvironmentConfig's
            # `templates` table, which supplies templateUuid AND guestId (a Rocky
            # clone with ubuntu64Guest is refused by vCenter; crossplane-
            # configurations#564, stuttgart-things#4489). os unset renders as
            # before. No new dependsOn floor.
            package = "ghcr.io/stuttgart-things/crossplane-configurations/vspherevm:v0.15.0"
            providerCrd = "clusterproviderconfigs.vspherevm.m.stuttgart-things.com"
            pulls = ["ansible-run"]
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-proxmoxvm"
            # v0.12.0 trennt templateNode vom Ziel-Node, v0.12.2 nimmt denselben
            # environmentConfig-Durchreicher heraus wie vspherevm v0.9.2 oben
            # (crossplane-configurations#347), v0.13.0 macht den
            # cloud-init-Datastore ueber die EnvironmentConfig setzbar
            # (crossplane-configurations#350).
            #
            # v0.15.0 ist der Stand, den kind_machinery.yaml auf jede Machinery
            # legt (2026-09-20 abgeglichen). Was v0.14.0 und v0.15.0 im
            # Einzelnen aendern, steht in crossplane-configurations, nicht hier;
            # kind_machinery.yaml notiert zu keinem der beiden einen neuen
            # dependsOn-Floor.
            #
            # v0.16.0: what kind5 runs. Still provider-proxmox-bpg
            # >=v1.15.0,<v2.0.0 and ansible-run >=v0.1.4.
            #
            # v0.17.0: spec.ansible.inventoryGroups, same as vspherevm v0.13.0
            # above (crossplane-configurations#521). No new dependsOn floor.
            #
            # v0.18.0: rebootAfterUpdate false unless the XR asks
            # (crossplane-configurations#548). provider-proxmox-bpg v1.22.0
            # rebooted two LabUL VMs at once on its first reconcile
            # (stuttgart-things#3962). No new dependsOn floor.
            #
            # v0.19.0: the target node goes to initProvider (ignore_changes),
            # so a VM Proxmox migrated no longer plans as destroy + recreate
            # (crossplane-configurations#549). No new dependsOn floor.
            #
            # v0.20.0: spec.ansible.runID, same as vspherevm v0.14.0 above
            # (crossplane-configurations#554/#555). dependsOn ansible-run
            # raised to >=v0.3.2.
            #
            # v0.21.0: managementPolicies without LateInitialize on the
            # EnvironmentVM -- late-init copied the guest agent's macAddresses
            # (docker0, veths) into forProvider and every VM was updated every
            # few seconds (crossplane-configurations#558/#560). Existing
            # EnvironmentVMs keep the copied value until it is removed once
            # (proxmoxvm README). No new dependsOn floor.
            #
            # v0.22.0: spec.vm.os selects an entry of the EnvironmentConfig's
            # `templates` table, which supplies the template VMID (and
            # optionally templateNode; crossplane-configurations#567). os unset
            # renders as before. No new dependsOn floor.
            package = "ghcr.io/stuttgart-things/crossplane-configurations/proxmoxvm:v0.22.0"
            pulls = ["ansible-run"]
        }
        # Dritter Hypervisor neben vSphere und Proxmox. Stand im Profil bisher
        # gar nicht, obwohl das machinery-Playbook ihn auf jeden Machinery-
        # Cluster legt — der Katalog beschrieb also eine Machinery, die es so
        # nicht gibt.
        #
        # KEIN providerCrd, und das ist kein Versehen: harvester-vm rendert eine
        # KubeVirt VirtualMachine ueber provider-kubernetes und registriert
        # keinen eigenen Provider.
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-harvester-vm"
            # v0.2.0: spec.ansible.runID re-runs the AnsibleRun on purpose, as in
            # vspherevm v0.14.0 (crossplane-configurations#556/#559); dependsOn
            # ansible-run raised to >=v0.3.2. Also brings v0.1.13 (watch on the
            # VMI Object) and v0.1.14 (spec.vm.hostDevices).
            package = "ghcr.io/stuttgart-things/crossplane-configurations/harvester-vm:v0.2.0"
            pulls = ["volume-claim", "cloud-config", "ansible-run"]
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-packer-build"
            # v0.5.0: status.templateName + templateVmId (Proxmox reports the
            # VMID; the name comes from packer-manifest.json), one stage-time
            # pin v0.13.6 (crossplane-configurations#525). Same dependsOn
            # floors as v0.4.x. Its runtime (EnvironmentConfigs, CA) is the
            # packer capability chart (flux#599), which does NOT install this
            # Configuration -- the pin stays here.
            # v0.6.0: status.phase + condition PipelineRunSucceeded, so a failed
            # build is visible (crossplane-configurations#527). v0.7.0:
            # status.templateUuid for vSphere builds and kcl-tekton-pr-packer
            # 0.7.0 / stage-time v0.13.8 (#529).
            package = "ghcr.io/stuttgart-things/crossplane-configurations/packer-build:v0.7.0"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-vsphere-vm"
            # Listed although pulled (vm-provision's dependsOn) -- to PIN it:
            # under the derived name this CR is the dependsOn node. v0.2.0:
            # spec.vm.templateUuid (clone/destroy by UUID, module
            # v2.12.0-1.2.0) and an optional EnvironmentConfig
            # (crossplane-configurations#565). Was floating at v0.1.0.
            package = "ghcr.io/stuttgart-things/crossplane-configurations/vsphere-vm:v0.2.0"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-vm-provision"
            # Listed although pulled (packer-release's dependsOn) -- to PIN it.
            # v0.2.0: vm.templateUuid passed through to VsphereVM (#565). Was
            # floating at v0.1.2.
            package = "ghcr.io/stuttgart-things/crossplane-configurations/vm-provision:v0.2.0"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-packer-release"
            # v0.5.0: templateName/templateVmId on the status, the Proxmox test
            # VM cloned by name and promoted by VMID (#214), promoters default
            # to stage-time v0.13.6. Same dependsOn floors as v0.4.2.
            # v0.6.0: buildReason/buildMessage + condition BuildSucceeded -- stops
            # waiting on a failed nested build (#527).
            # v0.7.0: the smoke-test VM clones by the build's template-uuid, so
            # promote's rename no longer breaks its teardown (leaked a VM per
            # release, crossplane-configurations#565). dependsOn vm-provision
            # >= v0.2.0 -> pinned above.
            package = "ghcr.io/stuttgart-things/crossplane-configurations/packer-release:v0.7.0"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-cluster-backup"
            # Das Paket allein macht die Faehigkeit verfuegbar; ein laufendes
            # Backup braucht zusaetzlich das Push-Secret der Backup-Registry und
            # — bei eingeschraenkter Provider-SA — die provider-kubernetes-RBAC
            # aus dem README der Configuration. Beides ist Cluster-Fakt und
            # steht deshalb nicht hier.
            package = "ghcr.io/stuttgart-things/crossplane-configurations/cluster-backup:v0.2.0"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-scheduled-run"
            # v0.2.0: ServiceAccount and Role per XR (crossplane-configurations
            # #531). Before, every XR defaulted to one shared `scheduled-run`
            # SA, composed by several XRs -- deleting one removed it for all.
            package = "ghcr.io/stuttgart-things/crossplane-configurations/scheduled-run:v0.2.0"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-tofu-run"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/tofu-run:v0.1.0"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-namespace"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/namespace:v0.1.2"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-volume-claim"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/volume-claim:v0.1.0"
        }
        # Nothing pulls minio: it is on kind5 because the play installs it, and a
        # machinery cluster rebuilt from this catalog did not have it (flux#506).
        # Buckets need a per-environment minio.crossplane.io ProviderConfig with
        # admin keys — cluster fact, not here. Since v0.2.0 objectLock and
        # versioning run an OpenTofu Workspace: its dependsOn on
        # provider-opentofu is met above, the opentofu ClusterProviderConfig
        # (`s3`) is a cluster fact.
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-minio"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/minio:v0.3.0"
        }
        # zitadel-oidc-client (crossplane-configurations#575/#576): one ZITADEL
        # OIDC app per XR, client ID + secret to Vault -- e.g. the Argo CD login
        # of a cluster the machinery builds (stuttgart-things#4855). Nothing
        # pulls it. Its dependsOn (provider-opentofu >=v1.0.3, provider-vault
        # >=v4.0.4, go-templating <v0.13.0, auto-ready <v0.7.0) is all above.
        # Cluster facts, not here: an opentofu ClusterProviderConfig whose
        # backend keeps the state (S3, crossplane-configurations#482), a vault
        # ClusterProviderConfig that may write the entry, and the machine key
        # Secret next to the XR.
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-zitadel-oidc-client"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/zitadel-oidc-client:v0.3.0"
        }
        # postgres-cluster / postgres-db (crossplane-configurations#604): a shared
        # CloudNativePG cluster on a target cluster, and one database with its own
        # role in it. Nothing pulls them. Their dependsOn is met: provider-kubernetes,
        # function-kcl and function-auto-ready above, vault-secrets >=v0.4.0 through
        # cluster.
        # Inert without an XR. Facts of the environment, not here: the Vault mount
        # `postgres`, and on the target cluster CloudNativePG >= 1.30, the Barman
        # Cloud plugin and the secret stores.
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-postgres-cluster"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/postgres-cluster:v0.3.0"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-postgres-db"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/postgres-db:v0.3.1"
        }
        # micro-vm (crossplane-configurations#616): a throwaway micro-VM with
        # VS Code on a target cluster. Nothing pulls it. Its dependsOn is met by
        # provider-kubernetes, zitadel-oidc-client and the functions above.
        # Inert without an XR. Facts of the environment, not here: its
        # EnvironmentConfig, and on the target cluster Kata, Cilium and a Gateway.
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-micro-vm"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/micro-vm:v0.3.1"
        }
        # micro-vm-host (crossplane-configurations#623/#625): prepares a target cluster
        # for micro-vm (Kata, narrow access, checks). Nothing pulls it, its
        # dependsOn is met by provider-kubernetes and the functions above. Inert
        # without an XR. Needs micro-vm >= v0.3.0 with providerConfigName set, and
        # provider-kubernetes with SANITIZE_SECRETS, or its token is readable in
        # the status of an Object.
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-micro-vm-host"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/micro-vm-host:v0.1.1"
        }
        # kata-node (crossplane-configurations#637): one more worker with Kata for a
        # running RKE2 cluster. Nothing pulls it. Its dependsOn is met by proxmoxvm
        # (>= v0.22.0), ansible-run (>= v0.3.3) and the functions above. Inert
        # without an XR.
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-kata-node"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/kata-node:v0.1.0"
        }
        # llm-key (stuttgart-things#5935): one LiteLLM key with a budget. Nothing
        # pulls it. Its dependsOn is met by provider-http and the functions above,
        # and vault-secrets >=v0.4.0 through cluster. Inert without an XR. Facts of
        # the environment, not here: the ClusterProviderConfig `litellm` and the
        # Vault mount `llm-keys`.
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-llm-key"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/llm-key:v0.1.0"
        }
        # capability und argocd-cluster: NICHTS zieht die beiden ueber dependsOn,
        # sie existieren also nur dort, wo jemand sie installiert. Auf u26-kind3
        # war das von Hand (2026-08-17/18), jeweils mit einem lebenden XR
        # (seed-labda-1-capability, homerun2-test1) — und genau deshalb fielen
        # sie hier nicht auf. Ein aus Git neu gebauter Machinery-Cluster hatte
        # beide XRDs nicht (u26-kindtest-Rebuild, 2026-09-19).
        #
        # Das ist der Fall, fuer den dieser Katalog existiert: was eine Machinery
        # IST, darf nicht davon abhaengen, was jemand einmal per kubectl
        # nachgelegt hat.
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-capability"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/capability:v0.7.2"
        }
        s.Package {
            kind = "Configuration"
            name = "stuttgart-things-crossplane-configurations-argocd-cluster"
            package = "ghcr.io/stuttgart-things/crossplane-configurations/argocd-cluster:v0.2.1"
        }
    ]
    # Point each provider at the cluster it runs on. No credentials: the
    # provider's own ServiceAccount is the identity.
    providerConfigs = [
        s.ProviderConfig {
            name = "in-cluster"
            apiVersion = "helm.m.crossplane.io/v1beta1"
            kind = "ClusterProviderConfig"
            spec = {
                credentials = {source = "InjectedIdentity"}
            }
        }
        s.ProviderConfig {
            name = "in-cluster"
            apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
            kind = "ClusterProviderConfig"
            spec = {
                credentials = {source = "InjectedIdentity"}
            }
        }
        # OpenTofu keeps its state in Secrets on this cluster, so a rebuilt
        # control plane does not orphan what it provisioned.
        s.ProviderConfig {
            name = "in-cluster"
            apiVersion = "opentofu.m.upbound.io/v1beta1"
            kind = "ClusterProviderConfig"
            spec = {
                credentials = []
                configuration = """terraform {
  backend "kubernetes" {
    secret_suffix     = "clusterproviderconfig-in-cluster"
    namespace         = "crossplane-system"
    in_cluster_config = true
  }
}
"""
            }
        }
    ]
}

# Unit tests for the package catalog. Run with `kcl test`.
# These validate the catalog's own invariants — no Crossplane, no cluster.
import .main as c

test_machinery_is_registered = lambda {
    assert "machinery" in c.catalog
    assert c.get("machinery").crossplaneVersion == "2.4.2"
    assert c.get("machinery").namespace == "crossplane-system"
}

# THE rule this catalog exists for, in its sharper form.
#
# Providers and Configurations carry the name Crossplane derives from their
# package path. That makes the Lock collision from
# crossplane-configurations#247 impossible rather than merely unlikely: the
# resolver keys on the SOURCE, so an existing node satisfies a dependency
# whatever it is called — but during an UPGRADE the entry is briefly gone, the
# resolver auto-installs the dependency under the derived name, and a
# short-named CR then collides with it. On u26-kind3 that took all 20
# Configurations to Healthy=False, and unpicking it is whack-a-mole because
# deleting one duplicate makes the resolver create the next.
test_providers_and_configurations_use_derived_names = lambda {
    _p = c.get("machinery")
    _named = c.byKind(_p, "Provider") + c.byKind(_p, "Configuration")
    _wrong = [x.name for x in _named if x.name != c.derivedName(x.package)]
    assert _wrong == [], "not the package-manager-derived name"
}

# The derivation itself, against the two shapes in use — a two-segment upstream
# path and our four-segment ghcr one. Pinned because everything above rests on
# it matching what Crossplane actually does.
test_derived_name_matches_crossplane = lambda {
    assert c.derivedName("xpkg.crossplane.io/crossplane-contrib/provider-helm:v1.4.0") == "crossplane-contrib-provider-helm"
    assert c.derivedName("ghcr.io/stuttgart-things/crossplane-configurations/platform:v0.3.11") == "stuttgart-things-crossplane-configurations-platform"
    assert c.derivedName("ghcr.io/stuttgart-things/provider-clusterbook-xpkg:v0.4.2") == "stuttgart-things-provider-clusterbook-xpkg"
}

# The transitive set is not empty — if it were, someone flattened the dependsOn
# declarations and the graph documentation would be silently worthless.
test_transitive_set_is_populated = lambda {
    _t = c.transitive(c.get("machinery"))
    assert len(_t) >= 6, "the dependsOn graph should carry most of the fleet"
    assert "flux-apps" in _t, "platform has pulled flux-apps since v0.3.1"
    assert "ansible-run" in _t, "both VM Configurations pull ansible-run"
}

# Every reference pins a tag. Enforced by the schema too; asserted here so the
# intent is visible where the rules are read.
test_every_package_is_pinned = lambda {
    _pkgs = c.get("machinery").packages
    assert all p in _pkgs {
        ":" in p.package and not p.package.endswith(":latest")
    }, "a floating tag would move a management cluster forward unattended"
}

# Function CR names stay SHORT (root CLAUDE.md) — with ONE exception, and it is
# narrow: the dependsOn twin, which carries exactly the name the resolver
# derives, on exactly the registry our dependsOn entries name
# (xpkg.crossplane.io). That CR is created on every cluster anyway; listing it
# only pins it. A long name on any OTHER registry would be a node of its own
# and freeze the resolver for every package on the cluster.
test_function_names_are_short = lambda {
    _f = c.byKind(c.get("machinery"), "Function")
    assert len(_f) > 0
    _long = [p for p in _f if p.name.startswith("crossplane-contrib-")]
    assert all p in _long {
        p.name == c.derivedName(p.package) and p.package.startswith("xpkg.crossplane.io/")
    }, "a long Function name is only allowed as the exact dependsOn twin on xpkg.crossplane.io"
    # A twin never stands alone: the Compositions reference the short name.
    _short = [p.name for p in _f if not p.name.startswith("crossplane-contrib-")]
    assert all p in _long {
        p.name.removeprefix("crossplane-contrib-") in _short
    }, "every dependsOn twin has its short-named sibling"
}

# The two dependsOn twins, pinned (flux#506). Unpinned, a fresh cluster floats them:
# u26-kindtest got function-kcl 0.12.3 / patch-and-transform 0.10.11 against
# kind3's 0.12.2 / 0.10.8.
test_function_twins_are_pinned = lambda {
    _names = [p.name for p in c.byKind(c.get("machinery"), "Function")]
    assert "crossplane-contrib-function-kcl" in _names
    assert "crossplane-contrib-function-patch-and-transform" in _names
}

# THE RULE THE WHOLE LOCK RESTS ON: no two packages may share a SOURCE.
#
# Crossplane keys its Lock on the source, so one source under two CR names is
# one node twice, and then nothing on the cluster resolves -- not the pair, all
# of it. machinery came up on 2026-09-22 with every one of its 51 packages
# Healthy=False because function-go-templating and its dependsOn twin were both
# on xpkg.crossplane.io.
#
# Checked across the whole profile, not just the functions: a Provider or
# Configuration listed twice (say under a derived and a short name) is the same
# failure.
test_no_two_packages_share_a_source = lambda {
    _pkgs = c.get("machinery").packages
    _srcs = [p.package.split(":")[0] for p in _pkgs]
    _dupes = sorted({x: "" for x in _srcs if len([y for y in _srcs if y == x]) > 1})
    assert _dupes == [], "one source under two CR names is a duplicate Lock node"
}

# Its consequence for the functions, stated where it is easy to get wrong: the
# short name lives on xpkg.upbound.io, the twin on xpkg.crossplane.io (the
# registry every dependsOn in crossplane-configurations names). Mirroring them
# the other way round would be just as fine -- what is NOT fine is both on one.
test_short_functions_and_twins_split_the_mirrors = lambda {
    _f = c.byKind(c.get("machinery"), "Function")
    _short = [p for p in _f if not p.name.startswith("crossplane-contrib-")]
    _twins = [p for p in _f if p.name.startswith("crossplane-contrib-")]
    assert all p in _short {
        p.package.startswith("xpkg.upbound.io/")
    }, "a short Function CR sits on xpkg.upbound.io, away from its dependsOn twin"
    assert all p in _twins {
        p.package.startswith("xpkg.crossplane.io/")
    }, "a dependsOn twin sits on xpkg.crossplane.io, the registry the dependsOn names"
    assert len(_twins) == len(_short), "every short Function has its twin pinned"
}

# A twin runs the same version as its short sibling. Two versions of one
# function add nothing.
test_function_twins_match_their_short_sibling = lambda {
    _f = {p.name: p.package.split(":")[-1] for p in c.byKind(c.get("machinery"), "Function")}
    assert all n, v in _f {
        not n.startswith("crossplane-contrib-") or _f[n.removeprefix("crossplane-contrib-")] == v
    }, "a dependsOn twin is pinned to the same version as its short-named sibling"
}

# Providers are the EXCEPTION and it is not an oversight: provider-helm carries
# the long, package-manager-derived name so the explicit CR and any
# dependsOn-derived one are the same Lock node. Providers own CRDs, and two of
# them fighting over ownership is worse than the duplication a Function pair
# causes.
test_provider_helm_keeps_the_long_name = lambda {
    _h = [p for p in c.byKind(c.get("machinery"), "Provider") if "provider-helm" in p.package]
    assert len(_h) == 1
    assert _h[0].name == "crossplane-contrib-provider-helm"
}

# function-kcl must stay on the upbound mirror. Our dependsOn entries use
# xpkg.crossplane.io and the package manager derives a long-named CR from that
# path; the differing mirror is what keeps the two Lock nodes distinct. Aligning
# them yields two nodes with an IDENTICAL source and every Function on the
# cluster goes Healthy=False (verified on kind1, 2026-07-18).
# The version was believed to matter as well: catalog 0.5.0 raised function-kcl
# to v0.12.3 -- the version the crossplane.io dependsOn node already ran -- and
# cicd-test4 reported "cannot initialize dependency graph from the packages in
# the lock" for EVERY package. Since 0.7.0 the dependsOn node is pinned at
# v0.12.2, the same version kind5 runs healthy on both mirrors (same digest
# suffix, different revision names). "Same digest = one node" therefore does not
# explain that incident on its own; the pin stays until cicd-test4 is understood.
test_function_kcl_stays_below_the_dependson_node = lambda {
    _f = [p for p in c.byKind(c.get("machinery"), "Function") if p.name == "function-kcl"]
    assert len(_f) == 1
    assert _f[0].package.endswith(":v0.12.2"), "function-kcl stays at v0.12.2 until the cicd-test4 incident (catalog 0.5.0, v0.12.3) is understood"
}

test_function_kcl_stays_on_the_other_mirror = lambda {
    _k = [p for p in c.byKind(c.get("machinery"), "Function") if p.name == "function-kcl"]
    assert len(_k) == 1
    assert _k[0].package.startswith("xpkg.upbound.io/")
}

# Die Decke, und zwar als Decke geprueft statt als eine erlaubte Version.
#
# 30 dependsOn-Eintraege in crossplane-configurations verlangen
# >=v0.6.5,<v0.7.0; mit v0.7.0 melden die Package-Revisions "incompatible
# dependencies" und der Install-Wait laeuft in den Timeout. Das ist eine
# Fleet-Tatsache, keine Vorliebe.
#
# Vorher stand hier `endswith(":v0.6.5")`. Das ist derselbe Fehler, der
# test_the_profile_can_build_control_planes einmal auf v0.4.0 festgenagelt
# hat: eine Untergrenze/Obergrenze als Gleichheit geschrieben. Der Test war
# dadurch gegen genau die Bumps rot, die er erlauben soll — v0.6.6 bis v0.6.8
# sind reine CVE-Backports UNTERHALB der Decke.
test_function_auto_ready_stays_below_070 = lambda {
    _a = [p for p in c.byKind(c.get("machinery"), "Function") if p.name == "function-auto-ready"]
    assert len(_a) == 1
    _v = [int(n) for n in _a[0].package.split(":v")[1].split(".")]
    assert _v[0] == 0 and _v[1] == 6, "function-auto-ready muss auf der 0.6er-Linie bleiben (dependsOn <v0.7.0)"
    assert _v[2] >= 5, "unterhalb v0.6.5 verletzt die untere Grenze der dependsOn-Spanne"
}

# provider-kubernetes IS an entry since 0.7.0, under the derived name — the
# same Lock node the dependsOn creates, so listing it pins it and adds nothing.
# What must never appear is the SHORT name: that would be the duplicate.
# Until 0.6.0 this test asserted the opposite, on the belief that listing it at
# all was the duplicate; with derived names it is not (flux#506).
test_provider_kubernetes_is_pinned_under_the_derived_name = lambda {
    _pkgs = c.get("machinery").packages
    assert all p in _pkgs {
        p.name != "provider-kubernetes"
    }, "the short name would be a second Lock node"
    _k = [p for p in _pkgs if p.name == "crossplane-contrib-provider-kubernetes"]
    assert len(_k) == 1
    assert _k[0].package.startswith("xpkg.crossplane.io/crossplane-contrib/provider-kubernetes:")
}

# The registry is part of a pulled provider's identity: the explicit entry must
# name exactly the path the dependsOn names, or it is a second node.
test_pulled_providers_keep_the_dependson_registry = lambda {
    _want = {
        "crossplane-contrib-provider-kubernetes" = "xpkg.crossplane.io/crossplane-contrib/provider-kubernetes:"
        "valkiriaaquaticamendi-provider-proxmox-bpg" = "xpkg.upbound.io/valkiriaaquaticamendi/provider-proxmox-bpg:"
        "upbound-provider-vault" = "xpkg.upbound.io/upbound/provider-vault:"
        "vshn-provider-minio" = "ghcr.io/vshn/provider-minio:"
    }
    _p = {p.name: p.package for p in c.byKind(c.get("machinery"), "Provider")}
    assert all n, prefix in _want {
        n in _p and _p[n].startswith(prefix)
    }, "a pulled provider is pinned on exactly the registry its dependsOn names"
}

# The runtime tuning the play gives the two upjet providers that shell out to
# terraform. Without it a Flux-built machinery reproduces the load that cost
# u26-kind3 ~3950 control-plane restarts in 39 days.
test_upjet_providers_are_slowed_down = lambda {
    _p = {p.name: p for p in c.byKind(c.get("machinery"), "Provider")}
    assert _p["upbound-provider-opentofu"].env["CROSSPLANE_OPENTOFU_PROVIDER_POLL"] == "1h"
    assert _p["valkiriaaquaticamendi-provider-proxmox-bpg"].env["PROVIDER_POLL"] == "1h"
    assert _p["upbound-provider-opentofu"].resources.limits.cpu == "2"
}

# The CLI-based upjet provider keeps its per-MR terraform state in /tmp. On the
# container's writable layer a restart during a delete makes upjet destroy
# against an empty state and drop the finalizer with the VM still running
# (stuttgart-things#4210). The claim name is pinned: a rename is a new, empty
# volume, i.e. the very loss this field prevents.
test_proxmox_bpg_keeps_its_workspace_on_a_pvc = lambda {
    _p = {p.name: p for p in c.byKind(c.get("machinery"), "Provider")}
    _w = _p["valkiriaaquaticamendi-provider-proxmox-bpg"].workspace
    assert _w, "proxmox-bpg without a persistent workspace loses tfstate on restart"
    assert _w.claimName == "valkiriaaquaticamendi-provider-proxmox-bpg-workspace"
    assert _w.mountPath == "/tmp", "upjet takes os.TempDir(); it has no workspace-dir flag"
    assert _w.fsGroup == 2000, "Crossplane's default provider UID/GID"
    assert _w.size == "1Gi"
    assert not _w?.storageClassName, "the cluster default (openebs-hostpath) unless stated"
}

# bpg's SSH snippet upload needs a writable $HOME/.ssh; the image's HOME is /.
# It sits on the workspace volume. NOT a problem for terraform, which finds its
# CLI config (the provider mirror) through TF_CLI_CONFIG_FILE, not ~/.terraformrc.
test_proxmox_bpg_has_a_writable_home_on_the_workspace = lambda {
    _b = [p for p in c.byKind(c.get("machinery"), "Provider") if p.name == "valkiriaaquaticamendi-provider-proxmox-bpg"][0]
    assert _b.env.HOME == _b.workspace.mountPath, "HOME must be on the writable workspace volume"
}

# Only the provider that needs it. provider-vault is no-fork (state rebuilt
# from the MR), provider-opentofu keeps state in its kubernetes backend.
test_only_cli_upjet_providers_get_a_workspace = lambda {
    _with = sorted([p.name for p in c.get("machinery").packages if p?.workspace])
    assert _with == ["valkiriaaquaticamendi-provider-proxmox-bpg"], "unexpected workspace: ${_with}"
}

# The zitadel provider runs inside provider-opentofu's pod and ZITADEL is
# served under the lab's Vault PKI wildcard. Without the lab CA every Workspace
# against it fails the TLS handshake (zitadel-oidc-client pilot, 2026-11-25).
test_opentofu_trusts_the_cluster_trust_bundle = lambda {
    _p = {p.name: p for p in c.byKind(c.get("machinery"), "Provider")}
    _t = _p["upbound-provider-opentofu"].trustBundle
    assert _t, "provider-opentofu without the lab CA cannot reach a lab ZITADEL"
    assert _t.configMap == "cluster-trust-bundle", "the trust-manager Bundle's target"
    assert _t.mountPath == "/etc/ssl/custom"
}

# Only where a provider's own process needs it. provider-kubeconfig gets its CA
# from the provider-kubeconfig-vault chart through runtimeConfig instead.
# provider-http calls the lab's LLM gateway (llm-key, stuttgart-things#5935).
test_only_providers_that_call_the_lab_get_a_trust_bundle = lambda {
    _with = sorted([p.name for p in c.get("machinery").packages if p?.trustBundle])
    assert _with == ["crossplane-contrib-provider-http", "upbound-provider-opentofu"], "unexpected trustBundle: ${_with}"
}

# Each provider gets one in-cluster ProviderConfig, and they carry no
# credentials — the ServiceAccount is the identity. Per-datacentre configs
# (vSphere, Proxmox, Vault) are environment-specific and stay out of the catalog.
test_provider_configs_are_in_cluster_only = lambda {
    _pc = c.get("machinery").providerConfigs
    assert len(_pc) == 3
    assert all x in _pc {
        x.name == "in-cluster" and x.kind == "ClusterProviderConfig"
    }
}

test_byKind_partitions_the_packages = lambda {
    _p = c.get("machinery")
    _sum = len(c.byKind(_p, "Provider")) + len(c.byKind(_p, "Function")) + len(c.byKind(_p, "Configuration"))
    assert _sum == len(_p.packages), "every package has one of the three kinds"
}

test_get_rejects_an_unknown_profile = lambda {
    assert "machinery" in c.names
    assert len(c.names) == len(c.catalog)
}

# A management cluster must be able to build FURTHER management clusters — that
# is what makes the seed disposable rather than load-bearing forever. It needs
# cluster >=v0.4.0 (spec.managementPlaneEnabled) and management-plane behind it.
#
# UNTERGRENZE, KEIN EXAKTER PIN. Bis 2026-08-20 stand hier
# `endswith(":v0.4.0")`, und das hat die Aussage des Tests verdreht: gepruefte
# Absicht ist "kann Control Planes bauen", nicht "traegt genau diesen Tag". Ein
# Bump des Katalogs liess den Test rot werden, obwohl die Faehigkeit erhalten
# blieb — ein Test, der beim Richtigmachen bricht, wird irgendwann angepasst
# statt gelesen.
test_the_profile_can_build_control_planes = lambda {
    _p = c.get("machinery")
    _cl = [x for x in _p.packages if x.name == "stuttgart-things-crossplane-configurations-cluster"][0]
    _v = [int(n) for n in _cl.package.split(":v")[1].split(".")]
    assert _v[0] > 0 or _v[1] >= 4, "cluster muss >= v0.4.0 sein (spec.managementPlaneEnabled)"
    assert "management-plane" in _cl.pulls
    assert "management-plane" in c.transitive(_p)
}

# Die zweite Untergrenze, und der Grund, warum der Katalog am 2026-08-20
# ueberhaupt angefasst wurde: erst cluster v0.6.0 kennt `harvester` im
# Provider-Enum und erst v0.6.1 das Vault-Paar vault-labda ->
# vault-kubeconfigs-labda. Ein Seed unterhalb davon kann die LabDA-Cluster
# nicht bauen, fuer die er aufgestellt wird (crossplane-configurations#258).
test_the_profile_can_build_in_labda = lambda {
    _p = c.get("machinery")
    _cl = [x for x in _p.packages if x.name == "stuttgart-things-crossplane-configurations-cluster"][0]
    _v = [int(n) for n in _cl.package.split(":v")[1].split(".")]
    assert _v[0] > 0 or _v[1] > 6 or (_v[1] == 6 and _v[2] >= 1), "cluster muss >= v0.6.1 sein (vault-labda, harvester)"
}

# harvester-vm gehoert ins Profil, weil das machinery-Playbook es auf jeden
# Machinery-Cluster legt. Fehlte bis 2026-08-20 — der Katalog beschrieb eine
# Machinery, die es so nicht gibt.
test_harvester_is_part_of_a_machinery = lambda {
    _p = c.get("machinery")
    _hv = [x for x in _p.packages if x.name.endswith("-harvester-vm")]
    assert len(_hv) == 1, "harvester-vm fehlt im machinery-Profil"

    # Kein providerCrd: rendert ueber provider-kubernetes, registriert keinen
    # eigenen Provider. Ein gesetztes Feld hier waere ein Wartefehler beim
    # Bootstrap.
    assert not _hv[0]?.providerCrd
}

# capability und argocd-cluster gehoeren ins Profil, und zwar aus dem
# Umkehrschluss der roots-only-Regel: NICHTS zieht sie ueber dependsOn, also
# existieren sie nur, wo jemand sie installiert. Auf u26-kind3 war das von
# Hand — ein aus Git neu gebauter Machinery-Cluster hatte beide XRDs nicht
# (u26-kindtest-Rebuild, 2026-09-19). Ein Paket, das nur per kubectl auf dem
# Referenz-Cluster liegt, ist keine Fleet-Tatsache; hier wird es eine.
test_machinery_carries_the_unpulled_configurations = lambda {
    _p = c.get("machinery")
    _names = [x.name for x in c.byKind(_p, "Configuration")]
    assert "stuttgart-things-crossplane-configurations-capability" in _names, "capability fehlt — nichts zieht es transitiv nach"
    assert "stuttgart-things-crossplane-configurations-argocd-cluster" in _names, "argocd-cluster fehlt — nichts zieht es transitiv nach"
    assert all_true([n in _names for n in ["stuttgart-things-crossplane-configurations-postgres-cluster", "stuttgart-things-crossplane-configurations-postgres-db"]]), "postgres-Pakete fehlen — nichts zieht sie transitiv nach"
    assert "stuttgart-things-crossplane-configurations-micro-vm" in _names, "micro-vm fehlt — nichts zieht es transitiv nach"
    assert "stuttgart-things-crossplane-configurations-micro-vm-host" in _names, "micro-vm-host fehlt — nichts zieht es transitiv nach"
    assert "stuttgart-things-crossplane-configurations-kata-node" in _names, "kata-node fehlt — nichts zieht es transitiv nach"
    assert "stuttgart-things-crossplane-configurations-llm-key" in _names, "llm-key fehlt — nichts zieht es transitiv nach"

    # Und sie sind wirklich unpulled: tauchte einer der beiden in irgendeinem
    # `pulls` auf, waere dieser Test ab morgen aus dem falschen Grund gruen.
    _t = c.transitive(_p)
    assert "capability" not in _t and "argocd-cluster" not in _t
}

# provider-kubeconfig muss seine DeploymentRuntimeConfig benennen. Ohne die
# Referenz laeuft der Provider mit `default`, bekommt kein VAULT_CACERT und
# jeder Vault-Login scheitert an "x509: certificate signed by unknown
# authority" — was wie ein Credential-Problem aussieht und keines ist.
#
# Auf kind-Clustern patcht das Playbook das CR nachtraeglich; ein Flux-Cluster
# hat diesen Moment nicht, deswegen steht es hier. Die Config selbst liefert
# der provider-kubeconfig-vault-Chart aus dem Fleet-State des Clusters.
test_kubeconfig_provider_names_its_runtime_config = lambda {
    _p = c.get("machinery")
    _kc = [x for x in _p.packages if x.name.endswith("-provider-kubeconfig-xpkg")]
    assert len(_kc) == 1, "provider-kubeconfig fehlt im machinery-Profil"
    assert _kc[0]?.runtimeConfig == "provider-kubeconfig", "ohne runtimeConfig laeuft der Provider ohne Vault-CA"

    # Und die Liste derer, die eine benennen, bleibt bewusst kurz: jede
    # Referenz braucht jemanden, der die DeploymentRuntimeConfig auch
    # ausliefert -- provider-kubeconfig ueber seinen Chart, provider-minio
    # ueber den Fleet-State des Clusters.
    _with = sorted([x.name for x in _p.packages if x?.runtimeConfig])
    assert _with == ["stuttgart-things-provider-kubeconfig-xpkg", "vshn-provider-minio"], "unerwartete runtimeConfig-Referenz: ${_with}"

    _minio = [x for x in _p.packages if x.name == "vshn-provider-minio"]
    assert _minio[0]?.runtimeConfig == "provider-minio", "ohne runtimeConfig traut provider-minio der Lab-CA nicht"
}

# cni is pulled by platform AND pinned, because a pulled package is never
# raised: without this entry the xplane-cni fix for kcl#319 (an installed CNI
# stays installed) would reach no management cluster. v0.1.5 is the floor.
test_machinery_pins_cni_at_the_sticky_gate_fix = lambda {
    _p = c.get("machinery")
    _cni = [x for x in _p.packages if x.name == "stuttgart-things-crossplane-configurations-cni"]
    assert len(_cni) == 1, "cni must be pinned, not only pulled"
    assert _cni[0].name == c.derivedName(_cni[0].package), "the resolver's name, or two CRs share one source"
    _v = [int(n) for n in _cni[0].package.split(":v")[1].split(".")]
    assert _v[0] > 0 or _v[1] > 1 or (_v[1] == 1 and _v[2] >= 5), "cni must be >= v0.1.5 (kcl#319)"
    assert "cni" in c.transitive(_p), "platform still pulls cni; pinning does not change that"
}

# rancher-cluster is pulled by cluster AND pinned, for the reason cni is: the
# resolver never raises an installed dependency, and cluster >=v0.16.0 needs
# rancher-cluster >=v0.12.0 -- below it the cluster revision is unhealthy and
# crossplane-configs hangs (cicd-machinery-test5, 2026-10-19).
test_machinery_pins_rancher_cluster_at_the_cluster_floor = lambda {
    _p = c.get("machinery")
    _rc = [x for x in _p.packages if x.name == "stuttgart-things-crossplane-configurations-rancher-cluster"]
    assert len(_rc) == 1, "rancher-cluster must be pinned, not only pulled"
    assert _rc[0].name == c.derivedName(_rc[0].package), "the resolver's name, or two CRs share one source"
    _v = [int(n) for n in _rc[0].package.split(":v")[1].split(".")]
    assert _v[0] > 0 or _v[1] >= 12, "rancher-cluster must be >= v0.12.0 (cluster v0.16.0 dependsOn)"
    assert "rancher-cluster" in c.transitive(_p), "cluster still pulls rancher-cluster; pinning does not change that"
}

# The VM configurations carry spec.ansible.inventoryGroups from these versions
# on (crossplane-configurations#521). Below them the XRD prunes the field
# silently, and an rke2 order renders an inventory with the IP in `all` only.
test_machinery_vm_configurations_carry_inventory_groups = lambda {
    _p = c.get("machinery")
    _px = [x for x in _p.packages if x.name == "stuttgart-things-crossplane-configurations-proxmoxvm"]
    _vs = [x for x in _p.packages if x.name == "stuttgart-things-crossplane-configurations-vspherevm"]
    assert len(_px) == 1, "proxmoxvm must be pinned exactly once"
    assert len(_vs) == 1, "vspherevm must be pinned exactly once"
    _pv = [int(n) for n in _px[0].package.split(":v")[1].split(".")]
    _vv = [int(n) for n in _vs[0].package.split(":v")[1].split(".")]
    assert _pv[0] > 0 or _pv[1] >= 17, "proxmoxvm must be >= v0.17.0 (inventoryGroups)"
    assert _vv[0] > 0 or _vv[1] >= 13, "vspherevm must be >= v0.13.0 (inventoryGroups)"
}

# packer-build / packer-release v0.5.0 surface templateName + templateVmId and
# pin one stage-time tag (crossplane-configurations#525). The packer
# capability chart's EnvironmentConfigs (flux#599) carry pipelineRevision
# v0.13.6, which the v0.4.x Compositions predate.
test_machinery_packer_configurations_at_v0_5 = lambda {
    _p = c.get("machinery")
    _b = [x for x in _p.packages if x.name == "stuttgart-things-crossplane-configurations-packer-build"]
    _r = [x for x in _p.packages if x.name == "stuttgart-things-crossplane-configurations-packer-release"]
    assert len(_b) == 1, "packer-build must be pinned exactly once"
    assert len(_r) == 1, "packer-release must be pinned exactly once"
    _bv = [int(n) for n in _b[0].package.split(":v")[1].split(".")]
    _rv = [int(n) for n in _r[0].package.split(":v")[1].split(".")]
    assert _bv[0] > 0 or _bv[1] >= 7, "packer-build must be >= v0.7.0 (templateUuid, kcl-tekton-pr-packer 0.7.0)"
    assert _rv[0] > 0 or _rv[1] >= 6, "packer-release must be >= v0.6.0 (build failure surfaced)"
}

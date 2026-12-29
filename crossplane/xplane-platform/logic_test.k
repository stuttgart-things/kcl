# Unit tests for the platform logic. `kcl test`.
# These are the rules that would otherwise only be observable on a live cluster.
import .logic as l
import xplane_flux_catalog as cat

# template-execution requires GITHUB_TOKEN / BACKSTAGE_AUTH_TOKEN / REDIS_PASSWORD,
# so a bare {dapr = {}} is now correctly rejected — supply them via substituteFrom.
_dapr = {
    apps = {
        dapr = {
            components = {
                "template-execution" = {
                    substituteFrom = [{kind = "Secret", name = "dapr-vars"}]
                }
            }
        }
    }
}

test_shared_derives_refs_from_clustername = lambda {
    s = l.resolveShared({clusterName = "kind1"})
    assert s.helmProviderConfigRef == "kind1-helm"
    assert s.kubernetesProviderConfigRef == "kind1-kubernetes"
    assert s.namespace == "flux-system"
}

# Unresolved fields must be absent, not "" — a consumer testing
# `if shared.clusterName` must not get a value that was never resolved.
test_shared_omits_unresolved_clustername = lambda {
    s = l.resolveShared({helmProviderConfigRef = "h", kubernetesProviderConfigRef = "k"})
    assert "clusterName" not in s
}

test_explicit_refs_win = lambda {
    s = l.resolveShared({clusterName = "kind1", helmProviderConfigRef = "custom"})
    assert s.helmProviderConfigRef == "custom"
}

# The point of the whole module: one toggle produces the source AND the app.
test_enabled_app_yields_source_and_entries = lambda {
    src = l.appSources(_dapr)
    assert len(src) == 1
    assert src[0].name == "dapr"
    assert src[0].url == "oci://ghcr.io/stuttgart-things/flux/apps/dapr"
    assert src[0].ref == "v1.18.1"
    e = l.appEntries(_dapr)
    assert len(e) == 2
    assert e[0].sourceRef.name == "dapr", "app entry must reference the source the same toggle created"
}

test_disabled_app_yields_nothing = lambda {
    spec = {
        apps = {
            dapr = {enabled = False}
        }
    }
    assert len(l.appSources(spec)) == 0
    assert len(l.appEntries(spec)) == 0
}

test_version_override = lambda {
    assert l.appSources({
        apps = {
            dapr = {version = "v1.17.0"}
        }
    })[0].ref == "v1.17.0"
}

# dependsOn must be rewritten to the emitted names, or Flux looks for a
# Kustomization called 'control-plane' that does not exist.
test_dependson_is_rewritten_to_emitted_names = lambda {
    e = [x for x in l.appEntries(_dapr) if x.name == "dapr-template-execution"][0]
    assert e.dependsOn == [{name = "dapr-control-plane"}]
}

test_helmrelease_timeout_carried_from_catalog = lambda {
    e = [x for x in l.appEntries(_dapr) if x.name == "dapr-control-plane"][0]
    assert e.timeout == "15m"
}

test_substitute_merges_app_and_component = lambda {
    spec = {
        apps = {
            dapr = {
                substitute = {DAPR_NAMESPACE = "dapr-system"}
                components = {
                    "template-execution" = {
                        substitute = {FLUX_SOURCE_API_VERSION = "v1"}
                    }
                }
            }
        }
    }
    e = [x for x in l.appEntries(spec) if x.name == "dapr-template-execution"][0]
    assert e.substitute.DAPR_NAMESPACE == "dapr-system"
    assert e.substitute.FLUX_SOURCE_API_VERSION == "v1"
}

# substituteFrom is component-scoped on purpose: it resolves at BUILD time and a
# missing Secret fails the build, so applying an app-level one to every
# component would break components that do not need it.
test_substitutefrom_is_component_scoped = lambda {
    spec = {
        apps = {
            dapr = {
                components = {
                    "template-execution" = {
                        substituteFrom = [{kind = "Secret", name = "dapr-vars"}]
                    }
                }
            }
        }
    }
    entries = {x.name: x for x in l.appEntries(spec)}
    assert "substituteFrom" in entries["dapr-template-execution"]
    assert "substituteFrom" not in entries["dapr-control-plane"]
}

test_apps_without_fluxinit_is_rejected = lambda {
    assert l.validate(_dapr)
    assert l.validate({
        fluxInit = {enabled = False}
    })
}

# A component whose required vars are neither in substitute nor covered by a
# substituteFrom must be rejected — Flux would substitute empty strings and
# deploy something broken without ever failing.
test_missing_required_substitutions_detected = lambda {
    m = l.missingSubstitutions({
        apps = {
            dapr = {}
        }
    })
    assert len(m) == 3, "dapr template-execution has 3 required vars"
    assert "dapr-template-execution: GITHUB_TOKEN" in m
}

test_substitutefrom_satisfies_required = lambda {
    assert len(l.missingSubstitutions(_dapr)) == 0
}

test_explicit_substitute_satisfies_required = lambda {
    spec = {
        apps = {
            headlamp = {
                substitute = {DOMAIN = "d", HOSTNAME = "h", GATEWAY_NAME = "g"}
            }
        }
    }
    assert len(l.missingSubstitutions(spec)) == 0
}

# Three variables, but not three of the same kind. HOSTNAME and GATEWAY_NAME
# are decisions nothing can look up — fatal. DOMAIN is discoverable, so a bare
# enable is rejected for two, not three.
test_headlamp_missing_vars_detected = lambda {
    _spec = {
        apps = {
            headlamp = {}
        }
    }
    # HOSTNAME alone is unsuppliable now — GATEWAY_NAME became discoverable.
    assert l.missingSubstitutions(_spec) == ["headlamp-app: HOSTNAME"]
    assert l.pendingSubstitutions(_spec) == ["headlamp-app: DOMAIN", "headlamp-app: GATEWAY_NAME"]
}

# --- cross-artifact dependsOn -------------------------------------------------

# trust-manager cannot reconcile before cert-manager's CRDs exist; the reference
# must resolve to cert-manager's emitted Kustomization name, not trust-manager's.
test_cross_artifact_dependson_resolves = lambda {
    e = [x for x in l.appEntries({
        apps = {"trust-manager" = {}, "cert-manager" = {}}
    }) if x.name == "trust-manager-install"][0]
    assert e.dependsOn == [{name = "cert-manager-install"}]
}

# Rejected, not auto-enabled: a toggle that silently installs artifacts you did
# not list gets confusing with transitive chains.
test_missing_dependency_app_is_reported = lambda {
    p = l.depProblems({
        apps = {
            "trust-manager" = {}
        }
    })
    assert len(p) == 1
    assert "add it to spec.apps" in p[0], "the message must name the fix"
    assert "cert-manager" in p[0]
}

test_disabled_dependency_component_is_reported = lambda {
    p = l.depProblems({
        apps = {"trust-manager" = {}, "cert-manager" = {
            components = {
                install = {enabled = False}
            }
        }}
    })
    assert len([x for x in p if "is disabled" in x]) > 0
}

test_satisfied_dependency_has_no_problems = lambda {
    assert len(l.depProblems({
        apps = {"trust-manager" = {}, "cert-manager" = {}}
    })) == 0
}

# --- optional components ------------------------------------------------------

# cert-manager's selfsigned issuer needs a domain; requiring it just to install
# cert-manager would make the base app unusable.
test_optional_component_not_emitted_by_default = lambda {
    names = [e.name for e in l.appEntries({
        apps = {
            "cert-manager" = {}
        }
    })]
    assert "cert-manager-install" in names
    assert "cert-manager-selfsigned" not in names
}

test_optional_component_emitted_when_enabled = lambda {
    spec = {
        apps = {
            "cert-manager" = {
                components = {
                    selfsigned = {enabled = True, substitute = {CERT_MANAGER_SELFSIGNED_DOMAIN = "example.com"}}
                }
            }
        }
    }
    assert "cert-manager-selfsigned" in [e.name for e in l.appEntries(spec)]
}

# An optional component that is off must not have its required vars demanded.
test_optional_component_vars_not_required_when_off = lambda {
    assert len(l.missingSubstitutions({
        apps = {
            "cert-manager" = {}
        }
    })) == 0
}

test_cni_is_opt_in = lambda {
    # Inverse default from every other component: most clusters already have a
    # CNI and a second one breaks them.
    assert l.cniEnabled({}) == False
    assert l.cniEnabled({
        cni = {}
    }) == False
    assert l.cniEnabled({
        cni = {enabled = True}
    }) == True
    assert l.cniEnabled({
        cni = {enabled = False}
    }) == False
}

test_gate_holds_children_until_ready = lambda {
    assert l.gateOpen(False, False) == False
    assert l.gateOpen(True, False) == True
}

test_gate_is_one_way = lambda {
    # A CNI blipping not-Ready mid chart-upgrade must NOT drop an existing child
    # — not emitting it is what makes Crossplane delete it.
    assert l.gateOpen(False, True) == True
}

test_cilium_and_ipreservation_are_opt_in = lambda {
    assert l.ciliumEnabled({}) == False
    assert l.ipReservationEnabled({}) == False
    assert l.ciliumEnabled({
        cilium = {enabled = True}
    }) == True
    assert l.ipReservationEnabled({
        ipReservation = {enabled = True}
    }) == True
    assert l.ciliumEnabled({
        cilium = {enabled = False}
    }) == False
}

test_vault_issuer_is_opt_in = lambda {
    assert l.vaultIssuerEnabled({}) == False
    assert l.vaultIssuerEnabled({
        vaultIssuer = {enabled = True}
    }) == True
    assert l.vaultIssuerEnabled({
        vaultIssuer = {enabled = False}
    }) == False
}

test_vault_issuer_still_opt_in = lambda {
    assert l.vaultIssuerEnabled({
        vaultIssuer = {enabled = True}
    }) == True
}

# openebs reaches the platform, and reaches it with an EMPTY spec. The catalog
# entry has no required substitutions and no dependsOn, so `apps.openebs.enabled`
# alone must render both halves — the flux-init source and the flux-apps
# Kustomization — with nothing else supplied. Asserted here rather than only in
# the catalog, because the app -> (source, kustomization) fan-out is this
# module's job and a missing source is invisible until Flux reports
# ArtifactFailed on the target cluster.
test_openebs_renders_from_a_bare_enable = lambda {
    _spec = {clusterName = "c", apps = {
        openebs = {enabled = True}
    }}
    _srcs = l.appSources(_spec)
    _named = [s for s in _srcs if s.name == "openebs"]
    assert len(_named) == 1
    assert _named[0].url == "oci://ghcr.io/stuttgart-things/flux/infra/openebs"

    # Two floors, both load-bearing: v1.19.1 can say no to Loki/MinIO/Alloy,
    # v1.20.1 makes openebs-hostpath the DEFAULT StorageClass. rke2 ships no
    # default at all, so without the second a cluster installs openebs and still
    # has every unclassed PVC hang. See the catalog entry.
    assert _named[0].ref == "v1.20.1"
}

# The catalog's cilium entry, reached through spec.apps — NOT spec.cilium.
#
# The two are different paths to Cilium and only this one is used by the
# Gateway work (crossplane-configurations#248): spec.cilium composes a Cilium
# XR from the bootstrap/cilium Configuration, which was never published;
# apps.cilium reconciles the flux/infra/cilium artifact's lb + gateway. Naming
# them apart here so the next reader does not assume one test covers both.
test_apps_cilium_renders_from_the_catalog = lambda {
    _spec = {clusterName = "c", apps = {
        cilium = {enabled = True, substitute = {
            CILIUM_LB_IP_START = "10.31.102.5"
            CILIUM_LB_IP_STOP = "10.31.102.5"
            CILIUM_GATEWAY_DOMAIN = "u26-rke2-1.sthings-vsphere.labul.sva.de"
            CILIUM_GATEWAY_TLS_SECRET = "gateway-tls"
        }}
    }}
    _named = [s for s in l.appSources(_spec) if s.name == "cilium"]
    assert len(_named) == 1
    assert _named[0].url == "oci://ghcr.io/stuttgart-things/flux/infra/cilium"
    assert _named[0].ref == "v1.18.1"
    assert len(l.missingSubstitutions(_spec)) == 0
}

# A bare enable must be REJECTED, unlike openebs above. All four of cilium's
# variables lack a manifest default, and Flux substitutes an empty string
# instead of failing — an IP pool with blank bounds and a Gateway with a blank
# hostname both apply cleanly and do nothing, so the cluster would look healthy.
test_apps_cilium_bare_enable_is_rejected = lambda {
    _m = l.missingSubstitutions({
        apps = {
            cilium = {enabled = True}
        }
    })
    assert _m == ["cilium-config: CILIUM_GATEWAY_TLS_SECRET"], "the one nothing can look up"
    assert len(l.pendingSubstitutions({
        apps = {
            cilium = {enabled = True}
        }
    })) == 4, "the other four wait — three on the reservation, the name on the platform"
}

# The wildcard the clusterbook reservation publishes is not the domain — the
# leading `*.` belongs to the DNS record. Stripping it once here is what keeps
# every consumer from doing the same string surgery.
test_cluster_domain_strips_the_wildcard = lambda {
    assert l.clusterDomain("*.u26-rke2-1.sthings-vsphere.labul.sva.de") == "u26-rke2-1.sthings-vsphere.labul.sva.de"
}

# Not every reservation carries a wildcard: `spec.ip` skips DNS entirely, and a
# non-wildcard record would already be usable. Both must pass through untouched
# rather than losing their first two characters.
test_cluster_domain_passes_through_non_wildcards = lambda {
    assert l.clusterDomain("") == ""
    assert l.clusterDomain("gw.example.com") == "gw.example.com"
}

# gateway.name is in EVERY real _discovered — the module defaults it to
# "cilium-gateway" rather than letting the artifact do so, precisely so it is
# always resolvable. The fixture says so too.
_disc = {
    gateway = {name = "cilium-gateway"}
    ipReservation = {domain = "u26-rke2-1.sthings-vsphere.labul.sva.de", ipAddresses = ["10.31.102.8"], zone = "sthings-vsphere.labul.sva.de"}
}

# The two path shapes the catalog uses, and every way a path can read nothing.
# Anything unreadable must be "" so the caller leaves the variable UNSET —
# a blank substituted value is what requiredSubstitutions exists to prevent.
test_resolve_source_reads_the_two_shapes = lambda {
    assert l.resolveSource(_disc, "ipReservation.domain") == "u26-rke2-1.sthings-vsphere.labul.sva.de"
    assert l.resolveSource(_disc, "ipReservation.ipAddresses[0]") == "10.31.102.8"
}

test_resolve_source_is_empty_when_unreadable = lambda {
    assert l.resolveSource(_disc, "ipReservation.ipAddresses[3]") == "", "index past the end"
    assert l.resolveSource({}, "ipReservation.domain") == "", "nothing discovered yet"
    assert l.resolveSource(_disc, "nope.field") == "", "unknown group"
    assert l.resolveSource(_disc, "a.b.c") == "", "deeper than the supported two segments"
}

# cilium's three resolve; the fourth has no source and must stay absent, so the
# XR still has to name the Secret a certificate gets issued into.
test_discovered_substitutions_fill_only_facts = lambda {
    _comp = cat.get("cilium").components[0]
    _got = l.discoveredSubstitutions(_comp, _disc)
    assert _got["CILIUM_GATEWAY_DOMAIN"] == "u26-rke2-1.sthings-vsphere.labul.sva.de"
    assert _got["CILIUM_LB_IP_START"] == "10.31.102.8"
    assert _got["CILIUM_LB_IP_STOP"] == "10.31.102.8"
    assert "CILIUM_GATEWAY_TLS_SECRET" not in _got
}

# Discovery turns three of the four from missing into supplied. The TLS Secret
# stays missing — it is a decision, not a fact.
test_discovery_satisfies_required_substitutions = lambda {
    _spec = {clusterName = "c", apps = {
        cilium = {enabled = True}
    }}
    assert len(l.pendingSubstitutions(_spec)) == 4, "nothing discovered yet: four still waiting"
    assert len(l.pendingSubstitutions(_spec, _disc)) == 0, "discovery clears all four"
    _m = l.missingSubstitutions(_spec, _disc)
    assert _m == ["cilium-config: CILIUM_GATEWAY_TLS_SECRET"], "only the decision is left"
}

# An explicit value always wins, so a cluster can break out of what was found.
test_explicit_substitute_beats_discovery = lambda {
    _spec = {clusterName = "c", apps = {
        cilium = {enabled = True, substitute = {
            CILIUM_GATEWAY_DOMAIN = "override.example.com"
            CILIUM_GATEWAY_TLS_SECRET = "tls"
        }}
    }}
    _k = [k for k in l.appEntries(_spec, _disc) if k.name == "cilium-config"][0]
    assert _k.substitute["CILIUM_GATEWAY_DOMAIN"] == "override.example.com"
    assert _k.substitute["CILIUM_LB_IP_START"] == "10.31.102.8", "undisputed values still come from discovery"
}

# Opt-in AND a discovered domain. Both halves matter, and the second is easy to
# lose to operator precedence: `enabled or False and domain != ""` parses as
# `enabled or (False and ...)`, which drops the domain check entirely.
test_wildcard_cert_needs_enable_and_domain = lambda {
    _on = {
        vaultIssuer = {
            wildcardCertificate = {enabled = True}
        }
    }
    assert l.wildcardCertEnabled(_on, "u26.example.com")
    assert not l.wildcardCertEnabled(_on, ""), "no domain discovered yet"
    assert not l.wildcardCertEnabled({
        vaultIssuer = {}
    }, "u26.example.com"), "not opted in"
    assert not l.wildcardCertEnabled({}, "u26.example.com"), "no vaultIssuer at all"
}

# headlamp's DOMAIN became discoverable in catalog 0.7.0. Enabling it now needs
# only the two values that are decisions — which name it answers on, and which
# Gateway it attaches to.
test_apps_headlamp_discovers_its_domain = lambda {
    _d = {
        ipReservation = {domain = "u26-rke2-1.sthings-vsphere.labul.sva.de", ipAddresses = ["10.31.102.8"], zone = "z"}
    }
    _spec = {clusterName = "c", apps = {
        headlamp = {enabled = True, substitute = {
            HOSTNAME = "headlamp"
            GATEWAY_NAME = "cilium-gateway"
        }}
    }}
    assert len(l.missingSubstitutions(_spec, _d)) == 0, "DOMAIN comes from the status"
    assert l.pendingSubstitutions(_spec) == ["headlamp-app: DOMAIN"], "and is still awaited when nothing was discovered"
    _k = [k for k in l.appEntries(_spec, _d) if k.name == "headlamp-app"][0]
    assert _k.substitute["DOMAIN"] == "u26-rke2-1.sthings-vsphere.labul.sva.de"
}

test_apps_machinery_discovers_its_domain = lambda {
    _d = {
        ipReservation = {domain = "u26-rke2-1.sthings-vsphere.labul.sva.de", ipAddresses = ["10.31.102.8"], zone = "z"}
    }
    _spec = {clusterName = "c", apps = {
        machinery = {enabled = True, substitute = {
            GATEWAY_NAME = "cilium-gateway"
            MACHINERY_VERSION = "v1.18.1"
        }}
    }}
    assert len(l.missingSubstitutions(_spec, _d)) == 0, "DOMAIN comes from the status"
    _k = [k for k in l.appEntries(_spec, _d) if k.name == "machinery-app"][0]
    assert _k.substitute["DOMAIN"] == "u26-rke2-1.sthings-vsphere.labul.sva.de"
}

test_apps_machinery_costs_no_typed_value = lambda {
    # stuttgart-things/flux#193 fixed the artifact default (it read `1.13.4`
    # while the published tags read `v1.13.4`, so the OCIRepository never
    # resolved), and catalog 0.9.0 dropped MACHINERY_VERSION from the required
    # list. GATEWAY_NAME was the last typed value and was called a decision —
    # until it turned out the platform SETS that name on the Gateway it creates,
    # so stating it again was only a chance to state it differently.
    _d = {
        gateway = {name = "cilium-gateway"}
        ipReservation = {domain = "u26-rke2-1.sthings-vsphere.labul.sva.de", ipAddresses = [], zone = "z"}
    }
    _withGateway = {clusterName = "c", apps = {
        machinery = {enabled = True, substitute = {GATEWAY_NAME = "cilium-gateway"}}
    }}
    assert len(l.missingSubstitutions(_withGateway, _d)) == 0, "the version is no longer typed by hand"

    _bare = {clusterName = "c", apps = {
        machinery = {enabled = True}
    }}

    # Used to cost exactly one typed value, the Gateway's name. It does not any
    # more: the platform publishes the name it also creates the Gateway with.
    assert l.missingSubstitutions(_bare, _d) == [], "a bare enable is enough"
    assert l.pendingSubstitutions(_bare, _d) == [], "and nothing is left waiting"
}

# The resolver grew from two segments to four when the Vault mount a cluster
# created became discoverable. The old shapes must keep working exactly, and the
# new depth must fail the same way — absent, never truncated.
test_resolve_source_walks_four_segments = lambda {
    _d = {
        vaultIssuer = {
            auths = {
                eso = {mountPath = "mgmt-test1-eso", role = "eso"}
            }
        }
    }
    assert l.resolveSource(_d, "vaultIssuer.auths.eso.mountPath") == "mgmt-test1-eso"
    assert l.resolveSource(_d, "vaultIssuer.auths.eso.role") == "eso"
}

# A path that stops short lands on a dict. Returning str(dict) would substitute
# a rendered map into a Vault mount path — worse than not resolving, because it
# looks like a value. Empty is what lets requiredSubstitutions reject it by name.
test_resolve_source_refuses_a_partial_path = lambda {
    _d = {
        vaultIssuer = {
            auths = {
                eso = {mountPath = "m"}
            }
        }
    }
    assert l.resolveSource(_d, "vaultIssuer.auths") == ""
    assert l.resolveSource(_d, "vaultIssuer.auths.eso") == ""
}

# Deeper than the bound reads as absent rather than as a truncated prefix. A
# prefix would be a plausible-looking wrong value, which is the one outcome
# worse than not resolving.
test_resolve_source_rejects_beyond_the_bound = lambda {
    _d = {
        a = {
            b = {
                c = {
                    d = {e = "too deep"}
                }
            }
        }
    }
    assert l.resolveSource(_d, "a.b.c.d.e") == ""
}

# A missing auth resolves to nothing, not to another auth's mount. This is the
# case that matters on a cluster whose vaultIssuer has not created the ESO auth
# yet: the variable stays unset and the app is rejected by name.
test_resolve_source_missing_auth_is_empty = lambda {
    _d = {
        vaultIssuer = {
            auths = {
                certmanager = {mountPath = "mgmt-certmanager"}
            }
        }
    }
    assert l.resolveSource(_d, "vaultIssuer.auths.eso.mountPath") == ""
}

# --- deferral instead of abort (crossplane-configurations#277) -----------------

# The deadlock this replaced: enabling the eso auth and the app in ONE step made
# the render abort, so the Composition never emitted the VaultK8sAuth the app
# was waiting for — and every unrelated component stopped reconciling with it.
# Nothing about that state converges; only a second, manual apply escaped it.
_esoSpec = {clusterName = "c", apps = {
    "external-secrets" = {
        enabled = True
        components = {
            "cluster-store-vault" = {enabled = True, substitute = {
                VAULT_CSS_NAME = "vault"
                VAULT_KV_PATH = "clusters"
                VAULT_K8S_AUTH_SA_NAME = "eso"
            }}
        }
    }
}}

test_pending_component_does_not_abort_the_render = lambda {
    assert l.missingSubstitutions(_esoSpec) == [], "nothing here is unsuppliable"
    assert l.validate(_esoSpec), "so the render proceeds"
    assert len(l.pendingSubstitutions(_esoSpec)) == 2, "mount path and role are awaited"
}

# Held back ALONE. The operator must install on this very reconcile — the store
# it is waiting for is a CRD that operator owns.
test_pending_component_is_held_back_alone = lambda {
    _names = [e.name for e in l.appEntries(_esoSpec)]
    assert "external-secrets-install" in _names, "the operator still deploys"
    assert "external-secrets-cluster-store-vault" not in _names, "the store waits"
}

# And released once the auth this same Composition creates lands in the status.
test_pending_component_is_released_by_discovery = lambda {
    _d = {
        vaultIssuer = {
            auths = {
                eso = {mountPath = "c-eso", role = "eso"}
            }
        }
    }
    assert l.pendingSubstitutions(_esoSpec, _d) == []
    _k = [e for e in l.appEntries(_esoSpec, _d) if e.name == "external-secrets-cluster-store-vault"][0]
    assert _k.substitute["VAULT_K8S_AUTH_MOUNT_PATH"] == "c-eso", "discovered, not typed"
}

# A variable nothing declares a source for stays fatal. Deferring THAT would
# swap a loud failure for a component that silently never appears.
test_unsuppliable_variable_is_still_fatal = lambda {
    assert len(l.missingSubstitutions({
        apps = {
            "nfs-csi" = {enabled = True}
        }
    })) == 2
    assert l.pendingSubstitutions({
        apps = {
            "nfs-csi" = {enabled = True}
        }
    }) == []
}

# --- the gateway name is discovered, not typed -------------------------------

# GATEWAY_NAME was a required substitution on headlamp and machinery, so every
# XR had to state a name the system already knew. The cilium artifact took it as
# ${CILIUM_GATEWAY_NAME:-cilium-gateway} all along — configurable and never
# configured. Now the module sets it and publishes the same value, and consumers
# read it through substitutionSources like any other discovered fact.
_gwDisc = {
    gateway = {name = "cilium-gateway"}
}

test_gateway_name_resolves_for_consumers = lambda {
    assert l.resolveSource(_gwDisc, "gateway.name") == "cilium-gateway"
}

# An XR that names its own Gateway must win — same rule as every other
# discovered value: what the cluster states beats what the platform found.
test_gateway_name_override_is_visible = lambda {
    assert l.resolveSource({
        gateway = {name = "edge"}
    }, "gateway.name") == "edge"
}

# Absent, it must resolve to "" so requiredSubstitutions still rejects by name
# rather than substituting a blank Flux would deploy without complaint.
test_gateway_name_absent_is_empty = lambda {
    assert l.resolveSource({}, "gateway.name") == ""
    assert l.resolveSource({
        gateway = {}
    }, "gateway.name") == ""
}

# --- cert-manager gate -------------------------------------------------------
# The vaultIssuer branch composes an issuer onto a cluster whose cert-manager
# arrives through ArgoCD, i.e. through something Crossplane cannot see. These
# cases are the whole contract of the gate; getting the first one wrong is what
# would make a fresh Platform emit an issuer before its CRD exists.
#
# The signal is the webhook Service's Endpoints, not the Deployment: an address
# appears there only once the pod is ready AND the Service selects it. Endpoints
# also has no required properties, so the Observe child embeds a metadata-only
# manifest -- a bare Deployment fails `kubeconform -strict` for want of a spec.
_epKey = "p-cert-manager-observe"
_ep = lambda subsets: [] -> {str:} {
    {
        "p-cert-manager-observe" = {
            Resource = {
                status.atProvider.manifest = {subsets = subsets}
            }
        }
    }
}

test_cert_manager_gate_closed_before_the_observe_exists = lambda {
    # First reconcile: ocds is empty, the Observe child has not been created yet.
    assert not l.certManagerReady({}, _epKey)
}

test_cert_manager_gate_closed_when_endpoints_have_no_addresses = lambda {
    # Service exists, no pod backs it yet. This is the state while cert-manager
    # is still rolling out, and the one a CRD check would miss.
    assert not l.certManagerReady(_ep([{addresses = []}]), _epKey)
}

test_cert_manager_gate_closed_when_the_only_address_is_not_ready = lambda {
    # Pod scheduled but failing its readiness probe -- kubelet keeps it in
    # notReadyAddresses, and a request would not reach it.
    assert not l.certManagerReady(_ep([{notReadyAddresses = [{ip = "10.42.0.1"}]}]), _epKey)
}

test_cert_manager_gate_opens_on_the_first_ready_address = lambda {
    assert l.certManagerReady(_ep([{addresses = [{ip = "10.42.0.46"}]}]), _epKey)
}

test_cert_manager_gate_survives_endpoints_without_subsets = lambda {
    # A Service whose Endpoints object exists but carries no subsets at all.
    # Must read as not-ready, not blow up the render for every other component.
    assert not l.certManagerReady(_ep([]), _epKey)
}

# Once the issuer exists the gate must stay open, or Crossplane deletes it the
# next time cert-manager rolls a pod -- gateOpen is what makes it one-way.
test_cert_manager_gate_is_one_way_once_the_issuer_exists = lambda {
    assert l.gateOpen(False, True)
    assert not l.gateOpen(False, False)
}

# --- bound ServiceAccounts -------------------------------------------------

# Opt-in per auth: the cert-manager auth binds the CHART's ServiceAccount, and
# an auth that says nothing must not get a second one composed next to it.
test_no_service_accounts_without_opt_in = lambda {
    s = {
        vaultIssuer = {enabled = True, additionalAuths = [{name = "eso", boundServiceAccountNames = ["eso"], boundServiceAccountNamespaces = ["external-secrets"]}]}
    }
    assert l.boundServiceAccounts(s) == []
    assert l.boundServiceAccountNamespaces(s) == []
}

test_opted_in_auth_yields_its_service_account = lambda {
    s = {
        vaultIssuer = {enabled = True, additionalAuths = [{name = "eso", boundServiceAccountNames = ["eso"], boundServiceAccountNamespaces = ["external-secrets"], createServiceAccounts = True}]}
    }
    assert l.boundServiceAccounts(s) == [{namespace = "external-secrets", name = "eso"}]
    assert l.boundServiceAccountNamespaces(s) == ["external-secrets"]
}

# Every name in every namespace — a role bound to two namespaces logs in from
# both, so composing only the first would leave one of them failing.
test_service_accounts_cross_names_and_namespaces = lambda {
    s = {
        vaultIssuer = {additionalAuths = [{name = "eso", boundServiceAccountNames = ["eso", "eso-ro"], boundServiceAccountNamespaces = ["a", "b"], createServiceAccounts = True}]}
    }
    assert len(l.boundServiceAccounts(s)) == 4
    assert l.boundServiceAccountNamespaces(s) == ["a", "b"]
}

# Two auths may legitimately bind the same ServiceAccount. Composing it twice is
# a duplicate composed-resource name, not a second object.
test_service_accounts_are_deduplicated = lambda {
    s = {
        vaultIssuer = {additionalAuths = [
            {name = "eso", boundServiceAccountNames = ["eso"], boundServiceAccountNamespaces = ["external-secrets"], createServiceAccounts = True}
            {name = "eso-push", boundServiceAccountNames = ["eso"], boundServiceAccountNamespaces = ["external-secrets"], createServiceAccounts = True}
        ]}
    }
    assert l.boundServiceAccounts(s) == [{namespace = "external-secrets", name = "eso"}]
}

# An entry that opts in without naming anything would otherwise compose
# default/default — a real ServiceAccount, on every cluster, bound to a Vault
# role. It still does, because that is what the auth itself binds; the test is
# here so the coupling is visible rather than discovered.
test_service_account_defaults_follow_the_auth = lambda {
    s = {
        vaultIssuer = {additionalAuths = [{name = "x", createServiceAccounts = True}]}
    }
    assert l.boundServiceAccounts(s) == [{namespace = "default", name = "default"}]
}

# --- cluster-owned secrets -------------------------------------------------
test_cluster_secrets_are_opt_in = lambda {
    assert not l.clusterSecretsEnabled({})
    assert not l.clusterSecretsEnabled({
        clusterSecrets = {}
    })
    assert l.clusterSecretsEnabled({
        clusterSecrets = {enabled = True}
    })
}

# The entry name is the cluster name unless overridden — the same default the
# kube-prometheus-stack AppSet uses for its remoteKey. If these two ever
# disagree the ExternalSecrets read an entry that exists but is not this
# cluster's.
test_cluster_secrets_entry_defaults_to_the_cluster = lambda {
    assert l.clusterSecretsEntry({
        clusterSecrets = {enabled = True}
    }, "c1") == "c1"
    assert l.clusterSecretsEntry({
        clusterSecrets = {enabled = True, path = "other"}
    }, "c1") == "other"
}

# Enabling it must be sufficient: the default set is exactly what
# infra/kube-prometheus-stack/secrets reads.
test_cluster_secrets_default_to_the_observability_set = lambda {
    w = l.clusterSecretsWorkspace("pf", "default", {
        clusterSecrets = {enabled = True, vaultAddr = "https://v"}
    }, "c1")
    _vars = {v.key: v.value for v in w.spec.forProvider.vars}
    assert _vars["mount"] == "observability"
    assert _vars["entry"] == "c1"
    assert "grafana-admin-password" in _vars["generated_keys_json"]
    assert "grafana-admin-user" in _vars["literal_values_json"]
}

# The webhook token is the omni-pitcher's AUTH_TOKEN, shared by every cluster.
# Generating it per cluster produced a value that synced cleanly and made every
# alert a 401 — it must never come back as a default.
test_cluster_secrets_do_not_generate_the_webhook_token = lambda {
    w = l.clusterSecretsWorkspace("pf", "default", {
        clusterSecrets = {enabled = True, vaultAddr = "https://v"}
    }, "c1")
    _vars = {v.key: v.value for v in w.spec.forProvider.vars}
    assert "alertmanager-webhook-token" not in _vars["generated_keys_json"]
    assert "alertmanager-webhook-token" not in _vars["literal_values_json"]
}

# vaultAddr falls back to the issuer's: one cluster, one Vault, and a second
# address to keep in step is a second thing to get wrong.
test_cluster_secrets_borrow_the_issuer_vault_address = lambda {
    w = l.clusterSecretsWorkspace("pf", "default", {clusterSecrets = {enabled = True}, vaultIssuer = {vaultAddr = "https://issuer"}}, "c1")
    _vars = {v.key: v.value for v in w.spec.forProvider.vars}
    assert _vars["vault_addr"] == "https://issuer"
}

# Values travel as vars; the module itself stays a constant, so a cluster name
# can never land inside a quoted HCL literal (the bug that silently swallowed
# the rest of xplane-cluster's logic.k).
test_cluster_secrets_module_carries_no_cluster_name = lambda {
    w = l.clusterSecretsWorkspace("pf", "default", {
        clusterSecrets = {enabled = True, vaultAddr = "https://v"}
    }, "c1")
    assert "c1" not in w.spec.forProvider.module
    assert w.spec.forProvider.source == "Inline"
    assert w.spec.forProvider.varFiles[0].secretKeyRef.name == "vault-cluster-secrets-writer"
}

# A teardown must remove the versions too, or the next cluster of the same name
# reads the old password.
test_cluster_secrets_destroy_removes_every_version = lambda {
    w = l.clusterSecretsWorkspace("pf", "default", {
        clusterSecrets = {enabled = True, vaultAddr = "https://v"}
    }, "c1")
    assert "delete_all_versions = true" in w.spec.forProvider.module
}

test_cluster_secrets_custom_keys_replace_the_defaults = lambda {
    w = l.clusterSecretsWorkspace("pf", "default", {
        clusterSecrets = {enabled = True, vaultAddr = "https://v", generate = [{key = "token", length = 16}], data = {user = "u"}}
    }, "c1")
    _vars = {v.key: v.value for v in w.spec.forProvider.vars}
    assert "grafana-admin-password" not in _vars["generated_keys_json"]
    assert "16" in _vars["generated_keys_json"]
    assert _vars["literal_values_json"] == '{"user": "u"}'
}

# A later entry in a KCL config block sees the keys already set, so a second
# `.format(name)` inside metadata reads the name that was just assigned —
# `<x>-cluster-secrets-cluster-secrets`. The composed-resource name and the
# object name must be the same string.
test_cluster_secrets_resource_name_matches_the_object = lambda {
    w = l.clusterSecretsWorkspace("pf", "default", {
        clusterSecrets = {enabled = True, vaultAddr = "https://v"}
    }, "c1")
    assert w.metadata.name == "pf-cluster-secrets"
    assert w.metadata.annotations["krm.kcl.dev/composition-resource-name"] == "pf-cluster-secrets"
}

# The VaultK8sAuth child exists in two packages that share the kind and differ
# in the group: bootstrap/vault-auth (OpenTofu Workspaces, tfstate on the
# management cluster) and vault/vault-k8s-auth (native provider-vault managed
# resources, no state, with adoption). Picking the wrong group renders an XR
# whose CRD may not even be installed, so the choice is asserted here rather
# than left to the composition.
test_vault_auth_defaults_to_opentofu = lambda {
    assert l.nativeVaultAuth({}) == False
    assert l.nativeVaultAuth({
        vaultIssuer = {enabled = True}
    }) == False
    assert l.vaultAuthApiVersion({}) == "config.stuttgart-things.com/v1alpha1"
}

test_vault_auth_switches_to_provider_vault = lambda {
    _spec = {
        vaultIssuer = {enabled = True, authProvider = "provider-vault"}
    }
    assert l.nativeVaultAuth(_spec) == True
    assert l.vaultAuthApiVersion(_spec) == "vault.stuttgart-things.com/v1alpha1"
}

# Anything but the exact string stays on the old path: a typo must not silently
# render an XR against a CRD the cluster may not have.
test_vault_auth_unknown_provider_stays_opentofu = lambda {
    assert l.nativeVaultAuth({
        vaultIssuer = {authProvider = "vault"}
    }) == False
    assert l.nativeVaultAuth({
        vaultIssuer = {authProvider = "Provider-Vault"}
    }) == False
    assert l.vaultAuthApiVersion({
        vaultIssuer = {authProvider = "tofu"}
    }) == "config.stuttgart-things.com/v1alpha1"
}

# --- an auth on another Vault, and the cluster's own KV mount (#508 point 6) --
# LabDA: cert-manager on the PKI Vault, External Secrets on the OpenBao.
_twoVaults = {
    vaultIssuer = {
        enabled = True
        authProvider = "provider-vault"
        vaultProviderConfigRef = "vault-labda"
        additionalAuths = [
            {name = "eso", vaultProviderConfigRef = "openbao-labda", vaultAddr = "https://openbao", ownKvMount = True}
            {name = "other", vaultProviderConfigRef = "openbao-labda", vaultAddr = "https://openbao"}
            {name = "plain"}
            # Naming the issuer's own provider config is not "foreign".
            {name = "same", vaultProviderConfigRef = "vault-labda"}
        ]
    }
}

test_foreign_auths_are_grouped_by_provider_config = lambda {
    _f = l.foreignAuths(_twoVaults)
    assert [k for k in _f] == ["openbao-labda"]
    assert [a.name for a in _f["openbao-labda"]] == ["eso", "other"]
    assert [a.name for a in l.localAuths(_twoVaults)] == ["plain", "same"]
    assert l.foreignVaultAuthKey("p1", "openbao-labda") == "p1-vault-auth-openbao-labda"
}

test_no_foreign_auths_by_default = lambda {
    _s = {
        vaultIssuer = {enabled = True, additionalAuths = [{name = "eso"}]}
    }
    assert len(l.foreignAuths(_s)) == 0
    assert [a.name for a in l.localAuths(_s)] == ["eso"]
}

test_two_vaults_is_a_valid_order = lambda {
    assert l.authProblems(_twoVaults, "c1") == []
}

test_foreign_auth_needs_provider_vault_and_an_address = lambda {
    _p = l.authProblems({
        vaultIssuer = {additionalAuths = [{name = "eso", vaultProviderConfigRef = "openbao-labda"}]}
    }, "c1")
    assert len(_p) == 2
    assert "not provider-vault" in _p[0]
    assert "no vaultAddr" in _p[1]
}

test_own_kv_mount_needs_provider_vault_and_a_cluster = lambda {
    _p = l.authProblems({
        vaultIssuer = {additionalAuths = [{name = "eso", ownKvMount = True}]}
    }, "")
    assert len(_p) == 2
    assert "provider-vault resources" in _p[0]
    assert "cluster name" in _p[1]
}

# The mount is named after the CLUSTER, never chosen, and is never deleted.
test_own_kv_mount_is_the_cluster_and_is_kept = lambda {
    _r = l.ownKvResources("p1", "default", "c1", "openbao-labda", {name = "eso"})
    _m = _r[0]
    assert _m.kind == "Mount"
    assert _m.spec.forProvider.path == "c1"
    assert _m.spec.forProvider["type"] == "kv"
    assert _m.spec.forProvider.options.version == "2"
    assert _m.metadata.annotations["crossplane.io/external-name"] == "c1"
    assert "Delete" not in _m.spec.managementPolicies
    assert "*" not in _m.spec.managementPolicies
    assert _m.spec.providerConfigRef.name == "openbao-labda"
}

# xp- prefix: the one prefix the AppRoles may write. Reads the whole mount,
# writes nothing.
test_own_kv_policy_reads_the_whole_mount_only = lambda {
    _p = l.ownKvResources("p1", "default", "c1", "openbao-labda", {name = "eso"})[1]
    assert _p.kind == "Policy"
    assert _p.spec.forProvider.name == "xp-c1-eso-own"
    assert l.ownKvPolicyName("c1", {name = "eso"}) == "xp-c1-eso-own"
    assert "path \"c1/data/*\"" in _p.spec.forProvider.policy
    assert "path \"c1/metadata/*\"" in _p.spec.forProvider.policy
    assert "update" not in _p.spec.forProvider.policy
    assert "create" not in _p.spec.forProvider.policy
    assert "delete" not in _p.spec.forProvider.policy
}

# --- own mount through a provider config of its own (stuttgart-things#5016 A2)
# LabUL: the eso auth stays LOCAL on the issuer's Vault (no foreign
# VaultK8sAuth, nothing to adopt for existing orders); only the mount and its
# policy go through the CPC that may create mounts.
test_own_kv_provider_config_wins_over_the_auths = lambda {
    assert l.ownKvProviderConfig({name = "eso", ownKvMount = True, ownKvProviderConfigRef = "vault-cluster-eso"}, "vault") == "vault-cluster-eso"
    assert l.ownKvProviderConfig({name = "eso", ownKvMount = True, ownKvProviderConfigRef = "vault-cluster-eso", vaultProviderConfigRef = "openbao-labda"}, "vault") == "vault-cluster-eso"
    # unchanged without it: the auth's provider config, then the issuer's
    assert l.ownKvProviderConfig({name = "eso", vaultProviderConfigRef = "openbao-labda"}, "vault") == "openbao-labda"
    assert l.ownKvProviderConfig({name = "eso"}, "vault") == "vault"
}

test_own_kv_provider_config_keeps_the_auth_local = lambda {
    _s = {
        vaultIssuer = {
            enabled = True
            authProvider = "provider-vault"
            vaultProviderConfigRef = "vault"
            additionalAuths = [{name = "eso", ownKvMount = True, ownKvProviderConfigRef = "vault-cluster-eso"}]
        }
    }
    assert len(l.foreignAuths(_s)) == 0
    assert [a.name for a in l.localAuths(_s)] == ["eso"]
    assert l.authProblems(_s, "c1") == []
    _r = l.ownKvResources("p1", "default", "c1", l.ownKvProviderConfig(_s.vaultIssuer.additionalAuths[0], "vault"), _s.vaultIssuer.additionalAuths[0])
    assert _r[0].spec.providerConfigRef.name == "vault-cluster-eso"
    assert _r[1].spec.providerConfigRef.name == "vault-cluster-eso"
}

test_own_kv_provider_config_needs_own_kv_mount = lambda {
    _p = l.authProblems({
        vaultIssuer = {authProvider = "provider-vault", additionalAuths = [{name = "eso", ownKvProviderConfigRef = "vault-cluster-eso"}]}
    }, "c1")
    assert len(_p) == 1
    assert "without ownKvMount" in _p[0]
}

# --- reviewerPlan ---
_plan = lambda ocds: {str:} -> {str:} {
    l.reviewerPlan(ocds, "p-reviewer-read", "p-reviewer-conn", "p-reviewer-secret", "p-reviewer", ["p-vault-auth", "p-vault-auth-bao"])
}

_readObj = lambda ready: str, synced: str -> {str:} {
    {Resource.status.conditions = [{type = "Ready", status = ready}, {type = "Synced", status = synced}]}
}

_authWith = lambda secret: str -> {str:} {
    {Resource.spec.k8sAuths = [{name = "certmanager", backendConfig.secretName = secret}, {name = "extra"}]}
}

_oldObj = {Resource.spec.forProvider.manifest.kind = "Secret"}

test_reviewer_new_cluster_waits_for_the_secret = lambda {
    assert _plan({}) == {available = False, secret = "p-reviewer-conn", keepOld = False}
    # Ready is set before the connection details are read.
    assert not _plan({"p-reviewer-read" = _readObj("True", "False")}).available
    assert _plan({"p-reviewer-read" = _readObj("True", "True")}) == {available = True, secret = "p-reviewer-conn", keepOld = False}
}

test_reviewer_upgrade_never_drops_the_reviewer = lambda {
    # New Object not there yet: the mount keeps the old Secret.
    assert _plan({"p-reviewer-secret" = _oldObj, "p-vault-auth" = _authWith("p-reviewer")}) == {available = True, secret = "p-reviewer", keepOld = True}
    # Written: switch, but the old Secret stays while anyone still names it.
    _written = {"p-reviewer-secret" = _oldObj, "p-reviewer-read" = _readObj("True", "True")}
    assert _plan(_written | {"p-vault-auth" = _authWith("p-reviewer")}) == {available = True, secret = "p-reviewer-conn", keepOld = True}
    assert _plan(_written | {"p-vault-auth" = _authWith("p-reviewer-conn"), "p-vault-auth-bao" = _authWith("p-reviewer")}).keepOld
    # Nobody does: gone.
    assert _plan(_written | {"p-vault-auth" = _authWith("p-reviewer-conn")}) == {available = True, secret = "p-reviewer-conn", keepOld = False}
}

test_reviewer_stays_when_a_later_read_fails = lambda {
    _ocds = {"p-reviewer-read" = _readObj("True", "False"), "p-vault-auth" = _authWith("p-reviewer-conn")}
    assert _plan(_ocds) == {available = True, secret = "p-reviewer-conn", keepOld = False}
}

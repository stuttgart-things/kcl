# Unit tests for the resource construction. Run with `kcl test`.
# These import logic.k, not main.k — main.k reads option("params") and is
# exercised by the Configuration's `crossplane render`, not here.
import .logic as l
import base64
import xplane_cluster_catalog as cat
import yaml

# Specs are written out in full rather than merged from a base: KCL types a dict
# literal by its keys, so `base | {clusterName = ...}` fails type checking on the
# key the base does not have. Verbose, but explicit is fine in tests.

# --- inventory -------------------------------------------------------------
# The first group gets the host, the rest are present-but-empty. Not cosmetic:
# deploy_configure_rke branches on groups['initial_master_node'] and
# groups['additional_master_nodes'], so a flat inventory fails with an
# undefined-group error, and an omitted empty group fails the same way.
test_inventory_puts_the_host_in_the_first_group_only = lambda {
    _inv = l.renderInventory(["initial_master_node", "additional_master_nodes", "workers"], "10.0.0.1")
    assert _inv == [
        'initial_master_node+["10.0.0.1"]'
        "additional_master_nodes+[]"
        "workers+[]"
    ]
}

test_single_group_inventory = lambda {
    assert l.renderInventory(["all"], "10.0.0.1") == ['all+["10.0.0.1"]']
}

test_vars_render_to_the_ansible_run_syntax = lambda {
    assert l.renderVars({a = "1"}) == ["a+-1"]
}

# --- provider field names --------------------------------------------------
# The ONLY thing that differs between providers. If this ever grows a second
# difference, the "provider is a one-word switch" claim in the README is wrong.
test_proxmox_uses_memory_vsphere_uses_ram = lambda {
    _size = cat.getSize("medium")
    _px = l.vmChild("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium"}, _size)
    _vs = l.vmChild("c", "ns", {provider = "vsphere", distribution = "k3s", size = "medium"}, _size)
    assert _px.kind == "NativeProxmoxVM"
    assert _px.spec.vm.memory == "8192"
    assert "ram" not in _px.spec.vm
    assert _vs.kind == "NativeVsphereVM"
    assert _vs.spec.vm.ram == "8192"
    assert "memory" not in _vs.spec.vm
}

# vSphere has no cloudInit block in its XRD at all — emitting one would be a
# schema error on the composed resource.
test_only_proxmox_gets_cloudinit = lambda {
    _size = cat.getSize("medium")
    assert "cloudInit" in l.vmChild("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium"}, _size).spec
    assert "cloudInit" not in l.vmChild("c", "ns", {provider = "vsphere", distribution = "k3s", size = "medium"}, _size).spec
}

test_vm_name_follows_clusterName_not_xr_name = lambda {
    _size = cat.getSize("small")
    _r = l.vmChild("xr-name", "ns", {provider = "proxmox", distribution = "k3s", size = "medium", clusterName = "u26-kind1"}, _size)
    assert _r.spec.vm.name == "u26-kind1"
    assert _r.metadata.name == "xr-name-vm"

    # The hostname var is what actually sets the guest hostname on Proxmox —
    # bpg cloud-init cannot without a snippets datastore.
    assert "vm_hostname+-u26-kind1" in _r.spec.ansible.varsFile
}

# --- the ansible stages ----------------------------------------------------
test_distribution_run_carries_the_catalog_vars_and_cluster_name = lambda {
    _r = l.distributionRun("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium", clusterName = "k1"}, "10.0.0.1")
    assert _r.spec.ansiblePlaybooks == ["sthings.rke.k3s_cluster"]
    # Without this the cluster has no pod network at all.
    assert "install_cilium+-true" in _r.spec.ansibleVarsFile
    assert "cluster_name+-k1" in _r.spec.ansibleVarsFile
    assert _r.spec.ansibleVarsInventory[0] == 'initial_master_node+["10.0.0.1"]'
}

test_kubeconfig_run_is_a_separate_run_with_the_k3s_path = lambda {
    _r = l.kubeconfigRun("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium"}, "10.0.0.1")
    assert _r.spec.ansiblePlaybooks == ["sthings.container.upload_kubeconfig_vault"]
    assert "kubeconfig_path+-/etc/rancher/k3s/k3s.yaml" in _r.spec.ansibleVarsFile
    # kind writes elsewhere, so it must NOT get the k3s server path.
    _k = l.kubeconfigRun("c", "ns", {provider = "proxmox", distribution = "kind", size = "medium"}, "10.0.0.1")
    assert "kubeconfig_path+-/etc/rancher/k3s/k3s.yaml" not in _k.spec.ansibleVarsFile
}

# rke2 writes to its OWN path. The upload play's default is a kind path
# (/home/<user>/.kube/<kind_cluster_name>, defaulting to `dev`), so without an
# override an rke2 cluster's upload looks for a file that does not exist —
# confirmed on the reference-run VM, which has /etc/rancher/rke2/rke2.yaml and
# no k3s path at all. Same shape as crossplane-configurations#232.
test_rke2_gets_its_own_kubeconfig_path = lambda {
    _r = l.kubeconfigRun("c", "ns", {provider = "proxmox", distribution = "rke2", size = "medium"}, "10.0.0.1")
    assert "kubeconfig_path+-/etc/rancher/rke2/rke2.yaml" in _r.spec.ansibleVarsFile
    # And emphatically not the k3s one — they are different directories.
    assert "kubeconfig_path+-/etc/rancher/k3s/k3s.yaml" not in _r.spec.ansibleVarsFile
}

# The catalog entry has to survive the whole distribution stage, not just exist.
test_rke2_distribution_run_carries_the_verified_pins = lambda {
    _r = l.distributionRun("c", "ns", {provider = "proxmox", distribution = "rke2", size = "medium", clusterName = "r1"}, "10.0.0.1")
    assert _r.spec.ansiblePlaybooks == ["sthings.rke.rke2_cluster"]
    # The fleet pair, not the play defaults (1.36.1 / rke2r2).
    assert "rke2_k8s_version+-1.35.1" in _r.spec.ansibleVarsFile
    assert "rke2_release_kind+-rke2r1" in _r.spec.ansibleVarsFile
    # rke2_cni: none means the role must bring cilium, or there is no pod network.
    assert "install_cilium+-true" in _r.spec.ansibleVarsFile
    assert "cluster_name+-r1" in _r.spec.ansibleVarsFile
    # Same role as k3s, so the same three groups.
    assert _r.spec.ansibleVarsInventory[0] == 'initial_master_node+["10.0.0.1"]'
}

# rke2 owns its CNI, so a Platform must NOT add one — the k3s rule, not the kind one.
test_rke2_platform_does_not_add_a_second_cni = lambda {
    assert not cat.platformCniEnabled("rke2")
}

# THE kind BUG (crossplane-configurations#232). sthings.container.kind ignores
# `cluster_name` and names the cluster from `kind_cluster_name`, defaulting it to
# `dev` — so the XR's identity never reached the cluster, and the Cni child then
# aimed cilium at `<clusterName>-control-plane`, a container that never existed.
test_kind_gets_its_cluster_name_in_the_var_the_play_reads = lambda {
    _spec = {provider = "proxmox", distribution = "kind", size = "medium", clusterName = "kindstack-test"}
    _d = l.distributionRun("c", "ns", _spec, "10.0.0.1")
    assert "kind_cluster_name+-kindstack-test" in _d.spec.ansibleVarsFile
    # cluster_name stays: the upload stage uses it as the Vault secret name.
    assert "cluster_name+-kindstack-test" in _d.spec.ansibleVarsFile

    # BOTH stages, or the accidental agreement breaks: upload_kubeconfig_vault
    # derives kubeconfig_path from kind_cluster_name and would keep defaulting to
    # /home/sthings/.kube/dev while the cluster moved to the real name.
    _k = l.kubeconfigRun("c", "ns", _spec, "10.0.0.1")
    assert "kind_cluster_name+-kindstack-test" in _k.spec.ansibleVarsFile
    assert "cluster_name+-kindstack-test" in _k.spec.ansibleVarsFile
}

# The kind cluster name must equal the name the Cni child derives its
# k8sServiceHost from, or cilium deadlocks — that equality IS the fix, so assert
# it against the Platform child rather than trusting two separate constants.
test_kind_cluster_name_matches_the_platform_cluster_name = lambda {
    _spec = {provider = "proxmox", distribution = "kind", size = "medium", clusterName = "kindstack-test"}
    _p = l.platformChild("c", "ns", _spec, "")
    assert "kind_cluster_name+-{}".format(_p.spec.clusterName) in l.distributionRun("c", "ns", _spec, "10.0.0.1").spec.ansibleVarsFile
    # Same when clusterName is defaulted from the XR name.
    _bare = {provider = "proxmox", distribution = "kind", size = "medium"}
    assert "kind_cluster_name+-c" in l.distributionRun("c", "ns", _bare, "10.0.0.1").spec.ansibleVarsFile
    assert l.platformChild("c", "ns", _bare, "").spec.clusterName == "c"
}

# k3s takes the name through cluster_name, which every stage already carries; an
# alias there would emit a var no play reads.
test_k3s_gets_no_kind_cluster_name = lambda {
    _spec = {provider = "proxmox", distribution = "k3s", size = "medium", clusterName = "k1"}
    assert len([1 for v in l.distributionRun("c", "ns", _spec, "10.0.0.1").spec.ansibleVarsFile if v.startswith("kind_cluster_name")]) == 0
    assert len([1 for v in l.kubeconfigRun("c", "ns", _spec, "10.0.0.1").spec.ansibleVarsFile if v.startswith("kind_cluster_name")]) == 0
}

# runID is the supported way to force a deliberate re-run; it must reach BOTH
# derived names, because provider-kubernetes only creates a new PipelineRun for
# a new Object.
test_runid_suffixes_both_names = lambda {
    _r = l.distributionRun("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium", runIDs = {distribution = "2"}}, "10.0.0.1")
    assert _r.spec.pipelineRunName == "c-distribution-2"
    assert _r.spec.crossplaneObjectName == "c-distribution-2"

    # The composed-resource name must NOT move, or bumping runID would orphan
    # the previous child instead of replacing the run.
    assert _r.metadata.name == "c-distribution"
}

test_no_runid_keeps_the_plain_names = lambda {
    _r = l.distributionRun("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium"}, "10.0.0.1")
    assert _r.spec.pipelineRunName == "c-distribution"
}

# --- the platform child ----------------------------------------------------
# THE rule this whole thing exists to enforce: cni.enabled follows from the
# distribution, never from the user. A k3s role installs cilium itself; setting
# it by hand is how a cluster ends up with two CNIs.
test_platform_cni_follows_the_distribution = lambda {
    assert not l.platformChild("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium"}, "").spec.cni.enabled
    assert l.platformChild("c", "ns", {provider = "proxmox", distribution = "kind", size = "medium"}, "").spec.cni.enabled
}

test_user_cannot_override_cni_enabled = lambda {
    _r = l.platformChild("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium", platform = {
        cni = {enabled = True, chart = {version = "1.19.6"}}
    }}, "")
    # The user's enabled is discarded...
    assert not _r.spec.cni.enabled
    # ...but the rest of their cni block survives.
    assert _r.spec.cni.chart.version == "1.19.6"
}

test_platform_passthrough_and_derived_clusterName = lambda {
    _r = l.platformChild("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium", clusterName = "k1", platform = {
        fluxInit = {enabled = True}
    }}, "")
    assert _r.spec.clusterName == "k1"
    assert _r.spec.fluxInit.enabled
}

# --- teardown --------------------------------------------------------------
# `of` dies LAST, `by` dies first. Getting these backwards is the difference
# between an ordered teardown and Objects stuck on finalizers against a dead
# API server.
test_usage_protects_the_vm_from_the_platform = lambda {
    _u = l.usage("NativeProxmoxVM", "c-vm", "Platform", "c-platform", "platform-uses-vm", True, "c")
    assert _u.spec.of.kind == "NativeProxmoxVM"
    assert _u.spec.by.kind == "Platform"
    assert _u.spec.replayDeletion
}

test_usage_resolves_the_group_per_kind = lambda {
    """Every kind that reaches `of`, not just the one that once got it wrong.

    A wrong group here does not fail: the Usage is admitted, goes Ready, and
    points at a kind that does not exist, so it guards nothing and the teardown
    runs through unordered. Nothing observable says so — which is why all three
    VM kinds are pinned, not only the one that was fixed after the fact.
    """
    assert l.usage("NativeProxmoxVM", "a", "Platform", "b", "u", True, "c").spec.of.apiVersion == "resources.stuttgart-things.com/v1alpha1"
    assert l.usage("NativeVsphereVM", "a", "Platform", "b", "u", True, "c").spec.of.apiVersion == "resources.stuttgart-things.com/v1alpha1"
    assert l.usage("HarvesterVM", "a", "Platform", "b", "u", True, "c").spec.of.apiVersion == "resources.stuttgart-things.com/v1alpha1"
    assert l.usage("ClusterAccess", "a", "Platform", "b", "u", True, "c").spec.of.apiVersion == "config.stuttgart-things.com/v1alpha1"

    # The teardown guard points at the COMPOSITE, which lives in the same group
    # as ClusterAccess and Platform — so it needs no special case in the lambda.
    assert l.usage("ClusterStack", "a", "Platform", "b", "u", False, "c").spec.of.apiVersion == "config.stuttgart-things.com/v1alpha1"
}

# `by` was the weaker half: `of` at least had a kind list, `by` was a bare
# hardcoded config.* for every caller. It happens to be right for all three
# users today — a future `by` out of resources.* would have pointed nowhere,
# just as silently. Both sides read the same map now, so pin both.
test_usage_resolves_the_group_on_the_by_side_too = lambda {
    assert l.usage("ClusterStack", "a", "Platform", "b", "u", False, "c").spec.by.apiVersion == "config.stuttgart-things.com/v1alpha1"
    assert l.usage("ClusterAccess", "a", "ManagementPlane", "b", "u", True, "c").spec.by.apiVersion == "config.stuttgart-things.com/v1alpha1"

    # Not a shape main.k emits — it is the assertion that `by` is resolved at
    # all rather than assumed to be config.*.
    assert l.usage("Platform", "a", "HarvesterVM", "b", "u", True, "c").spec.by.apiVersion == "resources.stuttgart-things.com/v1alpha1"
}

# The coupling the two maps used to lack. A fourth provider entered in
# vmKindOf without a groupOf entry no longer renders a dud Usage — logic.k's
# top-level assert refuses to compile. This test covers the other half: that
# the kind the map promises is the kind vmChild actually builds, and that its
# group matches the VM's own apiVersion.
test_every_provider_kind_has_a_group_and_a_child = lambda {
    assert [_k for _p, _k in l.vmKindOf if _k not in l.groupOf] == []

    _built = [l.vmChild("c", "default", {provider = _p, clusterName = "c"}, cat.getSize("small")) for _p, _ in l.vmKindOf]
    _kinds = [_k for _, _k in l.vmKindOf]
    assert [_v.kind for _v in _built] == _kinds
    assert [_v.apiVersion for _v in _built] == [l.groupOf[_k] for _k in _kinds]
}

test_vm_kind_falls_back_to_proxmox = lambda {
    """Unknown or absent provider is proxmox — same as vmChild's else branch."""
    assert l.vmKind("proxmox") == "NativeProxmoxVM"
    assert l.vmKind("vsphere") == "NativeVsphereVM"
    assert l.vmKind("harvester") == "HarvesterVM"
    assert l.vmKind("openstack") == "NativeProxmoxVM"
    assert l.vmKind("") == "NativeProxmoxVM"
}

# The guard that makes a one-phase teardown impossible rather than silently
# lossy. replayDeletion MUST stay false on it: replay re-issues a blocked delete
# once the blocker is gone, which is convenient for a child and dangerous for
# the whole stack — an abandoned `kubectl delete` would turn a later, unrelated
# `platformEnabled: false` into a surprise teardown of the entire cluster.
test_stack_guard_does_not_replay_deletion = lambda {
    _g = l.usage("ClusterStack", "c", "Platform", "c-platform", "stack-uses-platform", False, "c")
    assert _g.spec.of.kind == "ClusterStack"
    assert _g.spec.of.resourceRef.name == "c"
    assert _g.spec.by.kind == "Platform"
    assert not _g.spec.replayDeletion
}

# --- the kubeconfigs Vault -------------------------------------------------
# The name must be EMITTED, not left to ansible-run's default: which Vault the
# upload authenticates against is this module's decision, and an unset field
# would follow a downstream default change silently.
#
# The value is `vault` — the fleet's vault-vsphere credential, which owns the
# kubeconfigs KV mount. Until 0.4.1 this asserted `vault-kubeconfigs`, a Secret
# nothing has ever created: sops-git-secrets names a Secret from metadata.name
# inside its blob, so that name required a fourth blob duplicating a credential
# already present as `vault` (sha256-identical on kind3, 2026-08-12). The upload
# failed with "failed to determine alias name from login request" on every fresh
# machinery cluster until someone hand-made the alias.
test_kubeconfig_run_targets_the_kubeconfigs_vault = lambda {
    _r = l.kubeconfigRun("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium"}, "10.0.0.1")
    assert _r.spec.vaultSecretName == "vault"
}

# The ClusterAccess side keeps the name `vault-kubeconfigs`, and that is not an
# oversight: it is a ClusterProviderConfig emitted by the provider-kubeconfig-vault
# chart, not a Secret. Asserted next to the change above so nobody "harmonises"
# the two names in either direction.
test_cluster_access_provider_config_is_not_the_secret_name = lambda {
    _a = l.clusterAccess("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium"})
    assert _a.spec.kubeconfigProviderConfigRef == "vault-kubeconfigs"
    _r = l.kubeconfigRun("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium"}, "10.0.0.1")
    assert _r.spec.vaultSecretName != _a.spec.kubeconfigProviderConfigRef
}

test_kubeconfig_vault_secret_is_overridable = lambda {
    _r = l.kubeconfigRun("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium", kubeconfig = {vaultSecretName = "other-vault"}}, "10.0.0.1")
    assert _r.spec.vaultSecretName == "other-vault"
}

# The distribution run talks to no Vault, so it must not carry a secret name at
# all — an unset field keeps the rendered params byte-identical to before.
test_distribution_run_has_no_vault_secret = lambda {
    _r = l.distributionRun("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium"}, "10.0.0.1")
    assert "vaultSecretName" not in _r.spec
}

# A re-run must not spread. Bumping one stage's id renames that stage only —
# the first live build proved the alternative: a single global runID re-ran the
# k3s install while repairing the kubeconfig upload.
test_runid_is_per_stage = lambda {
    _spec = {provider = "proxmox", distribution = "k3s", size = "medium", runIDs = {kubeconfig = "3"}}
    assert l.kubeconfigRun("c", "ns", _spec, "10.0.0.1").spec.pipelineRunName == "c-kubeconfig-3"
    assert l.distributionRun("c", "ns", _spec, "10.0.0.1").spec.pipelineRunName == "c-distribution"
}

test_runid_lookup_tolerates_missing_stage = lambda {
    assert l.runIDFor({}, "distribution") == ""
    assert l.runIDFor({
        runIDs = {kubeconfig = "1"}
    }, "distribution") == ""
}

# The catalog's version pins must actually reach the rendered run. A pin nobody
# passes through is decoration — and this is the drift #186 was about.
test_distribution_run_carries_the_version_pins = lambda {
    _r = l.distributionRun("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium"}, "10.0.0.1")
    assert "k3s_k8s_version+-1.35.1" in _r.spec.ansibleVarsFile
    assert "k3s_release_kind+-k3s1" in _r.spec.ansibleVarsFile
}

# --- per-stage ansible overrides -------------------------------------------
# The shared list reaches every stage; a stage entry is merged OVER it. Without
# this, pinning a collection for the base-OS stage silently replaced the set the
# k3s stage needed -- on the first live build that forced restating sthings-rke
# in order to bump sthings-baseos.
test_stage_overrides_merge_over_the_shared_ansible_block = lambda {
    _spec = {
        provider = "proxmox"
        distribution = "k3s"
        size = "medium"
        ansible = {
            extraCollections = ["shared:1"]
            pipelineNamespace = "tekton-ci"
            stages = {
                baseos = {extraCollections = ["baseos:2"]}
            }
        }
    }
    # the base-OS stage sees its own list...
    assert l.vmChild("c", "ns", _spec, cat.getSize("small")).spec.ansible.extraCollections == ["baseos:2"]
    # ...the distribution stage still sees the shared one...
    assert l.distributionRun("c", "ns", _spec, "10.0.0.1").spec.ansibleExtraCollections == ["shared:1"]
    # ...and unrelated shared keys survive the merge.
    assert l.distributionRun("c", "ns", _spec, "10.0.0.1").spec.namespace == "tekton-ci"
}

# extraPlaybooks on the base-OS stage run after setup, never instead of it, and
# reach no other stage.
test_baseos_extra_playbooks_are_appended_after_setup = lambda {
    _spec = {
        provider = "vsphere"
        distribution = "rancher-k3s"
        size = "medium"
        ansible = {
            stages = {
                baseos = {
                    extraPlaybooks = ["sthings.baseos.dns_zones"]
                    extraVars = ['dns_forward_zones+-[{"zone": "4sthings.tiab.ssc.sva.de", "server": "10.100.136.115"}]']
                }
            }
        }
    }
    _a = l.vmChild("c", "ns", _spec, cat.getSize("small")).spec.ansible
    assert _a.playbooks == ["sthings.baseos.setup", "sthings.baseos.dns_zones"]
    assert 'dns_forward_zones+-[{"zone": "4sthings.tiab.ssc.sva.de", "server": "10.100.136.115"}]' in _a.varsFile
}

test_baseos_runs_only_setup_by_default = lambda {
    _a = l.vmChild("c", "ns", {provider = "vsphere", distribution = "k3s", size = "medium"}, cat.getSize("small")).spec.ansible
    assert _a.playbooks == ["sthings.baseos.setup"]
}

test_no_stage_overrides_keeps_the_shared_list_everywhere = lambda {
    _spec = {provider = "proxmox", distribution = "k3s", size = "medium", ansible = {extraCollections = ["only:1"]}}
    assert l.vmChild("c", "ns", _spec, cat.getSize("small")).spec.ansible.extraCollections == ["only:1"]
    assert l.kubeconfigRun("c", "ns", _spec, "10.0.0.1").spec.ansibleExtraCollections == ["only:1"]
}

# --- the hostname floor ----------------------------------------------------
# vm_hostname needs sthings-baseos >= 26.5.695. On an older set it is silently
# ignored, so this is a knob rather than a hard-wire -- a fleet on an older pin
# can turn it off and know why, instead of wondering why the hostname is unset.
test_hostname_var_is_set_by_default = lambda {
    _r = l.vmChild("c", "ns", {provider = "proxmox", distribution = "k3s", size = "medium", clusterName = "k1"}, cat.getSize("small"))
    assert "vm_hostname+-k1" in _r.spec.ansible.varsFile
}

test_hostname_var_can_be_turned_off = lambda {
    _spec = {provider = "proxmox", distribution = "k3s", size = "medium", clusterName = "k1", ansible = {setHostname = False}}
    _r = l.vmChild("c", "ns", _spec, cat.getSize("small"))
    assert len([v for v in _r.spec.ansible.varsFile if "vm_hostname" in v]) == 0
    # the other base-OS vars must survive
    assert "manage_filesystem+-true" in _r.spec.ansible.varsFile
}

# Regression: `|` unifies rather than overrides, so a key holding a LIST on both
# sides raised "conflicting values on the attribute extraCollections" — but only
# when rendering a real XR, not with the literal dicts the other tests use.
# Asserting the winning value is not enough; the merge must not raise at all.
test_stage_override_replaces_a_list_without_conflict = lambda {
    _spec = {
        provider = "proxmox"
        distribution = "k3s"
        size = "medium"
        ansible = {
            extraCollections = ["shared:1", "shared:2"]
            extraVars = ["a+-1"]
            stages = {
                distribution = {extraCollections = ["dist:1"]}
            }
        }
    }
    _d = l.stageAnsible(_spec, "distribution")
    assert _d.extraCollections == ["dist:1"]
    assert _d.extraVars == ["a+-1"]
}

# --- the API endpoint (#171) -----------------------------------------------
# Every Platform in the fleet states vaultIssuer.kubernetesHost by hand today --
# a copied node IP that goes stale the moment the machine is rebuilt, with
# nothing noticing until an issuer breaks. ClusterAccess discovers it, so derive
# it. This does NOT make the endpoint highly available; it removes the
# hand-copied value, not the single point of failure.
test_kubernetes_host_is_derived_when_unset = lambda {
    _spec = {provider = "proxmox", distribution = "k3s", size = "medium", platform = {
        vaultIssuer = {enabled = True, pkiRole = "sthings-vsphere"}
    }}
    _r = l.platformChild("c", "ns", _spec, "https://10.0.0.9:6443")
    assert _r.spec.vaultIssuer.kubernetesHost == "https://10.0.0.9:6443"
    # the rest of the user's block survives
    assert _r.spec.vaultIssuer.pkiRole == "sthings-vsphere"
}

# An explicit value may deliberately differ -- a VIP or a load balancer in front
# of the API. Deriving over it would silently undo that.
test_explicit_kubernetes_host_wins = lambda {
    _spec = {provider = "proxmox", distribution = "k3s", size = "medium", platform = {
        vaultIssuer = {enabled = True, kubernetesHost = "https://api.example.com:6443"}
    }}
    _r = l.platformChild("c", "ns", _spec, "https://10.0.0.9:6443")
    assert _r.spec.vaultIssuer.kubernetesHost == "https://api.example.com:6443"
}

test_no_vault_issuer_means_no_injection = lambda {
    _spec = {provider = "proxmox", distribution = "k3s", size = "medium", platform = {
        fluxInit = {enabled = True}
    }}
    _r = l.platformChild("c", "ns", _spec, "https://10.0.0.9:6443")
    assert "vaultIssuer" not in _r.spec
}

# No endpoint discovered yet (ClusterAccess not ready) must not inject an empty
# host -- that would be worse than leaving it unset.
test_no_endpoint_means_no_injection = lambda {
    _spec = {provider = "proxmox", distribution = "k3s", size = "medium", platform = {
        vaultIssuer = {enabled = True}
    }}
    _r = l.platformChild("c", "ns", _spec, "")
    assert "kubernetesHost" not in _r.spec.vaultIssuer
}

test_platform_domain_is_lifted = lambda {
    _plat = {
        status = {
            components = {
                ipReservation = {domain = "u26-rke2-1.sthings-vsphere.labul.sva.de"}
            }
        }
    }
    assert l.platformDomain(_plat) == "u26-rke2-1.sthings-vsphere.labul.sva.de"
}

# Every shape that means "no domain yet" must yield "", so the caller can omit
# the field. A blank domain substituted into a Gateway hostname or a certificate
# renders as a valid-looking empty value — worse than an absent one.
test_platform_domain_absent_is_empty = lambda {
    assert l.platformDomain({}) == ""
    assert l.platformDomain({
        status = {}
    }) == ""
    assert l.platformDomain({
        status = {
            components = {}
        }
    }) == ""
    assert l.platformDomain({
        status = {
            components = {
                ipReservation = {enabled = False}
            }
        }
    }) == ""
}

# The ManagementPlane child passes through verbatim and gets only clusterName
# added — the one thing this Composition knows and the user should not repeat.
test_management_plane_child_passes_through = lambda {
    _spec = {clusterName = "mgmt-1", managementPlane = {profile = "machinery", clusterAdminRbac = True}}
    _c = l.managementPlaneChild("stack-1", "default", _spec)
    assert _c.kind == "ManagementPlane"
    assert _c.metadata.name == "stack-1-management-plane"
    assert _c.metadata.namespace == "default"
    assert _c.spec.profile == "machinery", "arbitrary keys reach the child untouched"
    assert _c.spec.clusterAdminRbac
    assert _c.spec.clusterName == "mgmt-1"
}

# clusterName falls back to the stack's own name, matching platformChild.
test_management_plane_child_defaults_cluster_name = lambda {
    _c = l.managementPlaneChild("stack-1", "default", {})
    assert _c.spec.clusterName == "stack-1"
}

# A clusterName inside the passthrough block must not win over the Composition's
# — it is the one field this layer owns, and two sources would let a child point
# at a different cluster than the stack that built it.
test_management_plane_child_ignores_a_passed_cluster_name = lambda {
    _spec = {clusterName = "right", managementPlane = {clusterName = "wrong"}}
    _c = l.managementPlaneChild("stack-1", "default", _spec)
    assert _c.spec.clusterName == "right"
}

# --- Usage object names must be namespace-unique ----------------------------

# THE bug this guards. Until 0.7.0 the Usage was named after its label alone —
# `access-uses-vm`, `platform-uses-vm`, … — with no cluster in it, while every
# resource it REFERENCES carried the cluster name. So the first ClusterStack in
# a namespace owned those object names and every later one failed to apply:
#
#   Usage.protection.crossplane.io "access-uses-vm" is invalid:
#   metadata.ownerReferences: Invalid value: [... ClusterStack "<the-first>"]
#
# Kubernetes refuses a second controller owner. The later stack then sits at
# Synced=False indefinitely while its own status.ready still says true, so it
# reads as finished — which is how one went 26 hours unnoticed on kind3.
test_usage_object_name_carries_the_cluster = lambda {
    _a = l.usage("NativeProxmoxVM", "a-vm", "ClusterAccess", "a-access", "access-uses-vm", True, "a")
    _b = l.usage("NativeProxmoxVM", "b-vm", "ClusterAccess", "b-access", "access-uses-vm", True, "b")
    assert _a.metadata.name != _b.metadata.name, "two clusters must not collide on one object"
    assert _a.metadata.name == "a-access-uses-vm"
    assert _b.metadata.name == "b-access-uses-vm"
}

# The label stays the composition-resource-name. It identifies the Usage WITHIN
# the composition, so renaming the object must not renumber it — otherwise
# every existing stack would churn its resource identity on upgrade.
test_composition_resource_name_is_unprefixed = lambda {
    _u = l.usage("NativeProxmoxVM", "a-vm", "ClusterAccess", "a-access", "access-uses-vm", True, "a")
    assert _u.metadata.annotations["krm.kcl.dev/composition-resource-name"] == "access-uses-vm"
}

# All five labels, not just the one that was caught. `prefix` is a required
# positional argument now, so no call site can omit it — this covers the other
# half: that each label yields a distinct, cluster-scoped object name.
test_every_usage_label_is_prefixed = lambda {
    _labels = ["platform-uses-vm", "platform-uses-access", "access-uses-vm", "stack-uses-platform", "mgmt-uses-vm", "mgmt-uses-access", "stack-uses-mgmt"]
    _names = [l.usage("NativeProxmoxVM", "zeta-vm", "Platform", "zeta-platform", lb, True, "zeta").metadata.name for lb in _labels]
    assert all n in _names {n.startswith("zeta-")}, "every Usage object name carries the cluster"
    assert len(_names) == len({n: True for n in _names}), "and they stay distinct from each other"
}

# extraVars must reach EVERY stage, not just the two that happened to be wired.
# It was missing from kubeconfigRun, so an override aimed at the upload — the
# KV mount under secret_path_kubeconfig is the one people actually want to
# change — disappeared with no error anywhere: the XRD documents the field, the
# value is accepted, and the rendered varsFile simply does not carry it.
test_extra_vars_reach_the_kubeconfig_stage = lambda {
    _spec = {
        provider = "proxmox"
        distribution = "rke2"
        size = "medium"
        ansible = {
            stages = {
                kubeconfig = {extraVars = ["secret_path_kubeconfig+-cicd-kubeconfigs"]}
            }
        }
    }
    _vars = l.kubeconfigRun("c", "ns", _spec, "10.0.0.1").spec.ansibleVarsFile
    assert "secret_path_kubeconfig+-cicd-kubeconfigs" in _vars
    # the catalog's own vars survive alongside it
    assert "kubeconfig_path+-/etc/rancher/rke2/rke2.yaml" in _vars
}

# The shared block reaches the kubeconfig stage too, not only a per-stage one.
test_shared_extra_vars_reach_the_kubeconfig_stage = lambda {
    _spec = {
        provider = "proxmox"
        distribution = "rke2"
        size = "medium"
        ansible = {extraVars = ["shared_var+-1"]}
    }
    assert "shared_var+-1" in l.kubeconfigRun("c", "ns", _spec, "10.0.0.1").spec.ansibleVarsFile
}

test_read_ref_is_derived_from_the_upload_target = lambda {
    """providerConfigRef folgt vaultSecretName, wenn es nicht gesetzt ist.

    Bis 0.8.0 waren beide getrennte Felder mit Defaults, die nur zufaellig
    zusammenpassten. vaultSecretName: vault-infra gegen den Default
    vault-kubeconfigs (= vault-vsphere) liess den RemoteCluster im falschen
    Vault suchen; der Bau stand 40 Minuten, ohne dass eine Ressource darueber
    einen Fehler meldete. crossplane-configurations#336.
    """
    assert l.kubeconfigReadRef({}) == "vault-kubeconfigs"
    assert l.kubeconfigReadRef({vaultSecretName = "vault"}) == "vault-kubeconfigs"
    assert l.kubeconfigReadRef({vaultSecretName = "vault-infra"}) == "vault-kubeconfigs-infra"
    assert l.kubeconfigReadRef({vaultSecretName = "vault-labda"}) == "vault-kubeconfigs-labda"
}

test_labda_pair_needs_no_explicit_ref = lambda {
    """LabDA ohne providerConfigRef von Hand.

    Der Punkt des Map-Eintrags: ein LabDA-ClusterStack nennt nur
    vaultSecretName, und die Leseseite folgt. Wer hier von Hand nachhelfen
    muesste, koennte die beiden Seiten wieder auseinanderlaufen lassen -- der
    Fehler aus #336, der 40 Minuten gekostet hat, weil der ClusterStack dabei
    Ready=True bleibt.
    """
    _spec = {clusterName = "seed", kubeconfig = {vaultSecretName = "vault-labda"}}
    _a = l.clusterAccess("seed", "crossplane-system", _spec)
    assert _a.spec.kubeconfigProviderConfigRef == "vault-kubeconfigs-labda"
}

test_explicit_read_ref_still_wins = lambda {
    """Der Notausgang bleibt: eine Vault-Paarung, die die Map nicht kennt."""
    assert l.kubeconfigReadRef({vaultSecretName = "vault-infra", providerConfigRef = "sonderfall"}) == "sonderfall"
    assert l.kubeconfigReadRef({providerConfigRef = "sonderfall"}) == "sonderfall"
}

test_unknown_upload_target_falls_back_instead_of_guessing = lambda {
    """Unbekanntes vaultSecretName -> historischer Default, nicht geraten.

    Weiterraten hiesse, Namen zu erfinden; die XRD lehnt stattdessen die zwei
    Kombinationen ab, von denen wir wissen, dass sie falsch sind.
    """
    assert l.kubeconfigReadRef({vaultSecretName = "vault-irgendwas"}) == "vault-kubeconfigs"
}

test_access_xr_carries_the_derived_ref = lambda {
    """Und es kommt auch wirklich an der ClusterAccess-XR an."""
    _a = l.clusterAccess("c", "default", {clusterName = "c", kubeconfig = {vaultSecretName = "vault-infra"}})
    assert _a.spec.kubeconfigProviderConfigRef == "vault-kubeconfigs-infra"
}

test_harvester_vm_is_composed_with_its_own_shape = lambda {
    """Harvester ist nicht nur ein anderer Name — die Form ist anders.

    Boot-Disk als eigenes PVC, cpu als Objekt, Speicher als Quantity-String,
    cloud-init mit Pflichtfeldern. crossplane-configurations#258 Block B.
    """
    _v = l.vmChild("c1", "default", {provider = "harvester", clusterName = "c1"}, cat.getSize("medium"))
    assert _v.kind == "HarvesterVM"
    assert _v.apiVersion == "resources.stuttgart-things.com/v1alpha1"
    assert _v.spec.volume.pvcName == "c1-disk-0"
    assert _v.spec.volume.storage == "64Gi"
    assert _v.spec.vm.cpu.cores == 4
    assert _v.spec.vm.resources.cpu == "4"
    assert _v.spec.vm.resources.memory == "8192Mi"
    assert _v.spec.cloudInit.vmName == "c1"
    assert _v.spec.cloudInit.hostname == "c1"
}

test_harvester_switches_ansible_on = lambda {
    """ansible.enabled ist bei HarvesterVM per Default FALSE.

    Bliebe es aus, kaeme die VM nackt hoch — kein Base-OS, kein Kubernetes —
    und der ClusterStack wartete ewig auf eine Stufe, die nie emittiert wurde.
    """
    _v = l.vmChild("c1", "default", {provider = "harvester", clusterName = "c1"}, cat.getSize("medium"))
    assert _v.spec.ansible.enabled == True
}

test_harvester_usage_points_at_the_right_group = lambda {
    """Die Usage muss resources.* sagen, nicht config.*.

    Ein falscher apiVersion faellt nicht auf: die Usage entsteht, zeigt auf ein
    kind, das es nicht gibt, und schuetzt still gar nichts.
    """
    _u = l.usage("HarvesterVM", "c1-vm", "ClusterAccess", "c1-access", "access-uses-vm", True, "c1")
    assert _u.spec.of.apiVersion == "resources.stuttgart-things.com/v1alpha1"
    assert _u.spec.of.kind == "HarvesterVM"
}

test_proxmox_stays_the_default = lambda {
    """Ein unbekannter oder fehlender provider bleibt proxmox."""
    _v = l.vmChild("c1", "default", {clusterName = "c1"}, cat.getSize("small"))
    assert _v.kind == "NativeProxmoxVM"
}

# --- the rancher path ------------------------------------------------------
_rancherSpec = {
    provider = "proxmox"
    distribution = "rancher-rke2"
    clusterName = "rke2-1"
    kubeconfig = {vaultSecretName = "vault-infra-kubeconfig-writer"}
    rancher = {
        environmentConfig = "rancher-join-test"
        argocd = {register = True}
    }
}

test_rancher_child_is_a_ranchercluster = lambda {
    _c = l.rancherChild("rke2-1", "default", _rancherSpec)
    assert _c.kind == "RancherCluster"
    assert _c.metadata.name == "rke2-1-rancher"
    assert _c.metadata.namespace == "default"
    assert _c.spec.name == "rke2-1"
    # Passthrough: whatever the caller puts under spec.rancher reaches the child.
    assert _c.spec.environmentConfig == "rancher-join-test"
    assert _c.spec.argocd.register == True
}

# The registration command has to land where ansible-run reads it: the
# PipelineRun's namespace, not next to the XR.
test_rancher_child_publishes_the_node_command_where_ansible_reads_it = lambda {
    _c = l.rancherChild("rke2-1", "default", _rancherSpec)
    assert _c.spec.nodeRegistration.publish == True
    assert _c.spec.nodeRegistration.secretNamespace == "tekton-ci"
}

# The catalog keeps rke2 out of the network; the XR can still override one key.
test_rancher_child_takes_machine_global_config_from_the_catalog = lambda {
    _c = l.rancherChild("rke2-1", "default", _rancherSpec)
    assert _c.spec.machineGlobalConfig["cni"] == "none"
    assert _c.spec.machineGlobalConfig["disable-kube-proxy"] == True
    assert _c.spec.machineGlobalConfig["ingress-controller"] == "none"

    _o = l.rancherChild("rke2-1", "default", _rancherSpec | {
        rancher = {
            machineGlobalConfig = {"ingress-controller" = "traefik"}
        }
    })
    assert _o.spec.machineGlobalConfig["ingress-controller"] == "traefik"
    assert _o.spec.machineGlobalConfig["cni"] == "none"
}

# k3s's local-path is a default StorageClass; with a storage platform next to
# it there were two (labda-rancher-2). Switched off only when something else
# brings storage — a cluster with none keeps local-path.
_k3sSpec = _rancherSpec | {distribution = "rancher-k3s"}

test_k3s_keeps_local_storage_without_a_storage_platform = lambda {
    _c = l.rancherChild("k3s-1", "default", _k3sSpec)
    assert _c.spec.machineGlobalConfig.disable == ["traefik", "servicelb"]
}

test_k3s_drops_local_storage_with_the_openebs_profile = lambda {
    _c = l.rancherChild("k3s-1", "default", _k3sSpec | {profiles = ["network", "storage-openebs"]})
    assert _c.spec.machineGlobalConfig.disable == ["traefik", "servicelb", "local-storage"]
    # The rest of the catalog's set survives the rewrite of `disable`.
    assert _c.spec.machineGlobalConfig["flannel-backend"] == "none"
    assert _c.spec.machineGlobalConfig["disable-kube-proxy"] == True
}

test_k3s_drops_local_storage_with_the_openebs_app = lambda {
    _c = l.rancherChild("k3s-1", "default", _k3sSpec | {
        platform = {
            apps = {
                openebs = {enabled = True}
            }
        }
    })
    assert "local-storage" in _c.spec.machineGlobalConfig.disable
    _off = l.rancherChild("k3s-1", "default", _k3sSpec | {
        platform = {
            apps = {
                openebs = {enabled = False}
            }
        }
    })
    assert "local-storage" not in _off.spec.machineGlobalConfig.disable
}

test_k3s_local_storage_respects_an_xr_disable = lambda {
    _c = l.rancherChild("k3s-1", "default", _k3sSpec | {
        profiles = ["storage-openebs"]
        rancher = {
            machineGlobalConfig = {disable = ["traefik", "local-storage"]}
        }
    })
    # Already there: not added twice.
    assert _c.spec.machineGlobalConfig.disable == ["traefik", "local-storage"]
}

test_rke2_is_untouched_by_the_local_storage_rule = lambda {
    _c = l.rancherChild("rke2-1", "default", _rancherSpec | {profiles = ["storage-openebs"]})
    assert "local-storage" not in (_c.spec.machineGlobalConfig?.disable or [])
}

# The k3s twin, end to end through the logic rather than only in the catalog:
# whichever rancher entry is named, its OWN keys reach the RancherCluster. The
# rke2 keys on a k3s server are ignored in silence, which left flannel running
# and cilium unable to create its vxlan device (kcl#282).
test_rancher_child_uses_the_k3s_keys_for_rancher_k3s = lambda {
    _s = _rancherSpec | {distribution = "rancher-k3s"}
    _c = l.rancherChild("k3s-1", "default", _s)
    _m = _c.spec.machineGlobalConfig
    assert _m["flannel-backend"] == "none"
    assert _m["disable-network-policy"] == True
    assert _m["disable-kube-proxy"] == True
    assert "traefik" in _m["disable"]
    assert "cni" not in _m
}

# Both rancher entries take the rancher path, which is decided by the
# provisioner and not by the name.
test_rancher_k3s_is_a_rancher_provisioner = lambda {
    assert l.kubeconfigLifecycleEnabled({distribution = "rancher-k3s"}) == True
    _s = _rancherSpec | {distribution = "rancher-k3s"}
    _j = l.joinRun("k3s-1", "default", _s, "10.31.102.147", "k3s-1-node-command")
    assert _j.spec.ansiblePlaybooks == ["sthings.rke.rancher_register"]
    assert "rancher_kubeconfig_path+-" in _j.spec.ansibleVarsFile
}

# One stage, not two: the play registers the node AND uploads the kubeconfig.
test_join_run_registers_and_uploads = lambda {
    _j = l.joinRun("rke2-1", "default", _rancherSpec, "10.31.102.147", "rke2-1-node-command")
    assert _j.kind == "AnsibleRun"
    assert _j.metadata.name == "rke2-1-join"
    assert _j.spec.ansiblePlaybooks == ["sthings.rke.rancher_register"]
    assert "rancher_upload_kubeconfig+-true" in _j.spec.ansibleVarsFile

    # EMPTY ON PURPOSE, and asserted rather than dropped: the catalog stopped
    # pinning /etc/rancher/rke2/rke2.yaml (catalog 0.8.1, kcl#277) because a
    # custom node runs the distribution of the cluster it joins - the same
    # registration command installs k3s or rke2 - and the play detects the
    # path instead. The var still has to REACH the play: without it the play
    # falls back to whatever its own default is, which is the guess this was
    # meant to remove. So check that it arrives, and that it arrives empty.
    assert "rancher_kubeconfig_path+-" in _j.spec.ansibleVarsFile
    assert "rancher_kubeconfig_path+-/etc/rancher/rke2/rke2.yaml" not in _j.spec.ansibleVarsFile
    assert "cluster_name+-rke2-1" in _j.spec.ansibleVarsFile
}

# The command carries a token, so it travels as an env Secret — varsFile lands
# in a ConfigMap.
test_join_run_takes_the_command_from_the_environment = lambda {
    _j = l.joinRun("rke2-1", "default", _rancherSpec, "10.31.102.147", "rke2-1-node-command")
    assert _j.spec.extraEnvSecretName == "rke2-1-node-command"
    assert _j.spec.vaultSecretName == "vault-infra-kubeconfig-writer"
}

# Every other stage keeps its params byte-identical — extraEnvSecretName is
# emitted only when non-empty.
test_other_stages_have_no_extra_env_secret = lambda {
    _d = l.distributionRun("k3s-1", "default", {distribution = "k3s"}, "10.0.0.1")
    assert "extraEnvSecretName" not in _d.spec
}

# The writer approle writes to the infra vault; reading the entry back has to
# go through that vault's read config, not the default one.
test_writer_secret_reads_back_through_the_infra_vault = lambda {
    assert l.kubeconfigReadRef({vaultSecretName = "vault-infra-kubeconfig-writer"}) == "vault-kubeconfigs-infra"
}

# Cluster-shape facts come from the catalog; the caller can still override one.
test_platform_cni_defaults_come_from_the_catalog = lambda {
    _p = l.platformChild("rke2-1", "default", _rancherSpec, "https://10.31.102.147:6443")
    assert _p.spec.cni.enabled == True
    assert _p.spec.cni.cilium.k8sServiceHost == "127.0.0.1"
    assert _p.spec.cni.gatewayAPI.enabled == True

    _o = l.platformChild("rke2-1", "default", _rancherSpec | {
        platform = {
            cni = {
                cilium = {k8sServiceHost = "10.31.102.9"}
            }
        }
    }, "https://10.31.102.147:6443")
    assert _o.spec.cni.cilium.k8sServiceHost == "10.31.102.9"
}

# A distribution that installs its own CNI gets neither the component nor the
# defaults — two CNIs is the failure this rule exists to prevent.
test_self_cni_distributions_get_no_defaults = lambda {
    _p = l.platformChild("k3s-1", "default", {distribution = "k3s", platform = {}}, "")
    assert _p.spec.cni.enabled == False
    assert "cilium" not in _p.spec.cni
}

# --- who owns the Vault entry ----------------------------------------------
_lifecycleSpec = _rancherSpec | {
    kubeconfig = {
        vaultSecretName = "vault-infra-kubeconfig-writer"
        lifecycle = {vaultAddr = "https://vault.infra.example"}
    }
}

# On by default where the entry is new (rancher); off where turning it on would
# change the teardown of clusters that already exist (ansible).
test_kubeconfig_lifecycle_default_follows_the_provisioner = lambda {
    assert l.kubeconfigLifecycleEnabled({distribution = "rancher-rke2"}) == True
    assert l.kubeconfigLifecycleEnabled({distribution = "k3s"}) == False
}

test_kubeconfig_lifecycle_explicit_wins_both_ways = lambda {
    assert l.kubeconfigLifecycleEnabled({distribution = "rancher-rke2", kubeconfig = {
        lifecycle = {enabled = False}
    }}) == False
    assert l.kubeconfigLifecycleEnabled({distribution = "k3s", kubeconfig = {
        lifecycle = {enabled = True}
    }}) == True
}

# Values travel as Workspace vars, so the module stays a constant and a cluster
# name never lands inside a quoted HCL literal.
test_kubeconfig_workspace_passes_values_as_vars = lambda {
    _w = l.kubeconfigWorkspace("rke2-1", "default", _lifecycleSpec)
    assert _w.kind == "Workspace"
    assert _w.metadata.name == "rke2-1-kubeconfig-vault"
    _vars = {v.key: v.value for v in _w.spec.forProvider.vars}
    assert _vars["vault_addr"] == "https://vault.infra.example"
    assert _vars["metadata_path"] == "kubeconfigs/metadata/rke2-1"
    assert _vars["cluster_name"] == "rke2-1"
}

# The writer approle, in the tfvars shape the vault provider's auth_login reads.
test_kubeconfig_workspace_uses_the_writer_credential = lambda {
    _w = l.kubeconfigWorkspace("rke2-1", "default", _lifecycleSpec)
    _f = _w.spec.forProvider.varFiles[0]
    assert _f.source == "SecretKey"
    assert _f.format == "HCL"
    assert _f.secretKeyRef.name == "vault-kubeconfig-writer"
    assert _f.secretKeyRef.key == "terraform.tfvars"
}

# It owns the ENTRY, not its content: the path is the metadata one (deleting it
# removes every version) and reads are off, because a GET there returns a
# different shape than the POST takes.
test_kubeconfig_workspace_owns_the_entry_not_the_secret = lambda {
    _w = l.kubeconfigWorkspace("rke2-1", "default", _lifecycleSpec)
    _m = _w.spec.forProvider.module
    assert "vault_generic_endpoint" in _m
    assert "disable_read         = true" in _m
    assert "custom_metadata" in _m
    # No data write: the join play owns kubeconfigs/data/<cluster>.
    assert "kubeconfigs/data" not in _m
}

# The vault path override the ansible path already uses applies here too.
test_kubeconfig_workspace_follows_an_overridden_vault_path = lambda {
    _w = l.kubeconfigWorkspace("rke2-1", "default", _lifecycleSpec | {
        kubeconfig = {
            vaultPath = "clusters/rke2-1"
            lifecycle = {vaultAddr = "https://vault.infra.example", mount = "kubeconfigs"}
        }
    })
    _vars = {v.key: v.value for v in _w.spec.forProvider.vars}
    assert _vars["metadata_path"] == "kubeconfigs/metadata/clusters/rke2-1"
}

# --- the clusterscope reader (harvester#753) --------------------------------
# Shaped like app-dev-hv: lifecycle on with the platform OpenBao, nothing about
# clusterscope. That order must not grow a Workspace from a module bump.
_appDevHvLike = {
    provider = "harvester"
    distribution = "rancher-k3s"
    clusterName = "app-dev-hv"
    kubeconfig = {
        lifecycle = {vaultAddr = "https://openbao.platform.sthings.lab"}
    }
}

_readerSpec = _appDevHvLike | {
    clusterscope = {
        reader = {enabled = True}
    }
}

test_clusterscope_reader_is_off_by_default = lambda {
    assert l.clusterscopeReaderEnabled(_appDevHvLike) == False
    assert l.clusterscopeReaderEnabled({distribution = "rancher-rke2"}) == False
    assert l.clusterscopeReaderEnabled(_appDevHvLike | {
        clusterscope = {
            reader = {enabled = False}
        }
    }) == False
    assert l.clusterscopeReaderEnabled(_readerSpec) == True
}

test_clusterscope_reader_workspace_passes_values_as_vars = lambda {
    _w = l.clusterscopeReaderWorkspace("app-dev-hv", "default", _readerSpec)
    assert _w.apiVersion == "opentofu.m.upbound.io/v1beta1"
    assert _w.kind == "Workspace"
    assert _w.metadata.name == "app-dev-hv-clusterscope-reader"
    assert _w.metadata.annotations["krm.kcl.dev/composition-resource-name"] == "clusterscope-reader"
    assert _w.spec.providerConfigRef == {name = "in-cluster", kind = "ClusterProviderConfig"}
    _vars = {v.key: v.value for v in _w.spec.forProvider.vars}
    # vaultAddr falls back to the kubeconfig lifecycle's: same OpenBao.
    assert _vars == {
        vault_addr = "https://openbao.platform.sthings.lab"
        admin_mount = "kubeconfigs"
        admin_path = "app-dev-hv"
        reader_mount = "clusterscope"
        reader_path = "app-dev-hv"
        cluster_name = "app-dev-hv"
        server = ""
    }
}

# The kubeconfig-writer AppRole, which machinery-fleet gives the
# write-clusterscope-kubeconfigs policy -- no second credential to render.
test_clusterscope_reader_workspace_uses_the_writer_credential = lambda {
    _f = l.clusterscopeReaderWorkspace("app-dev-hv", "default", _readerSpec).spec.forProvider.varFiles[0]
    assert _f.source == "SecretKey"
    assert _f.format == "HCL"
    assert _f.secretKeyRef == {name = "vault-kubeconfig-writer", key = "terraform.tfvars"}
}

test_clusterscope_reader_overrides_win = lambda {
    _w = l.clusterscopeReaderWorkspace("xr", "ns", _appDevHvLike | {
        kubeconfig = {
            vaultPath = "clusters/app-dev-hv"
            lifecycle = {vaultAddr = "https://openbao.platform.sthings.lab", mount = "kc"}
        }
        clusterscope = {
            reader = {
                enabled = True
                vaultAddr = "https://other.example"
                mount = "cs"
                entry = "app-dev"
                server = "https://10.0.0.5:6443"
                credentialSecret = "vault-clusterscope-writer"
                providerConfigName = "tofu"
            }
        }
    })
    _vars = {v.key: v.value for v in _w.spec.forProvider.vars}
    assert _vars["vault_addr"] == "https://other.example"
    assert _vars["admin_mount"] == "kc"
    assert _vars["admin_path"] == "clusters/app-dev-hv"
    assert _vars["reader_mount"] == "cs"
    assert _vars["reader_path"] == "app-dev"
    assert _vars["server"] == "https://10.0.0.5:6443"
    assert _vars["cluster_name"] == "app-dev-hv"
    assert _w.spec.forProvider.varFiles[0].secretKeyRef.name == "vault-clusterscope-writer"
    assert _w.spec.providerConfigRef.name == "tofu"
}

# The module is a constant: no value of the order is baked into the HCL, and it
# carries the seed script's rules -- read verbs only, never Secrets.
test_clusterscope_reader_module_is_a_constant_and_read_only = lambda {
    _m = l.clusterscopeReaderWorkspace("app-dev-hv", "default", _readerSpec).spec.forProvider.module
    assert "app-dev-hv" not in _m
    assert "openbao" not in _m
    assert '"secrets"' not in _m
    _forbidden = [v for v in ["create", "update", "patch", "delete", "escalate", "bind", "impersonate", "*"] if '"{}"'.format(v) in _m]
    assert _forbidden == [], "reader ClusterRole must not grant " + ", ".join(_forbidden)
    assert 'verbs      = ["get", "list", "watch"]' in _m
    assert "kubernetes.io/service-account-token" in _m
    assert "delete_all_versions = true" in _m
    assert '"managed-by" = "crossplane"' in _m
    # Nothing leaves TF state: no outputs that could reach a status.
    assert "output " not in _m
}

# Rendered the way function-kcl runs it, minus Crossplane: the HCL must not
# contain anything KCL interpolated (a stray `${` would have been eaten).
test_clusterscope_reader_module_survives_kcl_strings = lambda {
    _m = l.clusterscopeReaderWorkspace("app-dev-hv", "default", _readerSpec).spec.forProvider.module
    assert "kubernetes_secret_v1.token.data[\"token\"]" in _m
    assert "yamlencode(" in _m
}

test_clusterscope_reader_needs_a_vault = lambda {
    _spec = {clusterName = "c", distribution = "k3s", clusterscope = {
        reader = {enabled = True}
    }}
    assert l.clusterscopeReaderEnabled(_spec) == True
    _r = l.clusterscopeReader(_spec)
    assert (_r?.vaultAddr or "") == ""
}

test_clusterscope_reader_usage_groups_resolve = lambda {
    _u = l.usage("Workspace", "c-kubeconfig-vault", "Workspace", "c-clusterscope-reader", "csreader-uses-kubeconfig-vault", True, "c")
    assert _u.metadata.name == "c-csreader-uses-kubeconfig-vault"
    assert _u.spec.of.apiVersion == "opentofu.m.upbound.io/v1beta1"
    assert _u.spec.by.apiVersion == "opentofu.m.upbound.io/v1beta1"
    assert _u.spec.by.resourceRef.name == "c-clusterscope-reader"
}

# --- Argo CD labels: profiles, derived facts, overrides -----------------------
_rancherStack = {
    clusterName = "c6"
    distribution = "rancher-rke2"
    profiles = ["network", "security", "storage-openebs", "observability"]
    secretStores = ["homerun2-pr", "schmetterpause", "observability"]
    rancher = {
        argocd = {register = True, labels = {env = "LabUL"}, annotations = {"observability-platform.stuttgart-things.com/alert-webhook-url" = "https://omni/pitch/grafana"}}
    }
    platform = {
        vaultIssuer = {
            enabled = True
            vaultAddr = "https://vault.example"
            additionalAuths = [{name = "eso", boundServiceAccountNames = ["eso"], boundServiceAccountNamespaces = ["external-secrets"]}]
        }
        clusterSecrets = {enabled = True}
    }
}

test_profiles_merge_into_labels = lambda {
    _l = l.argocdBlock(_rancherStack).labels
    assert _l["network-platform"] == "true"
    assert _l["security-platform"] == "true"
    assert _l["storage-platform/longhorn"] == "false"
    assert _l["observability-platform"] == "true"
}

test_profile_annotations_merge = lambda {
    _a = l.argocdBlock(_rancherStack).annotations
    assert _a["observability-platform.stuttgart-things.com/storage-class"] == "openebs-hostpath"
}

# The facts test5 needed by hand, now derived.
test_vault_issuer_facts_are_derived = lambda {
    _b = l.argocdBlock(_rancherStack)
    assert _b.annotations["clusterbook.stuttgart-things.com/vault-server"] == "https://vault.example"
    assert _b.annotations["clusterbook.stuttgart-things.com/wildcard-issuer-name"] == "vault-pki-k8s"
    assert _b.labels["network-platform/cert-manager-vault-pki"] == "false"
}

test_secret_stores_open_the_stores_gate = lambda {
    _b = l.argocdBlock(_rancherStack)
    assert _b.annotations["external-secrets.stuttgart-things.com/kv-mounts"] == "homerun2-pr,schmetterpause,observability"
    assert _b.labels["security-platform/external-secrets-stores"] == "true"
}

test_cluster_secrets_open_the_observability_gate = lambda {
    _b = l.argocdBlock(_rancherStack)
    assert _b.labels["observability-platform.stuttgart-things.com/secrets-config"] == "true"
    assert _b.annotations["observability-platform.stuttgart-things.com/secret-store"] == "vault-observability"
    # never the cluster's own entry: the token is the pitcher's
    assert _b.annotations["observability-platform.stuttgart-things.com/alert-webhook-secret-key"] == "_omni-pitcher"
    # default entry name = cluster name, so no secret-key annotation
    assert "observability-platform.stuttgart-things.com/secret-key" not in _b.annotations
}

# The gate means "the entry exists": without clusterSecrets nobody writes it.
test_no_observability_gate_without_cluster_secrets = lambda {
    _s = {
        clusterName = "c6"
        secretStores = ["observability"]
        rancher = {
            argocd = {register = True}
        }
        platform = {
            vaultIssuer = {enabled = True, vaultAddr = "https://v", additionalAuths = [{name = "eso"}]}
        }
    }
    _b = l.argocdBlock(_s)
    assert "observability-platform.stuttgart-things.com/secrets-config" not in _b.labels
    assert _b.labels["security-platform/external-secrets-stores"] == "true"
}

# platformEnabled: false composes no Vault issuer, so nothing may claim one.
test_platform_disabled_derives_no_vault_facts = lambda {
    _s = {
        clusterName = "c6"
        platformEnabled = False
        rancher = {
            argocd = {register = True}
        }
        platform = {
            vaultIssuer = {enabled = True, vaultAddr = "https://v"}
        }
    }
    _b = l.argocdBlock(_s)
    assert "clusterbook.stuttgart-things.com/vault-server" not in _b.annotations
    assert "network-platform/cert-manager-vault-pki" not in _b.labels
}

# A hand-written value always wins over profile and derivation.
test_caller_labels_override_profiles_and_derivation = lambda {
    _s = {
        clusterName = "c6"
        profiles = ["security"]
        rancher = {
            argocd = {register = True, labels = {"security-platform" = "false", "network-platform/cert-manager-vault-pki" = "true"}}
        }
        platform = {
            vaultIssuer = {enabled = True, vaultAddr = "https://v"}
        }
    }
    _b = l.argocdBlock(_s)
    assert _b.labels["security-platform"] == "false"
    assert _b.labels["network-platform/cert-manager-vault-pki"] == "true"
    # untouched keys of the block pass through
    assert _b.register == True
}

# Later profiles win on a shared key, in list order.
test_later_profile_wins = lambda {
    _s = {clusterName = "c6", profiles = ["network", "storage-openebs"], rancher = {
        argocd = {register = True}
    }}
    _l = l.argocdBlock(_s).labels
    assert _l["network-platform"] == "true" and _l["storage-platform"] == "true"
}

test_rancher_child_carries_the_derived_block = lambda {
    _c = l.rancherChild("c6", "default", _rancherStack)
    assert _c.spec.argocd.labels["security-platform/external-secrets-stores"] == "true"
    assert _c.spec.argocd.labels.env == "LabUL"
}

# No argocd, no profiles, no stores: no argocd block at all, so existing
# RancherClusters see no diff.
test_rancher_child_without_argocd_has_no_block = lambda {
    _s = {clusterName = "c6", distribution = "rancher-rke2", rancher = {kubernetesVersion = "v1.36.4+rke2r1"}}
    _c = l.rancherChild("c6", "default", _s)
    assert "argocd" not in _c.spec
}

# A dict comprehension with a repeated key is an EvaluationError in KCL, so the
# merge has to pick the last value itself. No two catalog profiles share a key
# today — this pins the rule for when they do.
test_merge_last_wins_on_a_shared_key = lambda {
    _m = l.mergeLastWins([["a", "1"], ["b", "x"], ["a", "2"]])
    assert _m == {a = "2", b = "x"}
    assert l.mergeLastWins([]) == {}
}

# Found on rancher-join-test6: without auto-project no AppProject exists and
# every AppSet refuses its Applications. Registering implies it.
test_registering_derives_auto_project = lambda {
    assert l.argocdBlock(_rancherStack).labels["auto-project"] == "true"
    _s = {
        clusterName = "c6"
        rancher = {
            argocd = {register = False}
        }
        profiles = ["network"]
    }
    assert "auto-project" not in l.argocdBlock(_s).labels
}

# A caller can still opt out explicitly.
test_auto_project_can_be_overridden = lambda {
    _s = {clusterName = "c6", rancher = {
        argocd = {register = True, labels = {"auto-project" = "false"}}
    }}
    assert l.argocdBlock(_s).labels["auto-project"] == "false"
}

# Found tearing down rancher-join-test6: phase 1 sets platformEnabled: false on a
# stack that still lists secretStores. That must render (and derive nothing
# store-related), or Crossplane cannot remove the Platform and the teardown
# stops.
test_platform_disabled_with_secret_stores_still_renders = lambda {
    _s = {
        clusterName = "c6"
        platformEnabled = False
        secretStores = ["homerun2-pr", "observability"]
        rancher = {
            argocd = {register = True}
        }
        platform = {
            vaultIssuer = {enabled = True, vaultAddr = "https://v", additionalAuths = [{name = "eso"}]}
            clusterSecrets = {enabled = True}
        }
    }
    _b = l.argocdBlock(_s)
    assert "security-platform/external-secrets-stores" not in _b.labels
    assert "external-secrets.stuttgart-things.com/kv-mounts" not in _b.annotations
    assert "observability-platform.stuttgart-things.com/secrets-config" not in _b.labels
    # registration itself is unaffected
    assert _b.labels["auto-project"] == "true"
}

# --- Vault token policies derived in rancher mode ----------------------------
_labulEnv = {
    vault = {
        certManagerPolicies = ["pki-issue"]
        secretStores = {
            "homerun2-pr" = ["read-homerun2-pr"]
            schmetterpause = ["read-schmetterpause"]
            observability = ["read-observability-clusters"]
        }
    }
}

_rancherOrder = {
    clusterName = "c7"
    distribution = "rancher-rke2"
    environmentConfig = "labul"
    secretStores = ["homerun2-pr", "schmetterpause", "observability"]
    platform = {
        vaultIssuer = {enabled = True, vaultAddr = "https://v", pkiRole = "sthings-vsphere"}
        clusterSecrets = {enabled = True}
    }
}

# The order names stores; the Platform child carries the policies the
# environment maps them to — for cert-manager AND for the derived eso auth.
test_rancher_platform_gets_policies_from_the_environment = lambda {
    _vi = l.platformChild("c7", "default", _rancherOrder, "https://10.0.0.1:6443", _labulEnv).spec.vaultIssuer
    assert _vi.tokenPolicies == ["pki-issue"]
    _eso = [a for a in _vi.additionalAuths if a.name == "eso"]
    assert len(_eso) == 1
    assert _eso[0].tokenPolicies == ["read-homerun2-pr", "read-schmetterpause", "read-observability-clusters"]
    assert _eso[0].boundServiceAccountNames == ["eso"]
    assert _eso[0].boundServiceAccountNamespaces == ["external-secrets"]
    assert _eso[0].createServiceAccounts == True
    # the API endpoint derivation still applies on top
    assert _vi.kubernetesHost == "https://10.0.0.1:6443"
    # untouched fields pass through
    assert _vi.pkiRole == "sthings-vsphere"
}

# Two stores mapping to the same policy attach it once.
test_rancher_eso_policies_are_deduplicated = lambda {
    _env = {
        vault = {certManagerPolicies = ["pki-issue"], secretStores = {a = ["read-x", "read-shared"], b = ["read-shared"]}}
    }
    _o = {clusterName = "c7", distribution = "rancher-rke2", secretStores = ["a", "b"], platform = {
        vaultIssuer = {enabled = True}
    }}
    _eso = [x for x in l.platformChild("c7", "default", _o, "", _env).spec.vaultIssuer.additionalAuths if x.name == "eso"][0]
    assert _eso.tokenPolicies == ["read-x", "read-shared"]
}

# `{cluster}` in a mapped policy becomes the cluster's name: a policy per
# cluster from one environment mapping (0.34.0).
test_rancher_eso_policy_cluster_placeholder = lambda {
    _env = {
        vault = {certManagerPolicies = ["pki-issue"], secretStores = {a = ["read-x"], "minio-buckets" = ["minio-buckets-cluster-{cluster}"]}}
    }
    _o = {clusterName = "c7", distribution = "rancher-rke2", secretStores = ["a", "minio-buckets"], platform = {
        vaultIssuer = {enabled = True}
    }}
    _eso = [x for x in l.platformChild("c7", "default", _o, "", _env).spec.vaultIssuer.additionalAuths if x.name == "eso"][0]
    assert _eso.tokenPolicies == ["read-x", "minio-buckets-cluster-c7"]
}

# {cluster} without spec.clusterName: the order's metadata.name (0.34.1).
test_rancher_eso_policy_cluster_placeholder_metadata_name = lambda {
    _env = {
        vault = {certManagerPolicies = ["pki-issue"], secretStores = {"minio-buckets" = ["minio-buckets-cluster-{cluster}"]}}
    }
    _o = {distribution = "rancher-rke2", secretStores = ["minio-buckets"], platform = {
        vaultIssuer = {enabled = True}
    }}
    _eso = [x for x in l.platformChild("apps-dev", "default", _o, "", _env).spec.vaultIssuer.additionalAuths if x.name == "eso"][0]
    assert _eso.tokenPolicies == ["minio-buckets-cluster-apps-dev"]
}

# No stores, no eso auth; other additional auths without tokenPolicies pass.
test_rancher_without_stores_derives_no_eso = lambda {
    _o = {clusterName = "c7", distribution = "rancher-rke2", platform = {
        vaultIssuer = {enabled = True, additionalAuths = [{name = "extra", policies = [{name = "p", kvMount = "apps", read = ["own"]}]}]}
    }}
    _vi = l.platformChild("c7", "default", _o, "", _labulEnv).spec.vaultIssuer
    assert [a.name for a in _vi.additionalAuths] == ["extra"]
    assert _vi.tokenPolicies == ["pki-issue"]
}

# vaultIssuer off: nothing to attach policies to.
test_rancher_vault_issuer_off_sets_no_policies = lambda {
    _o = {clusterName = "c7", distribution = "rancher-rke2", platform = {
        vaultIssuer = {enabled = False}
    }}
    assert "tokenPolicies" not in l.platformChild("c7", "default", _o, "", _labulEnv).spec.vaultIssuer
}

# The ansible path keeps passing tokenPolicies through — seed-labda-1's shape.
test_ansible_path_passes_token_policies_through = lambda {
    _o = {
        clusterName = "seed"
        distribution = "rke2"
        platform = {
            vaultIssuer = {enabled = True, tokenPolicies = ["pki-issue", "pki-issue-4sthings"], additionalAuths = [{name = "eso", tokenPolicies = ["read-cicd"]}]}
        }
    }
    _vi = l.platformChild("seed", "crossplane-system", _o, "", {}).spec.vaultIssuer
    assert _vi.tokenPolicies == ["pki-issue", "pki-issue-4sthings"]
    assert _vi.additionalAuths[0].tokenPolicies == ["read-cicd"]
}

# --- app secrets: AppSecretProfiles -> VaultSecretSets (#464 step 5) ----------
# The four published declarations (crossplane-configurations
# vault/app-secret-profile/examples), as Crossplane hands them over: with the
# XRD's defaults applied (generate.charset, reads[].from.suffix).
_asp = lambda name: str, spec: {str:any} -> [{str:any}] {
    [{
        Resource = {apiVersion = "secrets.stuttgart-things.com/v1alpha1", kind = "AppSecretProfile", metadata = {name = name}, spec = spec}
    }]
}

_extraAll = {
    "app-secret-profile-homerun2" = _asp("homerun2", {
        mount = "homerun2"
        entries = [{suffix = "", keys = {
            redisPassword = {generate = {length = 32, charset = "alphanumeric"}, overridable = True}
            authToken = {generate = {length = 32, charset = "alphanumeric"}, overridable = True}
            githubToken = {shared = "git-pat"}
        }}]
    })
    "app-secret-profile-schmetterpause" = _asp("schmetterpause", {
        mount = "schmetterpause"
        entries = [
            {suffix = "", keys = {
                username = {literal = "schmetterpause"}
                password = {generate = {length = 32, charset = "alphanumeric"}, overridable = True}
                "session-key" = {generate = {length = 64, charset = "alphanumeric"}, overridable = True}
            }}
            {suffix = "-scoreboard", keys = {
                token = {generate = {length = 32, charset = "alphanumeric"}, overridable = True}
            }}
            {suffix = "-backup", keys = {
                access_key = {shared = "object-store-backup"}
                secret_key = {shared = "object-store-backup"}
            }}
        ]
    })
    "app-secret-profile-zaehlwerk" = _asp("zaehlwerk", {
        reads = {
            "omni-pitcher-token" = {
                from = {app = "homerun2", suffix = "", key = "authToken"}
            }
            "redis-password" = {
                from = {app = "homerun2", suffix = "", key = "redisPassword"}
            }
            "schmetterpause-token" = {
                from = {app = "schmetterpause", suffix = "-scoreboard", key = "token"}
            }
        }
    })
    "app-secret-profile-tabletennis" = _asp("tabletennis", {
        reads = {
            redisPassword = {
                from = {app = "homerun2", suffix = "", key = "redisPassword"}
            }
        }
    })
    "app-secret-profile-zot" = _asp("zot", {
        mount = "cicd"
        entries = [{suffix = "-zot", keys = {
            admin_password = {generate = {length = 32, charset = "alphanumeric"}, overridable = True}
        }}]
    })
    "app-secret-profile-harbor" = _asp("harbor", {
        mount = "cicd"
        entries = [{suffix = "-harbor", keys = {
            admin_password = {generate = {length = 24, charset = "alphanumeric"}, overridable = True}
            secret_key = {
                generate = {length = 16, charset = "alphanumeric"}
            }
        }}]
    })
    "app-secret-profile-dapr-workflows" = _asp("dapr-workflows", {
        mount = "cicd"
        entries = [{suffix = "-dapr-workflows", keys = {
            redisPassword = {generate = {length = 32, charset = "alphanumeric"}, overridable = True}
            githubToken = {shared = "git-pat"}
            backstageToken = {shared = "backstage-token"}
        }}]
    })
    "app-secret-profile-kargo" = _asp("kargo", {
        mount = "kargo"
        entries = [{suffix = "", keys = {
            password = {generate = {length = 32, charset = "alphanumeric"}, overridable = True}
            tokenSigningKey = {generate = {length = 32, charset = "alphanumeric"}, overridable = True}
        }}]
    })
}

_appEnv = {
    vault = {
        certManagerPolicies = ["pki-issue"]
        secretStores = {
            homerun2 = ["read-homerun2-clusters"]
            schmetterpause = ["read-schmetterpause-clusters"]
            observability = ["read-observability-clusters"]
            kargo = ["read-kargo-clusters"]
            cicd = ["read-cicd-clusters"]
        }
        mounts = {homerun2 = "homerun2", schmetterpause = "schmetterpause", kargo = "kargo", cicd = "cicd"}
        shared = {
            "git-pat" = {mount = "homerun2", entry = "_git-pat"}
            "object-store-backup" = {mount = "schmetterpause", entry = "_backup"}
            "backstage-token" = {mount = "cicd", entry = "_backstage-token"}
        }
        reservedEntries = {schmetterpause = ["schmetterpause", "schmetterpause-backup", "schmetterpause-scoreboard", "zaehlwerk"]}
        writer = {providerConfigName = "vault-cluster-secrets"}
    }
}

_appOrder = {
    clusterName = "c8"
    distribution = "rancher-rke2"
    environmentConfig = "labul"
    profiles = ["security", "storage-openebs", "homerun2", "tabletennis"]
    secretStores = ["observability"]
    rancher = {
        argocd = {register = True}
    }
    platform = {
        vaultIssuer = {enabled = True, vaultAddr = "https://v"}
    }
}

_appNames = ["homerun2", "schmetterpause", "zaehlwerk", "tabletennis"]

_plan = lambda spec: {str:any} -> {str:any} {
    l.appSecretPlan(spec.clusterName, spec, _appEnv, l.appSecretNames(spec), l.appSecretProfiles(l.appSecretNames(spec), _extraAll))
}

test_app_secret_names_follow_the_profiles = lambda {
    assert l.appSecretNames(_appOrder) == _appNames
    # a profile without appSecrets adds nothing; no profiles, nothing to fetch
    assert l.appSecretNames({distribution = "rancher-rke2", profiles = ["security"]}) == []
}

# The ansible path derives no Vault wiring, secrets included.
test_ansible_path_fetches_no_app_secrets = lambda {
    assert l.appSecretNames({distribution = "k3s", profiles = ["homerun2"]}) == []
}

test_app_secret_requirements_fetch_by_name = lambda {
    _r = l.appSecretRequirements(["homerun2"])
    assert _r.apiVersion == "meta.krm.kcl.dev/v1alpha1"
    assert _r.kind == "ExtraResources"
    assert _r.requirements["app-secret-profile-homerun2"] == {apiVersion = "secrets.stuttgart-things.com/v1alpha1", kind = "AppSecretProfile", matchName = "homerun2"}
}

# Resolved means ANSWERED: a requirement Crossplane answered with nothing
# counts, so a missing profile reaches the loud assert instead of silently
# rendering the first-call output.
test_app_secrets_resolved_once_every_requirement_is_answered = lambda {
    assert l.appSecretsResolved(["homerun2"], {}) == False
    assert l.appSecretsResolved(["homerun2", "zaehlwerk"], {"app-secret-profile-homerun2" = []}) == False
    assert l.appSecretsResolved(["homerun2"], {"app-secret-profile-homerun2" = []}) == True
    assert l.appSecretProfiles(["homerun2"], {"app-secret-profile-homerun2" = []}) == {}
}

test_app_secret_sets_write_generated_and_literal_keys_only = lambda {
    _sets = _plan(_appOrder).sets
    assert [s.app for s in _sets] == ["homerun2", "schmetterpause"]
    _h = _sets[0]
    assert _h.mount == "homerun2"
    assert _h.providerConfigName == "vault-cluster-secrets"
    assert [x.path for x in _h.secrets] == ["c8"]
    # githubToken is shared: read from homerun2/_git-pat, never copied
    assert _h.secrets[0].data == [
        {key = "authToken", generate = {length = 32, charset = "alphanumeric"}}
        {key = "redisPassword", generate = {length = 32, charset = "alphanumeric"}}
    ]
    assert _h.secrets[0].deleteAllVersions == True
    _s = _sets[1]
    # -backup holds only shared keys: no entry is written for it
    assert [x.path for x in _s.secrets] == ["c8", "c8-scoreboard"]
    assert _s.secrets[0].data == [
        {key = "password", generate = {length = 32, charset = "alphanumeric"}}
        {key = "session-key", generate = {length = 64, charset = "alphanumeric"}}
        {key = "username", value = "schmetterpause"}
    ]
}

test_app_secret_stores_cover_every_read = lambda {
    _p = _plan(_appOrder)
    assert _p.stores == ["homerun2", "schmetterpause"]
    assert _p.platforms["homerun2-platform"].stores == ["homerun2"]
    assert _p.platforms["tabletennis-platform"].stores == ["schmetterpause", "homerun2"]
}

# Owners, not consumers: tabletennis-platform reads schmetterpause's own entries,
# the shared backup key pair and homerun2's entry (zaehlwerk, light-catcher).
test_app_secret_sources_are_the_owners = lambda {
    _p = _plan(_appOrder)
    assert _p.platforms["homerun2-platform"].sources == [
        {kind = "app", name = "homerun2", mount = "homerun2", entry = "c8"}
        {kind = "shared", name = "git-pat", mount = "homerun2", entry = "_git-pat"}
    ]
    assert _p.platforms["tabletennis-platform"].sources == [
        {kind = "app", name = "schmetterpause", mount = "schmetterpause", entry = "c8"}
        {kind = "shared", name = "object-store-backup", mount = "schmetterpause", entry = "_backup"}
        {kind = "app", name = "homerun2", mount = "homerun2", entry = "c8"}
    ]
}

# Every platform with app secrets gets the gate and a store + entry per owner;
# the single `secret-store` only where one store serves everything.
test_app_secret_facts_per_owner = lambda {
    _a = l.appSecretArgocd(_plan(_appOrder))
    assert _a.labels == {
        "homerun2-platform.stuttgart-things.com/secrets-config" = "true"
        "tabletennis-platform.stuttgart-things.com/secrets-config" = "true"
    }
    assert _a.annotations == {
        "homerun2-platform.stuttgart-things.com/secret-store" = "vault-homerun2"
        "homerun2-platform.stuttgart-things.com/homerun2-secret-store" = "vault-homerun2"
        "homerun2-platform.stuttgart-things.com/homerun2-secret-key" = "c8"
        "homerun2-platform.stuttgart-things.com/shared-git-pat-secret-store" = "vault-homerun2"
        "homerun2-platform.stuttgart-things.com/shared-git-pat-secret-key" = "_git-pat"
        "tabletennis-platform.stuttgart-things.com/schmetterpause-secret-store" = "vault-schmetterpause"
        "tabletennis-platform.stuttgart-things.com/schmetterpause-secret-key" = "c8"
        "tabletennis-platform.stuttgart-things.com/shared-object-store-backup-secret-store" = "vault-schmetterpause"
        "tabletennis-platform.stuttgart-things.com/shared-object-store-backup-secret-key" = "_backup"
        "tabletennis-platform.stuttgart-things.com/homerun2-secret-store" = "vault-homerun2"
        "tabletennis-platform.stuttgart-things.com/homerun2-secret-key" = "c8"
    }
    assert "tabletennis-platform.stuttgart-things.com/secret-store" not in _a.annotations
}

# The kargo profile (catalog 0.10.0, stuttgart-things/stuttgart-things#3232):
# its platform is `cicd-platform`, so the gate and the store land under that
# name -- exactly the keys argocd's appset-kargo reads (argocd v0.57.0). If
# either side renames them, kargo-admin quietly stays the hand-made Secret.
test_kargo_profile_derives_what_appset_kargo_reads = lambda {
    _o = _appOrder | {clusterName = "c9", profiles = ["security", "storage-openebs", "kargo"], secretStores = []}
    _p = _plan(_o)
    assert [s.app for s in _p.sets] == ["kargo"]
    assert [x.path for x in _p.sets[0].secrets] == ["c9"]
    assert [d.key for d in _p.sets[0].secrets[0].data] == ["password", "tokenSigningKey"]
    assert _p.stores == ["kargo"]
    _a = l.appSecretArgocd(_p)
    assert _a.labels == {"cicd-platform.stuttgart-things.com/secrets-config" = "true"}
    assert _a.annotations["cicd-platform.stuttgart-things.com/kargo-secret-store"] == "vault-kargo"
    assert _a.annotations["cicd-platform.stuttgart-things.com/kargo-secret-key"] == "c9"
}

# zot's only entry carries a suffix (shared cicd mount, one entry per app per
# cluster): the key annotation names <cluster>-zot, the entry its
# VaultSecretSet writes -- not <cluster>, which nobody writes
# (labda-cicd-test1, 2026-10-19).
test_suffixed_main_entry_reaches_the_secret_key = lambda {
    _o = _appOrder | {clusterName = "c9", profiles = ["security", "storage-openebs", "zot"], secretStores = []}
    _p = _plan(_o)
    assert [x.path for x in _p.sets[0].secrets] == ["c9-zot"]
    _a = l.appSecretArgocd(_p)
    assert _a.annotations["cicd-platform.stuttgart-things.com/zot-secret-store"] == "vault-cicd"
    assert _a.annotations["cicd-platform.stuttgart-things.com/zot-secret-key"] == "c9-zot"
}

# kargo, harbor and workflows all live under cicd-platform. Keyed per profile,
# the last one won: an order [kargo, harbor] got harbor-secret-* but no
# kargo-secret-*, and kargo-api waited forever for kargo-admin (2026-10-20).
# The umbrella now carries the union of its profiles. Two stores (vault-kargo,
# vault-cicd, plus vault-homerun2 for git-pat) means no single `secret-store`.
test_profiles_sharing_an_umbrella_all_reach_its_annotations = lambda {
    _o = _appOrder | {clusterName = "c9", profiles = ["security", "storage-openebs", "kargo", "harbor", "workflows"], secretStores = []}
    _p = _plan(_o)
    assert [s.app for s in _p.sets] == ["kargo", "harbor", "dapr-workflows"]
    assert list(_p.platforms) == ["cicd-platform"]
    assert sorted(_p.platforms["cicd-platform"].stores) == ["cicd", "homerun2", "kargo"]
    _a = l.appSecretArgocd(_p)
    assert _a.labels == {"cicd-platform.stuttgart-things.com/secrets-config" = "true"}
    assert _a.annotations == {
        "cicd-platform.stuttgart-things.com/kargo-secret-store" = "vault-kargo"
        "cicd-platform.stuttgart-things.com/kargo-secret-key" = "c9"
        "cicd-platform.stuttgart-things.com/harbor-secret-store" = "vault-cicd"
        "cicd-platform.stuttgart-things.com/harbor-secret-key" = "c9-harbor"
        "cicd-platform.stuttgart-things.com/dapr-workflows-secret-store" = "vault-cicd"
        "cicd-platform.stuttgart-things.com/dapr-workflows-secret-key" = "c9-dapr-workflows"
        "cicd-platform.stuttgart-things.com/shared-git-pat-secret-store" = "vault-homerun2"
        "cicd-platform.stuttgart-things.com/shared-git-pat-secret-key" = "_git-pat"
        "cicd-platform.stuttgart-things.com/shared-backstage-token-secret-store" = "vault-cicd"
        "cicd-platform.stuttgart-things.com/shared-backstage-token-secret-key" = "_backstage-token"
    }
}

# Same umbrella, same store: harbor + zot both on the cicd mount keep the
# single `secret-store` the fallback-reading AppSets (github-arc) use.
test_profiles_sharing_an_umbrella_and_a_store_keep_the_single_store = lambda {
    _o = _appOrder | {clusterName = "c9", profiles = ["security", "storage-openebs", "harbor", "zot"], secretStores = []}
    _a = l.appSecretArgocd(_plan(_o))
    assert _a.annotations["cicd-platform.stuttgart-things.com/secret-store"] == "vault-cicd"
    assert _a.annotations["cicd-platform.stuttgart-things.com/harbor-secret-key"] == "c9-harbor"
    assert _a.annotations["cicd-platform.stuttgart-things.com/zot-secret-key"] == "c9-zot"
}

test_app_secret_facts_reach_the_rancher_cluster = lambda {
    _a = l.appSecretArgocd(_plan(_appOrder))
    _b = l.rancherChild("c8", "default", _appOrder, _a).spec.argocd
    assert _b.labels["homerun2-platform"] == "true"
    assert _b.labels["tabletennis-platform"] == "true"
    assert _b.labels["homerun2-platform.stuttgart-things.com/secrets-config"] == "true"
    assert _b.annotations["homerun2-platform.stuttgart-things.com/secret-store"] == "vault-homerun2"
}

# Phase 1 of a teardown: no Platform, so no gate claims a store exists.
test_app_secret_facts_leave_with_the_platform = lambda {
    _o = {
        clusterName = "c8"
        distribution = "rancher-rke2"
        platformEnabled = False
        profiles = ["homerun2"]
        rancher = {
            argocd = {register = True}
        }
        platform = {
            vaultIssuer = {enabled = True}
        }
    }
    _b = l.rancherChild("c8", "default", _o, {labels = {"homerun2-platform.stuttgart-things.com/secrets-config" = "true"}, annotations = {"homerun2-platform.stuttgart-things.com/secret-store" = "vault-homerun2"}}).spec.argocd
    assert "homerun2-platform.stuttgart-things.com/secrets-config" not in _b.labels
    assert "homerun2-platform.stuttgart-things.com/secret-store" not in _b.annotations
}

# The derived stores become eso policies through the environment, exactly like
# hand-listed ones.
test_app_secret_stores_become_eso_policies = lambda {
    _eff = {
        clusterName = "c8"
        distribution = "rancher-rke2"
        profiles = ["homerun2", "tabletennis"]
        secretStores = l.dedup(["observability"] + _plan(_appOrder).stores)
        platform = {
            vaultIssuer = {enabled = True}
        }
    }
    _eso = [a for a in l.platformChild("c8", "default", _eff, "", _appEnv).spec.vaultIssuer.additionalAuths if a.name == "eso"][0]
    assert _eso.tokenPolicies == ["read-observability-clusters", "read-homerun2-clusters", "read-schmetterpause-clusters"]
}

# homerun2-test1's migration: adopt the live DB password, copy a token from a
# Secret next to the XR. Everything else stays generated.
test_app_secret_overrides_replace_single_keys = lambda {
    _o = {
        clusterName = "c8"
        distribution = "rancher-rke2"
        profiles = ["homerun2", "tabletennis"]
        secretOverrides = [
            {app = "schmetterpause", key = "password", vaultRef = {mount = "schmetterpause", entry = "schmetterpause", key = "password"}}
            {app = "schmetterpause", suffix = "-scoreboard", key = "token", secretKeyRef = {name = "scoreboard-token", key = "token"}}
        ]
    }
    _s = [x for x in _plan(_o).sets if x.app == "schmetterpause"][0]
    assert _s.secrets[0].data[0] == {key = "password", vaultRef = {mount = "schmetterpause", entry = "schmetterpause", key = "password"}}
    assert _s.secrets[0].data[1] == {key = "session-key", generate = {length = 64, charset = "alphanumeric"}}
    assert _s.secrets[1].data == [{key = "token", secretKeyRef = {name = "scoreboard-token", key = "token"}}]
}

test_vault_secret_set_child = lambda {
    _c = l.vaultSecretSetChild("c8", "default", _plan(_appOrder).sets[0])
    assert _c.apiVersion == "vault.stuttgart-things.com/v1alpha1"
    assert _c.kind == "VaultSecretSet"
    assert _c.metadata.name == "c8-secrets-homerun2"
    assert _c.metadata.annotations["krm.kcl.dev/composition-resource-name"] == "app-secrets-homerun2"
    assert _c.spec.providerConfigRef == {name = "vault-cluster-secrets", kind = "ClusterProviderConfig"}
    assert _c.spec.mount == {path = "homerun2", create = False}
    assert _c.spec.secrets[0].path == "c8"
}

test_key_overridable_defaults_follow_the_source = lambda {
    assert l.keyOverridable({
        generate = {}
    }) == True
    assert l.keyOverridable({literal = "x"}) == False
    assert l.keyOverridable({shared = "x"}) == False
    assert l.keyOverridable({generate = {}, overridable = False}) == False
    assert l.keyOverridable({literal = "x", overridable = True}) == True
}

# tabletennis switches on storage-platform/cloudnative-pg; next to a storage
# profile the umbrella is on, and the component survives the merge.
test_component_with_its_umbrella_passes = lambda {
    _l = l.argocdBlock({clusterName = "c9", distribution = "rancher-rke2", profiles = ["storage-openebs", "tabletennis"], rancher = {
        argocd = {register = True}
    }}).labels
    assert _l["storage-platform"] == "true"
    assert _l["storage-platform/cloudnative-pg"] == "true"
}

# The Barman Cloud plugin rides along with the operator, through the logic and
# not only in the catalog: apps/schmetterpause/database renders an ObjectStore
# (barmancloud.cnpg.io/v1) as soon as backup or recovery is set, and without
# this label the database Application never syncs (catalog 0.8.3, kcl#286).
test_tabletennis_brings_barman_through_argocd = lambda {
    _l = l.argocdBlock({clusterName = "c9", distribution = "rancher-k3s", profiles = ["storage-openebs", "tabletennis"], rancher = {
        argocd = {register = True}
    }}).labels
    assert _l["storage-platform/cloudnative-pg"] == "true"
    assert _l["storage-platform/cloudnative-pg-barman"] == "true"
    # Same umbrella as the operator — one storage-platform covers both.
    assert _l["storage-platform"] == "true"
}

# A hand-written umbrella counts too: the check reads the merged result.
test_component_umbrella_may_come_from_the_caller = lambda {
    _l = l.argocdBlock({clusterName = "c9", distribution = "rancher-rke2", profiles = ["tabletennis"], rancher = {
        argocd = {register = True, labels = {"storage-platform" = "true"}}
    }}).labels
    assert _l["storage-platform/cloudnative-pg"] == "true"
}

# Eine Order muss ein Label ueberschreiben koennen, das ein PROFIL schon setzt.
# Vorher ging genau das nicht: `|` kann einen Schluessel nicht ueberschreiben,
# KCL wertet zwei Werte fuer dasselbe Attribut als Konflikt und bricht die
# ganze Evaluation ab. Gefunden an app-dev, das NFS anschalten wollte, waehrend
# storage-openebs `storage-platform/nfs-csi-install: "false"` setzt
# (stuttgart-things#3065).
test_order_labels_override_profile_labels = lambda {
    _spec = {
        profiles = ["network", "security", "storage-openebs"]
        rancher = {
            argocd = {
                register = True
                labels = {
                    "storage-platform/nfs-csi-install" = "true"
                    "storage-platform/nfs-csi-storageclasses" = "true"
                }
            }
        }
    }
    _b = l.argocdBlock(_spec)
    assert _b.labels["storage-platform/nfs-csi-install"] == "true", "die Order muss das Profil schlagen"
    assert _b.labels["storage-platform/nfs-csi-storageclasses"] == "true"
    # und was die Order NICHT anfasst, bleibt beim Profilwert
    assert _b.labels["storage-platform/longhorn"] == "false"
    assert _b.labels["storage-platform"] == "true"
}

# --- machine pool: Rancher builds the Harvester VM (0.22.0) ---------------
# Harvester is a cloud in Rancher, the RancherCluster gets a machine pool, and
# this stack builds no VM and runs no join. The node's address is reserved in
# clusterbook first and handed to the VM as a static network config, so the
# kubeconfig stage can fetch the node's admin kubeconfig and the Platform can
# install cilium through node:6443 -- the custom-node Harvester VM could not be
# logged into at all (crossplane-configurations#503).
_poolSpec = {
    provider = "harvester"
    distribution = "rancher-k3s"
    clusterName = "hv1"
    environmentConfig = "sthings-lab"
    size = "medium"
    rancher = {
        environmentConfig = "rancher-join-sthings-lab"
        argocd = {register = True}
    }
}

_poolEnv = {
    distro = "k3s"
    machinePool = {
        networkKey = "192.168.10"
        prefixLength = 24
        gateway = "192.168.10.1"
        nameservers = ["192.168.10.1"]
    }
}

test_harvester_on_rancher_is_a_machine_pool_by_default = lambda {
    assert l.isMachinePool(_poolSpec) == True
    assert l.rancherInfrastructure(_poolSpec) == "harvester"
    # the custom-node shape stays reachable, and other providers never pool
    assert l.isMachinePool(_poolSpec | {
        rancher = {infrastructure = "generic"}
    }) == False
    assert l.isMachinePool(_poolSpec | {provider = "proxmox"}) == False
    # the ansible path has no Rancher to build anything
    assert l.isMachinePool(_poolSpec | {distribution = "k3s"}) == False
}

test_machine_pool_rancher_child_carries_the_harvester_pool = lambda {
    _c = l.rancherChild("hv1", "default", _poolSpec, {}, cat.getSize("medium"), "192.168.10.176", _poolEnv)
    assert _c.spec.infrastructure == "harvester"
    assert _c.spec.harvester.cpuCount == 4
    assert _c.spec.harvester.memorySize == 8
    assert _c.spec.harvester.diskSize == 64
    assert _c.spec.harvester.quantity == 1
    # infra identity is left to rancher-cluster's own EnvironmentConfig
    assert "cloudCredentialSecretName" not in _c.spec.harvester
    assert "imageName" not in _c.spec.harvester
    # nothing joins by hand, so no registration command is published
    assert "nodeRegistration" not in _c.spec
    # the address the node was built with, kept on the child
    assert _c.metadata.annotations[l.NODE_IP_ANNOTATION] == "192.168.10.176"
}

# The node comes up WITHOUT a CNI, like every rancher entry: the Platform
# installs cilium through the node's own kubeconfig.
test_machine_pool_switches_the_distribution_cni_off = lambda {
    _c = l.rancherChild("hv1", "default", _poolSpec, {}, cat.getSize("medium"), "192.168.10.176", _poolEnv)
    assert _c.spec.machineGlobalConfig["flannel-backend"] == "none"
    assert _c.spec.machineGlobalConfig["disable-kube-proxy"] == True
    _p = l.platformChild("hv1", "default", _poolSpec, "https://192.168.10.176:6443", _poolEnv)
    assert _p.spec.cni.enabled == True
    assert _p.spec.cni.cilium.k8sServiceHost == "127.0.0.1"
}

test_machine_pool_node_gets_the_reserved_address_statically = lambda {
    _h = l.rancherChild("hv1", "default", _poolSpec, {}, cat.getSize("medium"), "192.168.10.176", _poolEnv).spec.harvester
    _nd = yaml.decode(_h.networkData)
    _nic = _nd.ethernets.nic0
    assert _nd.version == 2
    assert _nic.dhcp4 == False
    assert _nic.addresses == ["192.168.10.176/24"]
    assert _nic.routes == [{to = "default", via = "192.168.10.1"}]
    assert _nic.nameservers.addresses == ["192.168.10.1"]
    # no address yet, no network config
    assert "networkData" not in l.machinePoolHarvester(_poolSpec, cat.getSize("medium"), "", _poolEnv)
}

test_machine_pool_order_overrides_the_harvester_block = lambda {
    _s = _poolSpec | {
        rancher = {environmentConfig = "rancher-join-sthings-lab", harvester = {memorySize = 12, imageName = "default/other"}}
    }
    _h = l.rancherChild("hv1", "default", _s, {}, cat.getSize("medium"), "192.168.10.176", _poolEnv).spec.harvester
    assert _h.memorySize == 12
    assert _h.cpuCount == 4
    assert _h.imageName == "default/other"
}

# Keyed <cluster>-node: the Argo CD registration reserves the LoadBalancer
# address under the cluster's own name, and one key would hand both one address.
test_machine_pool_reserves_the_node_address_in_clusterbook = lambda {
    _o = l.nodeReservation("hv1", "default", _poolSpec, _poolEnv)
    _r = _o.spec.forProvider.manifest
    assert _o.metadata.name == "hv1-node-ip"
    assert _r.kind == "IPReservation"
    assert _r.spec.forProvider.clusterName == "hv1-node"
    assert _r.spec.forProvider.networkKey == "192.168.10"
    assert _r.spec.forProvider.count == 1
    assert _r.spec.providerConfigRef.name == "default"
    assert l.observedNodeIP({}) == ""
    assert l.observedNodeIP({status.atProvider.manifest.status.atProvider.ipAddresses = ["192.168.10.176"]}) == "192.168.10.176"
}

test_machine_pool_kubeconfig_stage_reads_the_server_path = lambda {
    _r = l.kubeconfigRun("hv1", "default", _poolSpec, "192.168.10.176")
    assert _r.spec.ansiblePlaybooks == ["sthings.container.upload_kubeconfig_vault"]
    assert "kubeconfig_path+-/etc/rancher/k3s/k3s.yaml" in _r.spec.ansibleVarsFile
    assert _r.spec.ansibleVarsInventory[0] == 'all+["192.168.10.176"]' or '192.168.10.176' in _r.spec.ansibleVarsInventory[0]
    _k = l.kubeconfigRun("hv1", "default", _poolSpec | {distribution = "rancher-rke2"}, "192.168.10.176")
    assert "kubeconfig_path+-/etc/rancher/rke2/rke2.yaml" in _k.spec.ansibleVarsFile
}

# The retry is a runIDs bump the stack makes itself: attempt 1 keeps the name,
# every later attempt carries -try<n>, after the order's own runID if it has one.
test_machine_pool_kubeconfig_attempts = lambda {
    assert l.attemptOf("hv1-kubeconfig") == 1
    assert l.attemptOf("hv1-kubeconfig-try3") == 3
    assert l.attemptOf("hv1-kubeconfig-2-try4") == 4
    assert l.runIDFor(l.withAttempt(_poolSpec, "kubeconfig", 1), "kubeconfig") == ""
    assert l.runIDFor(l.withAttempt(_poolSpec, "kubeconfig", 2), "kubeconfig") == "try2"
    _s = _poolSpec | {
        runIDs = {kubeconfig = "2", join = "5"}
    }
    assert l.runIDFor(l.withAttempt(_s, "kubeconfig", 3), "kubeconfig") == "2-try3"
    assert l.runIDFor(l.withAttempt(_s, "kubeconfig", 3), "join") == "5"
    assert l.attemptOf(l.kubeconfigRun("hv1", "d", l.withAttempt(_s, "kubeconfig", 3), "1.2.3.4").spec.pipelineRunName) == 3
}

test_machine_pool_node_ip_usage_resolves_its_group = lambda {
    _u = l.usage("Object", "hv1-node-ip", "RancherCluster", "hv1-rancher", "rancher-uses-node-ip", True, "hv1")
    assert _u.spec.of.apiVersion == "kubernetes.m.crossplane.io/v1alpha1"
    assert _u.spec.by.apiVersion == "resources.stuttgart-things.com/v1alpha1"
}

# --- LabDA: stores on the OpenBao, one KV mount per cluster (#508 point 6) ---
_labdaEnv = {
    vault = {
        certManagerPolicies = ["pki-issue-4sthings"]
        secretStores = {}
        eso = {
            providerConfigName = "openbao-labda"
            vaultAddr = "https://openbao.sthings-infra.4sthings.tiab.ssc.sva.de"
            ownMount = True
        }
    }
}

_labdaOrder = {
    clusterName = "labda-x"
    distribution = "rancher-k3s"
    environmentConfig = "labda"
    secretStores = ["own"]
    platform = {
        vaultIssuer = {enabled = True, authProvider = "provider-vault", vaultProviderConfigRef = "vault-labda", vaultAddr = "https://pki"}
    }
    rancher = {
        argocd = {register = True}
    }
}

# The eso auth goes to the OpenBao with the cluster's own mount; cert-manager
# stays on the PKI Vault.
test_labda_eso_auth_goes_to_the_openbao = lambda {
    _vi = l.platformChild("labda-x", "default", _labdaOrder, "", _labdaEnv).spec.vaultIssuer
    assert _vi.tokenPolicies == ["pki-issue-4sthings"]
    assert _vi.vaultProviderConfigRef == "vault-labda"
    _eso = [a for a in _vi.additionalAuths if a.name == "eso"][0]
    assert _eso.vaultProviderConfigRef == "openbao-labda"
    assert _eso.vaultAddr == "https://openbao.sthings-infra.4sthings.tiab.ssc.sva.de"
    assert _eso.ownKvMount == True
    # `own` maps to no looked-up policy: the Platform composes xp-<cluster>-eso-own.
    assert _eso.tokenPolicies == []
}

# The stores AppSet reads the cluster's mount under its real name, from the
# OpenBao's address.
test_labda_stores_annotations_name_the_cluster_mount_and_the_openbao = lambda {
    _a = l.argocdBlock(_labdaOrder, {}, _labdaEnv).annotations
    assert _a["external-secrets.stuttgart-things.com/kv-mounts"] == "labda-x"
    assert _a["external-secrets.stuttgart-things.com/vault-server"] == "https://openbao.sthings-infra.4sthings.tiab.ssc.sva.de"
    # the issuer's address is untouched -- it is still the PKI Vault
    assert _a["clusterbook.stuttgart-things.com/vault-server"] == "https://pki"
}

# LabUL: no vault.eso, nothing changes -- no second address, no own mount.
test_labul_stores_get_no_eso_vault_server = lambda {
    _a = l.argocdBlock(_rancherOrder, {}, _labulEnv).annotations
    assert "external-secrets.stuttgart-things.com/vault-server" not in _a
    _eso = [a for a in l.platformChild("c7", "default", _rancherOrder, "", _labulEnv).spec.vaultIssuer.additionalAuths if a.name == "eso"][0]
    assert "vaultProviderConfigRef" not in _eso
    assert "ownKvMount" not in _eso
}

# `own` next to a mapped store: both, policies only from the mapped one.
test_own_store_mixes_with_mapped_stores = lambda {
    _env = {vault = _labdaEnv.vault | {
        secretStores = {shared = ["read-shared"]}
    }}
    _o = _labdaOrder | {secretStores = ["own", "shared"]}
    _eso = [a for a in l.platformChild("labda-x", "default", _o, "", _env).spec.vaultIssuer.additionalAuths if a.name == "eso"][0]
    assert _eso.tokenPolicies == ["read-shared"]
    assert _eso.ownKvMount == True
    assert l.argocdBlock(_o, {}, _env).annotations["external-secrets.stuttgart-things.com/kv-mounts"] == "labda-x,shared"
}

# An order without clusterName: the cluster is metadata.name, and so is the
# `own` mount (0.25.0 rendered kv-mounts: "" here -- caught by the golden).
test_own_store_follows_the_defaulted_cluster_name = lambda {
    _o = {k: v for k, v in _labdaOrder if k != "clusterName"}
    _c = l.rancherChild("labda-y", "default", _o, {}, None, "", _labdaEnv)
    assert _c.spec.argocd.annotations["external-secrets.stuttgart-things.com/kv-mounts"] == "labda-y"
}

# ...and with clusterName set, the override is the same value and must not
# empty anything (the `|` collision trap, CLAUDE.md gotcha 8).
test_own_store_with_explicit_cluster_name_through_rancher_child = lambda {
    _c = l.rancherChild("some-xr", "default", _labdaOrder, {}, None, "", _labdaEnv)
    assert _c.spec.name == "labda-x"
    assert _c.spec.argocd.annotations["external-secrets.stuttgart-things.com/kv-mounts"] == "labda-x"
    assert _c.spec.argocd.labels["security-platform/external-secrets-stores"] == "true"
}

# --- multi-node: nodes 2..N on the rancher custom-node path (0.26.0) --------
_haOrder = {
    provider = "vsphere"
    distribution = "rancher-rke2"
    size = "app-ha"
    clusterName = "app-1"
    environmentConfig = "labda"
    ansible = {
        stages = {
            baseos = {
                extraCollections = ["baseos.tgz"]
                extraPlaybooks = ["sthings.baseos.dns_zones"]
                extraVars = ['dns_forward_zones+-[{"zone": "z", "server": "1.2.3.4"}]']
            }
            join = {
                pipelineNamespace = "tekton-ci"
                extraCollections = ["rke.tgz"]
                extraVars = ["insecure+-true"]
            }
        }
    }
    rancher = {environmentConfig = "rancher-labda-rke2"}
}

# The node count is the size's masters on the custom-node path, and 1 on every
# other: the ansible path stays single-node, and a machine pool is Rancher's.
test_node_count_follows_masters_on_custom_nodes_only = lambda {
    assert l.nodeCount(_haOrder, cat.getSize("app-ha")) == 3
    assert l.nodeCount({provider = "proxmox", distribution = "rancher-k3s"}, cat.getSize("medium-ha")) == 3
    assert l.nodeCount({provider = "proxmox", distribution = "rancher-k3s"}, cat.getSize("large")) == 1
    assert l.nodeCount({provider = "proxmox", distribution = "k3s"}, cat.getSize("medium")) == 1
    assert l.nodeCount({provider = "harvester", distribution = "rancher-k3s"}, cat.getSize("medium-ha")) == 1
}

# What keeps every single-node order byte-identical: no index, nothing emitted.
test_a_single_node_has_no_extra_nodes = lambda {
    assert l.extraNodeIndices(1) == []
    assert l.extraNodeIndices(3) == [2, 3]
}

test_multi_node_shapes_that_can_be_built_pass = lambda {
    assert l.assertMultiNode(_haOrder, cat.getSize("app-ha"))
    assert l.assertMultiNode({provider = "proxmox", distribution = "rancher-k3s", vm = {ipv4Address = "dhcp"}}, cat.getSize("medium-ha"))
    # A static address is fine on ONE node -- the check is about sharing it.
    assert l.assertMultiNode({provider = "proxmox", distribution = "rancher-k3s", vm = {ipv4Address = "10.0.0.5/24"}}, cat.getSize("large"))
    assert l.assertMultiNode({provider = "harvester", distribution = "rancher-k3s"}, cat.getSize("medium"))
}

# Named after its index, with its own hostname -- Rancher names the node after
# it, and two nodes of one name are one node to Kubernetes.
test_extra_node_is_its_own_vm = lambda {
    _n = l.extraNodeChild("app-1", "default", _haOrder, cat.getSize("app-ha"), 2, "app-1-node-command")
    assert _n.kind == "NativeVsphereVM"
    assert _n.metadata.name == "app-1-vm-2"
    assert _n.metadata.annotations["krm.kcl.dev/composition-resource-name"] == "vm-2"
    assert _n.spec.vm.name == "app-1-2"
    assert _n.spec.vm.cpu == "4"
    assert _n.spec.vm.ram == "12288"
    assert _n.spec.vm.disk == "100"
    assert _n.spec.environmentConfig == "labda"
    assert "vm_hostname+-app-1-2" in _n.spec.ansible.varsFile
    assert "vm_hostname+-app-1" not in _n.spec.ansible.varsFile
}

# Base OS (with its hooks: dns_zones has to run before the node can resolve the
# Rancher) and the join, in one run.
test_extra_node_runs_base_os_and_join_in_one_run = lambda {
    _a = l.extraNodeChild("app-1", "default", _haOrder, cat.getSize("app-ha"), 2, "app-1-node-command").spec.ansible
    assert _a.enabled
    assert _a.playbooks == ["sthings.baseos.setup", "sthings.baseos.dns_zones", "sthings.rke.rancher_register"]
    assert _a.extraCollections == ["baseos.tgz", "rke.tgz"]
    assert 'dns_forward_zones+-[{"zone": "z", "server": "1.2.3.4"}]' in _a.varsFile
    assert "insecure+-true" in _a.varsFile
    assert "cluster_name+-app-1" in _a.varsFile
}

# ONE node uploads the kubeconfig, and it is node 1. All three roles stated.
test_extra_node_joins_with_all_roles_and_no_upload = lambda {
    _v = l.extraNodeChild("app-1", "default", _haOrder, cat.getSize("app-ha"), 3, "app-1-node-command").spec.ansible.varsFile
    assert "rancher_upload_kubeconfig+-false" in _v
    assert "rancher_upload_kubeconfig+-true" not in _v
    assert "rancher_node_etcd+-true" in _v
    assert "rancher_node_controlplane+-true" in _v
    assert "rancher_node_worker+-true" in _v
    assert len([x for x in _v if x.startswith("rancher_kubeconfig_path")]) == 0
}

# The registration command arrives as env from the Secret RancherCluster
# publishes, and the run has to live in that Secret's namespace.
test_extra_node_reads_the_command_where_it_is_published = lambda {
    _a = l.extraNodeChild("app-1", "default", _haOrder, cat.getSize("app-ha"), 2, "app-1-node-command").spec.ansible
    assert _a.extraEnvSecretName == "app-1-node-command"
    assert _a.pipelineNamespace == "tekton-ci"
    _o = {k: v for k, v in _haOrder if k != "rancher"} | {
        rancher = {
            nodeRegistration = {secretNamespace = "rancher-join"}
        }
    }
    assert l.extraNodeChild("app-1", "default", _o, cat.getSize("app-ha"), 2, "s").spec.ansible.pipelineNamespace == "rancher-join"
    # ...and it matches what the RancherCluster child publishes.
    assert l.rancherChild("app-1", "default", _o).spec.nodeRegistration.secretNamespace == "rancher-join"
}

# A shared extraVars list reaches both stages; it lands once.
test_extra_node_dedups_shared_vars = lambda {
    _o = {provider = "proxmox", distribution = "rancher-k3s", size = "medium-ha", ansible = {extraVars = ["a+-1"], extraCollections = ["c.tgz"]}}
    _a = l.extraNodeChild("k", "default", _o, cat.getSize("medium-ha"), 2, "s").spec.ansible
    assert len([x for x in _a.varsFile if x == "a+-1"]) == 1
    assert _a.extraCollections == ["c.tgz"]
}

# Proxmox: same cloudInit as node 1 (dhcp -- a static address is refused above).
test_extra_proxmox_node_takes_dhcp = lambda {
    _o = {provider = "proxmox", distribution = "rancher-k3s", size = "medium-ha"}
    _n = l.extraNodeChild("k", "default", _o, cat.getSize("medium-ha"), 2, "s")
    assert _n.kind == "NativeProxmoxVM"
    assert _n.spec.cloudInit.ipv4Address == "dhcp"
    assert _n.spec.vm.name == "k-2"
    assert _n.spec.vm.memory == "8192"
}

# setHostname false still means false -- the VM composition fills vm_hostname
# from vm.name itself, which is the node's own name.
test_extra_node_respects_set_hostname = lambda {
    _o = {provider = "vsphere", distribution = "rancher-rke2", size = "app-ha", ansible = {setHostname = False}}
    _v = l.extraNodeChild("k", "default", _o, cat.getSize("app-ha"), 2, "s").spec.ansible.varsFile
    assert len([x for x in _v if x.startswith("vm_hostname")]) == 0
}

# Node 1's VM is untouched by any of this.
test_node_one_vm_is_unchanged_by_a_multi_node_size = lambda {
    _v = l.vmChild("app-1", "default", _haOrder, cat.getSize("app-ha"))
    assert _v.metadata.name == "app-1-vm"
    assert _v.spec.vm.name == "app-1"
    assert "extraEnvSecretName" not in _v.spec.ansible
    assert _v.spec.ansible.playbooks == ["sthings.baseos.setup", "sthings.baseos.dns_zones"]
}

# The extra nodes' guards resolve their group like node 1's.
test_extra_node_usage_resolves_its_group = lambda {
    _u = l.usage(l.vmKind("vsphere"), l.extraNodeName("app-1", 2), "RancherCluster", "app-1-rancher", "rancher-uses-vm-2", True, "app-1")
    assert _u.metadata.name == "app-1-rancher-uses-vm-2"
    assert _u.spec.of.apiVersion == "resources.stuttgart-things.com/v1alpha1"
    assert _u.spec.of.kind == "NativeVsphereVM"
    assert _u.spec.of.resourceRef.name == "app-1-vm-2"
}

# --- size x nodes (0.27.0, catalog 0.12.0) ----------------------------------
# `size` is one node, `nodes` the count. The order in the new notation and the
# order on the deprecated alias must compose the same children -- the goldens
# in crossplane-configurations prove it on the full render, these on the
# pieces that read the shape.
_haNew = {k: v for k, v in _haOrder if k != "size"} | {size = "medium-mem", nodes = 3}
_mhaOld = {provider = "proxmox", distribution = "rancher-k3s", size = "medium-ha"}
_mhaNew = {provider = "proxmox", distribution = "rancher-k3s", size = "medium", nodes = 3}

test_order_nodes_unset_is_zero = lambda {
    assert l.orderNodes({}) == 0
    assert l.orderNodes({size = "app-ha"}) == 0
    assert l.orderNodes({nodes = 3}) == 3
}

# (c) No `nodes`: exactly the 0.26.0 size, for every size in the catalog.
test_order_shape_without_nodes_is_the_size = lambda {
    assert all n in cat.sizeNames {
        l.orderShape({size = n}).masters == cat.getSize(n).masters and l.orderShape({size = n}).cpu == cat.getSize(n).cpu and l.orderShape({size = n}).memory == cat.getSize(n).memory and l.orderShape({size = n}).disk == cat.getSize(n).disk
    }
    # The XRD's default size, when even `size` is missing.
    assert l.orderShape({}).memory == "8192"
    assert l.orderShape({}).masters == 1
}

test_order_shape_takes_the_node_count = lambda {
    assert l.orderShape(_haNew).masters == 3
    assert l.orderShape(_haNew).memory == "12288"
    assert l.orderShape({size = "small", nodes = 5}).masters == 5
    assert l.nodeCount(_haNew, l.orderShape(_haNew)) == 3
    assert l.nodeCount(_mhaNew, l.orderShape(_mhaNew)) == 3

    # The ansible path stays single-node (the catalog refuses nodes > 1 there
    # before nodeCount is ever asked).
    assert l.nodeCount({provider = "proxmox", distribution = "k3s", nodes = 1}, l.orderShape({nodes = 1})) == 1
}

# (a) medium-mem x 3 == app-ha, piece by piece: node 1's VM, every extra node,
# and the multi-node checks.
test_medium_mem_times_three_composes_like_app_ha = lambda {
    assert l.vmChild("app-1", "default", _haNew, l.orderShape(_haNew)) == l.vmChild("app-1", "default", _haOrder, l.orderShape(_haOrder))
    assert l.extraNodeChild("app-1", "default", _haNew, l.orderShape(_haNew), 2, "s") == l.extraNodeChild("app-1", "default", _haOrder, l.orderShape(_haOrder), 2, "s")
    assert l.extraNodeChild("app-1", "default", _haNew, l.orderShape(_haNew), 3, "s") == l.extraNodeChild("app-1", "default", _haOrder, l.orderShape(_haOrder), 3, "s")
    assert l.assertMultiNode(_haNew, l.orderShape(_haNew))
    assert l.extraNodeIndices(l.nodeCount(_haNew, l.orderShape(_haNew))) == l.extraNodeIndices(l.nodeCount(_haOrder, l.orderShape(_haOrder)))
}

# (b) medium x 3 == medium-ha.
test_medium_times_three_composes_like_medium_ha = lambda {
    assert l.vmChild("k", "default", _mhaNew, l.orderShape(_mhaNew)) == l.vmChild("k", "default", _mhaOld, l.orderShape(_mhaOld))
    assert l.extraNodeChild("k", "default", _mhaNew, l.orderShape(_mhaNew), 2, "s") == l.extraNodeChild("k", "default", _mhaOld, l.orderShape(_mhaOld), 2, "s")
    assert l.extraNodeIndices(l.nodeCount(_mhaNew, l.orderShape(_mhaNew))) == [2, 3]
}

# An alias with a CONSISTENT nodes is the alias.
test_alias_with_matching_nodes_is_the_alias = lambda {
    _o = _haOrder | {nodes = 3}
    assert l.extraNodeChild("app-1", "default", _o, l.orderShape(_o), 2, "s") == l.extraNodeChild("app-1", "default", _haOrder, l.orderShape(_haOrder), 2, "s")
}

# apiserverAuthentication on -> the ZITADEL roles get their bindings (0.29.0,
# stuttgart-things#5016; labul-stack-test2 logged in and could do nothing).
test_apiserver_authentication_derives_oidc_rbac = lambda {
    _s = {
        clusterName = "c-authn"
        profiles = ["security"]
        rancher = {
            argocd = {register = True}
            apiserverAuthentication = {enabled = True}
        }
    }
    _b = l.argocdBlock(_s)
    assert _b.labels["security-platform/oidc-rbac"] == "true"
    assert _b.labels["security-platform"] == "true"
}

test_no_oidc_rbac_without_apiserver_authentication = lambda {
    assert "security-platform/oidc-rbac" not in l.argocdBlock(_rancherStack).labels
    _off = {
        clusterName = "c-off"
        rancher = {
            argocd = {register = True}
            apiserverAuthentication = {enabled = False}
        }
    }
    assert "security-platform/oidc-rbac" not in l.argocdBlock(_off).labels
}

# The order still wins: an explicit "false" keeps the bindings off.
test_order_can_switch_oidc_rbac_off = lambda {
    _s = {
        clusterName = "c-authn-off"
        rancher = {
            argocd = {register = True, labels = {"security-platform/oidc-rbac" = "false"}}
            apiserverAuthentication = {enabled = True}
        }
    }
    assert l.argocdBlock(_s).labels["security-platform/oidc-rbac"] == "false"
}

# --- LabUL: own mounts on the issuer's Vault through a CPC of their own
# (stuttgart-things#5016 A2). The eso auth stays local -- no
# vaultProviderConfigRef, so no foreign VaultK8sAuth and nothing for an
# existing order to adopt -- and only the mount + policy name the CPC.
_labulOwnEnv = {vault = _labulEnv.vault | {
    eso = {mountProviderConfigName = "vault-cluster-eso", ownMount = True}
}}

test_labul_own_mount_keeps_the_eso_auth_local = lambda {
    _o = _rancherOrder | {secretStores = ["own"]}
    _eso = [a for a in l.platformChild("c7", "default", _o, "", _labulOwnEnv).spec.vaultIssuer.additionalAuths if a.name == "eso"][0]
    assert "vaultProviderConfigRef" not in _eso
    assert "vaultAddr" not in _eso
    assert _eso.ownKvMount == True
    assert _eso.ownKvProviderConfigRef == "vault-cluster-eso"
    # same Vault as the issuer: no second address for the stores
    assert "external-secrets.stuttgart-things.com/vault-server" not in l.argocdBlock(_o, {}, _labulOwnEnv).annotations
}

# An order WITHOUT `own` (apps-dev) renders exactly as before the env change.
test_labul_mount_provider_config_leaves_other_orders_alone = lambda {
    _eso = [a for a in l.platformChild("c7", "default", _rancherOrder, "", _labulOwnEnv).spec.vaultIssuer.additionalAuths if a.name == "eso"][0]
    _before = [a for a in l.platformChild("c7", "default", _rancherOrder, "", _labulEnv).spec.vaultIssuer.additionalAuths if a.name == "eso"][0]
    assert _eso == _before
    assert "ownKvProviderConfigRef" not in _eso
}

# --- OIDC clients in ZITADEL (stuttgart-things#5016 A4) ----------------------
_oidcEnv = _labulEnv | {
    vault = _labulEnv.vault | {
        writer = {providerConfigName = "vault-cluster-secrets"}
    }
    oidc = {
        zitadel = {domain = "zitadel.infra.example", credentialsSecretName = "zitadel-terraform"}
        stateProviderConfigName = "s3"
        clusterDomain = "sthings-vsphere.labul.sva.de"
        projects = {argocd = "argocd"}
    }
}

# What appSecretPlan files for the profile argocd (AppSecretProfile argocd,
# mount cicd, suffix -argocd).
_oidcPlan = {sets = [], stores = ["cicd"], platforms = {
    "cicd-platform" = {stores = ["cicd"], sources = [
        {kind = "app", name = "argocd", mount = "cicd", entry = "c7-argocd"}
        {kind = "shared", name = "argocd-git", mount = "cicd", entry = "_argocd-git"}
    ]}
}}
_oidcOrder = _rancherOrder | {profiles = ["argocd"], oidc = {
    argocd = {enabled = True}
}}

test_oidc_is_off_by_default = lambda {
    assert l.oidcApps(_rancherOrder) == []
    assert l.oidcApps(_rancherOrder | {
        oidc = {
            argocd = {enabled = False}
        }
    }) == []
    assert l.oidcApps(_oidcOrder) == ["argocd"]
}

test_oidc_argocd_client_from_the_environment = lambda {
    _c = l.oidcClientChild("c7", "default", "c7", "argocd", _oidcEnv, _oidcPlan)
    assert _c.kind == "ZitadelOidcClient"
    assert _c.metadata.name == "c7-oidc-argocd"
    assert _c.spec.providerConfigRef.name == "s3"
    assert _c.spec.zitadel.domain == "zitadel.infra.example"
    assert _c.spec.zitadel.credentialsSecretRef == {name = "zitadel-terraform", key = "terraform.tfvars"}
    assert _c.spec.project == "argocd"
    assert _c.spec.app.name == "argocd-c7"
    assert _c.spec.app.redirectUris == ["https://argocd.c7.sthings-vsphere.labul.sva.de/auth/callback"]
    assert _c.spec.app.postLogoutRedirectUris == ["https://argocd.c7.sthings-vsphere.labul.sva.de/"]
    # next to the app's own entry, under the name appset-argo-cd derives
    assert _c.spec.vault == {providerConfigRef = {name = "vault-cluster-secrets"}, mount = "cicd", path = "c7-argocd-oidc"}
    # owned by the stack
    assert _c.spec.releaseOnDelete == False
    # no orgId in the environment: the Configuration looks the org up by name
    assert "orgId" not in _c.spec.zitadel
}

# A narrow machine user may not list orgs (instance level): the environment
# names the org by ID and the client skips the lookup (0.33.0).
test_oidc_org_id_from_the_environment = lambda {
    _env = _oidcEnv | {oidc = _oidcEnv.oidc | {zitadel = _oidcEnv.oidc.zitadel | {orgId = "350000000000000001"}}}
    _c = l.oidcClientChild("c7", "default", "c7", "argocd", _env, _oidcPlan)
    assert _c.spec.zitadel.orgId == "350000000000000001"
    assert _c.spec.zitadel.domain == "zitadel.infra.example"
}

# The stack composes the client, so it turns the login on as well -- and an
# order that writes the issuer itself (apps-dev) keeps its own value.
test_oidc_argocd_derives_the_issuer = lambda {
    _k = "cicd-platform.stuttgart-things.com/argocd-oidc-issuer"
    _s = _oidcOrder | {
        rancher = {
            argocd = {register = True}
        }
    }
    assert l.argocdBlock(_s, {}, _oidcEnv).annotations[_k] == "https://zitadel.infra.example"
    assert _k not in l.argocdBlock(_rancherOrder | {
        rancher = {
            argocd = {register = True}
        }
    }, {}, _oidcEnv).annotations
    _own = _s | {
        rancher = {
            argocd = {register = True, annotations = {"cicd-platform.stuttgart-things.com/argocd-oidc-issuer" = "https://other"}}
        }
    }
    assert l.argocdBlock(_own, {}, _oidcEnv).annotations[_k] == "https://other"
}

# Without an oidc block nothing is derived -- the client itself fails the render.
test_oidc_issuer_needs_the_environment = lambda {
    _s = _oidcOrder | {
        rancher = {
            argocd = {register = True}
        }
    }
    assert "cicd-platform.stuttgart-things.com/argocd-oidc-issuer" not in l.argocdBlock(_s, {}, _labulEnv).annotations
    assert l.oidcIssuer(_labulEnv) == ""
}

# --- kube-apiserver OIDC on the ansible path (0.32.0, stuttgart-things#5016 A3)
_authnCfg = """apiVersion: apiserver.config.k8s.io/v1
kind: AuthenticationConfiguration
jwt:
  - issuer:
      url: https://zitadel.example
      audiences:
        - "401025264810787341"
      audienceMatchPolicy: MatchAny
      certificateAuthority: |
        -----BEGIN CERTIFICATE-----
        MIIB
        -----END CERTIFICATE-----
    claimMappings:
      username:
        claim: email
        prefix: "zitadel:"
      groups:
        expression: 'dyn(claims[?"urn:zitadel:iam:org:project:roles"].orValue({})).map(r, "zitadel:" + r)'
"""
_authnEnv = {apiserverAuthenticationConfig = _authnCfg}
_rkeOk = "https://github.com/stuttgart-things/ansible/releases/download/sthings-rke-26.1124.1555/sthings-rke-26.1124.1555.tar.gz"
_rkeOld = "https://github.com/stuttgart-things/ansible/releases/download/sthings-rke-26.1102.1521/sthings-rke-26.1102.1521.tar.gz"
_authnStack = {
    provider = "proxmox"
    distribution = "rke2"
    size = "medium"
    clusterName = "r-authn"
    ansible = {
        extraCollections = [_rkeOk]
        apiserverAuthentication = {enabled = True}
    }
}

test_ansible_authn_off_leaves_the_run_unchanged = lambda {
    _s = {
        provider = "proxmox"
        distribution = "rke2"
        size = "medium"
        clusterName = "r-authn"
        ansible = {extraCollections = [_rkeOk]}
    }
    assert not l.apiserverAuthnOn(_s)
    _r = l.distributionRun("c", "ns", _s, "10.0.0.1")
    assert l.withApiserverAuthn(_r, _s, _authnEnv) == _r
    assert "varsFile" not in l.withApiserverAuthn(_r, _s, {}).spec
}

# The document reaches the play as a dict, byte-for-byte the same data: the
# CEL expression and the PEM survive yaml -> base64 -> yaml.
test_ansible_authn_puts_the_lab_file_into_varsfile = lambda {
    _r = l.withApiserverAuthn(l.distributionRun("c", "ns", _authnStack, "10.0.0.1"), _authnStack, _authnEnv)
    _v = yaml.decode(base64.decode(_r.spec.varsFile))
    assert _v.rke2_authentication_config == yaml.decode(_authnCfg)
    assert _v.rke2_authentication_config.jwt[0].claimMappings.groups.expression.startswith("dyn(claims[")
    # the key+-value vars are untouched
    assert "rke2_k8s_version+-1.35.1" in _r.spec.ansibleVarsFile
}

test_ansible_authn_rke_version_gate = lambda {
    assert l.rkeAuthnVersionOk([_rkeOk])
    assert l.rkeAuthnVersionOk(["x/sthings-rke-26.1201.900.tar.gz", "y/sthings-baseos-26.1.1.tar.gz"])
    assert l.rkeAuthnVersionOk(["x/sthings-rke-27.101.1.tar.gz"])
    assert not l.rkeAuthnVersionOk([_rkeOld])
    assert not l.rkeAuthnVersionOk([])
    assert not l.rkeAuthnVersionOk(["y/sthings-baseos-26.1201.1.tar.gz"])
}

test_ansible_authn_effective_version_follows_extra_vars = lambda {
    assert l.effectiveDistVar(_authnStack, "rke2_k8s_version") == "1.35.1"
    _s = _authnStack | {ansible = _authnStack.ansible | {extraVars = ["rke2_k8s_version+-1.33.4"]}}
    assert l.effectiveDistVar(_s, "rke2_k8s_version") == "1.33.4"
}

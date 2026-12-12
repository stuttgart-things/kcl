# The two ClaimTemplates of this module: each is one lab, and the lab decides
# the kind. templateName is hidden in the template with exactly its lab as
# enum, so claim-machinery-api refuses another lab from any caller (400),
# admins too; spec.xr names the kind the lab renders (tests/lint/template-xr.py
# renders both in CI). Run with `kcl test ./...` from the module directory.
import file
import yaml

_LAB_TEMPLATES = {
    "native-vm-labul-proxmox" = {lab = "labul-proxmox", kind = "NativeProxmoxVM"}
    "native-vm-labda-vsphere" = {lab = "labda-vsphere", kind = "NativeVsphereVM"}
}

_labTemplate = lambda name: str -> {str:} {
    yaml.decode(file.read("templates/${name}.yaml"))
}

_labParam = lambda t: {str:}, name: str -> {str:} {
    [p for p in t.spec.parameters if p.name == name][0]
}

test_template_name_is_one_lab = lambda {
    _bad = ["${n}: templateName ${_labParam(_labTemplate(n), 'templateName')}" for n, w in _LAB_TEMPLATES if not (_labParam(_labTemplate(n), "templateName").hidden and _labParam(_labTemplate(n), "templateName").default == w.lab and _labParam(_labTemplate(n), "templateName").enum == [w.lab])]
    assert not _bad, "templateName must be hidden, default and only enum value its lab: ${_bad}"
}

test_template_xr = lambda {
    _bad = ["${n}: ${_labTemplate(n).spec.xr}" for n, w in _LAB_TEMPLATES if _labTemplate(n).spec.xr != {apiVersion = "resources.stuttgart-things.com/v1alpha1", kind = w.kind}]
    assert not _bad, "spec.xr: ${_bad}"
}

# No embedded role profiles: they are deployment-specific and belong in the
# deploying claim-machinery-api's profile file (object form template entry).
test_no_embedded_profiles = lambda {
    _bad = [n for n in _LAB_TEMPLATES if "profiles" in _labTemplate(n).spec]
    assert not _bad, "spec.profiles in: ${_bad}"
}

# Who may order at all: the unlock role order-vm is the way in for anybody
# who is not a developer.
test_order_roles = lambda {
    assert _labTemplate("native-vm-labul-proxmox").spec.orderRoles == ["backstage-platform", "backstage-developer", "backstage-team-ai-personas", "order-vm"]
}

# No concrete management cluster in the shared templates: the order service
# sets it, main.k falls back to the lab's factory for an empty value.
test_management_cluster_has_no_default = lambda {
    _bad = [n for n in _LAB_TEMPLATES if _labParam(_labTemplate(n), "management_cluster")["default"] != ""]
    assert not _bad, "management_cluster default in: ${_bad}"
}

# spec.tag is the module version (tests/lint/module-release.py).
test_tag_matches_kcl_mod = lambda {
    _bad = [n for n in _LAB_TEMPLATES if _labTemplate(n).spec.tag != "0.8.0"]
    assert not _bad, "spec.tag in: ${_bad}"
}

# Both labs carry the same usage parts (0.8.0): the user part names the VM
# and ssh, the platform part the XR and the teardown.
test_usage_parts = lambda {
    _a = _labTemplate("native-vm-labul-proxmox").spec
    assert all n in _LAB_TEMPLATES {
        _labTemplate(n).spec.usage == _a.usage and _labTemplate(n).spec.platformUsage == _a.platformUsage
    }, "usage parts differ between the lab templates"
    assert "ssh sthings@" in _a.usage and "A teardown deletes the VM." in _a.usage
    assert ".xr.kind" in _a.platformUsage and "**Teardown.**" in _a.platformUsage
}
